import CoreGraphics
import Foundation
import libwebp

/**
Encodes frames to an animated WebP using `libwebp`.

It mirrors the behavior of `Gifski`, so `GIFGenerator` can use either.
*/
final class WebPEncoder {
	enum Error: LocalizedError {
		case dimensionsTooLarge(width: Int, height: Int)
		case missingFrames
		case invalidState
		case encodingFailed(String)

		var errorDescription: String? {
			switch self {
			case .dimensionsTooLarge(let width, let height):
				"WebP images cannot be larger than \(WebPEncoder.maximumDimension) pixels on either side. The requested size is \(width)×\(height)."
			case .missingFrames:
				"Some frames were missing when creating the WebP."
			case .invalidState:
				"The WebP encoder was used after it finished."
			case .encodingFailed(let message):
				"Failed to create the WebP: \(message)"
			}
		}
	}

	static let maximumDimension = Int(WEBP_MAX_DIMENSION)

	/**
	The duration of the last frame when it cannot be derived from the other frames.
	*/
	private static let minimumLastFrameDuration = 0.01

	private struct Pixels {
		let bytes: Data
		let width: Int
		let height: Int
		let bytesPerRow: Int
	}

	private struct PendingFrame {
		let fileURL: URL
		let width: Int
		let height: Int
		let bytesPerRow: Int
		let presentationTimestamp: Double
	}

	var onProgress: (() -> Void)?

	private let dimensions: (width: Int, height: Int)?
	private let loopCount: Int
	private var config: WebPConfig
	private var encoder: OpaquePointer?
	private var canvasSize = (width: 0, height: 0)
	private var isFinished = false
	private var nextFrameNumber = 0
	private var firstTimestamp = 0.0
	private var lastTimestamp = 0.0
	private var lastFrameInterval = 0.0
	private var lastMilliseconds = -1

	// `libwebp` requires frames in order, but “bounce” adds each frame together with its mirrored counterpart. Frames that arrive early wait on disk, as the raw pixels of a whole video could exhaust the memory.
	private var pendingFrames = [Int: PendingFrame]()
	private var pendingFramesDirectory: URL?

	init(
		dimensions: (width: Int, height: Int)? = nil,
		quality: Double,
		loop: Gifski.Loop,
		fast: Bool = false
	) throws {
		self.dimensions = dimensions
		self.loopCount = Self.loopCount(for: loop)

		var config = WebPConfig()
		guard WebPConfigInit(&config) != 0 else {
			throw Error.encodingFailed("Incompatible libwebp version.")
		}

		config.quality = Float((quality * 100).clamped(to: 1...100))
		config.alpha_quality = 100
		config.method = fast ? 0 : 4
		config.thread_level = 1

		guard WebPValidateConfig(&config) != 0 else {
			throw Error.encodingFailed("Invalid configuration.")
		}

		self.config = config
	}

	deinit {
		WebPAnimEncoderDelete(encoder)

		if let pendingFramesDirectory {
			try? FileManager.default.removeItem(at: pendingFramesDirectory)
		}
	}

	/**
	WebP stores how many times to play the animation, while GIF stores how many times to repeat it after the first time.
	*/
	private static func loopCount(for loop: Gifski.Loop) -> Int {
		switch loop {
		case .forever:
			0
		case .never:
			1
		case .count(let count):
			(count + 1).clamped(to: 1...Int(UInt16.max))
		}
	}

	func addFrame(
		_ image: CGImage,
		frameNumber: Int,
		presentationTimestamp: Double
	) throws {
		guard !isFinished else {
			assertionFailure("Called “addFrame” after it finished.")
			throw Error.invalidState
		}

		let imagePixels = try image.pixels(as: .rgba, premultiplyAlpha: false)

		let pixels = Pixels(
			bytes: Data(imagePixels.bytes),
			width: imagePixels.width,
			height: imagePixels.height,
			bytesPerRow: imagePixels.bytesPerRow
		)

		guard frameNumber == nextFrameNumber else {
			try storePendingFrame(
				pixels,
				frameNumber: frameNumber,
				presentationTimestamp: presentationTimestamp
			)
			return
		}

		try encode(pixels, presentationTimestamp: presentationTimestamp)
		try encodeReadyPendingFrames()
	}

	func finish() throws -> Data {
		guard !isFinished else {
			assertionFailure("Called “finish” more than once.")
			throw Error.invalidState
		}

		guard
			pendingFrames.isEmpty,
			let encoder
		else {
			throw Error.missingFrames
		}

		isFinished = true

		// Same rule as `libgifski`: A non-zero first timestamp is the duration of the last frame.
		let lastFrameDuration = max(firstTimestamp > 0.01 ? firstTimestamp : lastFrameInterval, Self.minimumLastFrameDuration)
		let endMilliseconds = max(milliseconds(for: lastTimestamp + lastFrameDuration), lastMilliseconds + 1)

		guard WebPAnimEncoderAdd(encoder, nil, Int32(endMilliseconds), nil) != 0 else {
			throw encoderError()
		}

		var output = WebPData()
		WebPDataInit(&output)
		defer {
			WebPDataClear(&output)
		}

		guard
			WebPAnimEncoderAssemble(encoder, &output) != 0,
			let bytes = output.bytes
		else {
			throw encoderError()
		}

		return Data(bytes: bytes, count: output.size)
	}

	private func encodeReadyPendingFrames() throws {
		while let frame = pendingFrames.removeValue(forKey: nextFrameNumber) {
			let pixels = Pixels(
				bytes: try Data(contentsOf: frame.fileURL),
				width: frame.width,
				height: frame.height,
				bytesPerRow: frame.bytesPerRow
			)

			try FileManager.default.removeItem(at: frame.fileURL)
			try encode(pixels, presentationTimestamp: frame.presentationTimestamp)

			// The mirrored frames of a “bounce” are all encoded in one go at the end.
			try Task.checkCancellation()
		}
	}

	private func storePendingFrame(
		_ pixels: Pixels,
		frameNumber: Int,
		presentationTimestamp: Double
	) throws {
		let directory = try pendingFramesDirectory ?? URL.uniqueTemporaryDirectory()
		pendingFramesDirectory = directory

		let fileURL = directory.appendingPathComponent("\(frameNumber)", isDirectory: false)
		try pixels.bytes.write(to: fileURL)

		pendingFrames[frameNumber] = PendingFrame(
			fileURL: fileURL,
			width: pixels.width,
			height: pixels.height,
			bytesPerRow: pixels.bytesPerRow,
			presentationTimestamp: presentationTimestamp
		)
	}

	private func encode(_ pixels: Pixels, presentationTimestamp: Double) throws {
		let encoder = try encoder ?? makeEncoder(firstFrame: pixels, presentationTimestamp: presentationTimestamp)

		var picture = WebPPicture()
		guard WebPPictureInit(&picture) != 0 else {
			throw Error.encodingFailed("Incompatible libwebp version.")
		}
		defer {
			WebPPictureFree(&picture)
		}

		picture.use_argb = 1
		picture.width = Int32(pixels.width)
		picture.height = Int32(pixels.height)

		let isImported = pixels.bytes.withUnsafeBytes {
			WebPPictureImportRGBA(&picture, $0.bindMemory(to: UInt8.self).baseAddress, Int32(pixels.bytesPerRow))
		}

		guard isImported != 0 else {
			throw Error.encodingFailed("Could not import the frame (\(picture.error_code.rawValue)).")
		}

		if (pixels.width, pixels.height) != canvasSize {
			guard WebPPictureRescale(&picture, Int32(canvasSize.width), Int32(canvasSize.height)) != 0 else {
				throw Error.encodingFailed("Could not resize the frame (\(picture.error_code.rawValue)).")
			}
		}

		// `libwebp` requires the timestamps to be increasing.
		let timestamp = max(milliseconds(for: presentationTimestamp), lastMilliseconds + 1)

		guard WebPAnimEncoderAdd(encoder, &picture, Int32(timestamp), &config) != 0 else {
			throw encoderError()
		}

		if nextFrameNumber > 0 {
			lastFrameInterval = presentationTimestamp - lastTimestamp
		}

		lastTimestamp = presentationTimestamp
		lastMilliseconds = timestamp
		nextFrameNumber += 1
		onProgress?()
	}

	private func makeEncoder(firstFrame: Pixels, presentationTimestamp: Double) throws -> OpaquePointer {
		let size = dimensions ?? (firstFrame.width, firstFrame.height)

		guard
			size.width <= Self.maximumDimension,
			size.height <= Self.maximumDimension
		else {
			throw Error.dimensionsTooLarge(width: size.width, height: size.height)
		}

		var options = WebPAnimEncoderOptions()
		guard WebPAnimEncoderOptionsInit(&options) != 0 else {
			throw Error.encodingFailed("Incompatible libwebp version.")
		}

		options.anim_params.loop_count = Int32(loopCount)

		// Below 100% quality, `libwebp` skips 8×8 blocks that are similar to the previous source frame, so slow color changes leave old colors behind. Regular keyframes redraw everything. At 100%, it is not noticeable and keyframes can make the file much larger.
		if config.quality < 100 {
			options.kmin = 9
			options.kmax = 10
		}

		guard let encoder = WebPAnimEncoderNew(Int32(size.width), Int32(size.height), &options) else {
			throw Error.encodingFailed("Could not create the encoder.")
		}

		self.encoder = encoder
		canvasSize = size
		firstTimestamp = presentationTimestamp

		return encoder
	}

	private func milliseconds(for presentationTimestamp: Double) -> Int {
		Int(((presentationTimestamp - firstTimestamp) * 1000).rounded())
	}

	private func encoderError() -> Error {
		let message = WebPAnimEncoderGetError(encoder).map { String(cString: $0) } ?? ""
		return .encodingFailed(message.isEmpty ? "Unknown error." : message)
	}
}

extension WebPEncoder: AnimatedImageEncoder {}
