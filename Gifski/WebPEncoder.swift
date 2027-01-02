import CoreGraphics
import Foundation
import libwebp
import Synchronization

/**
Encodes frames to an animated WebP using `libwebp`.

It decides which parts of each frame to store itself instead of using `WebPAnimEncoder`. That one skips areas that are similar to the previous source frame, even when they are not similar to what is visible, so slow changes leave old colors behind until the next keyframe, and it makes unchanged translucent areas more opaque with each frame. Here, areas are compared to the source pixels behind what is visible, so the error stays within the tolerance plus the compression error of a single frame, and no keyframes are needed.

What to store only depends on the source frames and not on how they were encoded, so multiple frames are encoded at the same time.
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

	enum Loop {
		case forever
		case never

		/**
		The number of times to repeat the animation after it has played once.
		*/
		case count(Int)

		var isLooping: Bool {
			switch self {
			case .never:
				false
			case .forever, .count:
				true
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

	/**
	The part of a frame that has to be stored, in pixels.
	*/
	private struct Update {
		let x: Int
		let y: Int
		let width: Int
		let height: Int

		/**
		Whether the unchanged blocks are transparent, so that the previous frame stays visible there.
		*/
		let isBlended: Bool
	}

	private struct QueuedFrame {
		let update: Update
		let encoding: Encoding
		let milliseconds: Int
	}

	private struct PendingFrame {
		let fileURL: URL
		let width: Int
		let height: Int
		let bytesPerRow: Int
		let presentationTimestamp: Double
	}

	/**
	Called each time a frame has been encoded. It may be called from any thread.
	*/
	var onProgress: (() -> Void)?

	private let dimensions: (width: Int, height: Int)?
	private let loopCount: Int
	private var config: WebPConfig
	private var muxer: OpaquePointer?
	private var canvasSize = (width: 0, height: 0)

	/**
	The source pixels (ARGB) behind what is visible after the last stored frame.
	*/
	private var visiblePixels = [UInt32]()

	/**
	The frames that are being encoded, in order. A frame is stored once the time of the next one is known, as that determines its duration.
	*/
	private var queuedFrames = [QueuedFrame]()
	private var maximumQueuedFrameCount = 1
	private let cancellation = Cancellation()
	private var storedFrameCount = 0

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
		loop: Loop,
		fast: Bool = false
	) throws {
		Self.prepareLibrary

		self.dimensions = dimensions
		self.loopCount = Self.loopCount(for: loop)

		var config = WebPConfig()
		guard WebPConfigInit(&config) != 0 else {
			throw Error.encodingFailed("Incompatible libwebp version.")
		}

		config.quality = Float((quality * 100).clamped(to: 1...100))
		config.alpha_quality = 100
		// Keep the color of transparent pixels. Otherwise, `libwebp` replaces it and it bleeds into the visible pixels next to them as thin colored lines.
		config.exact = 1
		// WebP stores colors at half the resolution. This picks them so that small colored text keeps its color instead of looking washed out.
		config.use_sharp_yuv = 1
		config.method = fast ? 0 : 4
		config.thread_level = 1

		guard WebPValidateConfig(&config) != 0 else {
			throw Error.encodingFailed("Invalid configuration.")
		}

		self.config = config
	}

	deinit {
		// The queued frames would otherwise still be encoded when the conversion is cancelled.
		cancellation.cancel()
		WebPMuxDelete(muxer)

		if let pendingFramesDirectory {
			try? FileManager.default.removeItem(at: pendingFramesDirectory)
		}
	}

	/**
	Encodes some tiny pictures to make `libwebp` set up its global state, as it's built without thread support and does not protect that.

	The only thing it still writes after that is one function pointer in `SharpYuvInit`, which always gets the value it already has.
	*/
	private static let prepareLibrary: Void = {
		// Pictures smaller than 4 pixels use the color conversion without `use_sharp_yuv`, which is also used for estimation.
		for size in [2, 32] {
			for isBlended in [false, true] {
				guard let picture = try? Picture(width: size, height: size) else {
					continue
				}

				let pixels = [UInt8](unsafeUninitializedCapacity: size * size * 4) { buffer, initializedCount in
					for index in 0..<(size * size) {
						buffer[index * 4] = UInt8(truncatingIfNeeded: index * 7)
						buffer[(index * 4) + 1] = UInt8(truncatingIfNeeded: index * 3)
						buffer[(index * 4) + 2] = UInt8(truncatingIfNeeded: index)
						buffer[(index * 4) + 3] = isBlended && index.isMultiple(of: 2) ? 0 : 255
					}

					initializedCount = size * size * 4
				}

				var config = WebPConfig()
				WebPConfigInit(&config)
				config.exact = 1
				config.use_sharp_yuv = 1

				WebPPictureImportRGBA(&picture.value, pixels, Int32(size * 4))
				// Frames that do not have the size of the canvas are resized, which has its own state.
				WebPPictureRescale(&picture.value, Int32(size * 2), Int32(size * 2))
				WebPPictureRescale(&picture.value, Int32(size), Int32(size))
				_ = try? encode(
					Update(x: 0, y: 0, width: size, height: size, isBlended: isBlended),
					of: picture,
					config: config,
					cancellation: Cancellation()
				)
			}
		}
	}()

	/**
	WebP stores how many times to play the animation in total, where 0 means forever.
	*/
	private static func loopCount(for loop: Loop) -> Int {
		switch loop {
		case .forever:
			0
		case .never:
			1
		case .count(let count):
			(count + 1).clamped(to: 1...Int(UInt16.max))
		}
	}

	/**
	Adds a frame.

	Frames can be added in any order as long as the frame numbers end up being consecutive and start at 0.

	- Parameter presentationTimestamp: In seconds. If the first frame has a non-zero timestamp, all frames are shifted to start at zero and the timestamp is used as the duration of the last frame.
	*/
	func addFrame(
		_ image: CGImage,
		frameNumber: Int,
		presentationTimestamp: Double
	) throws {
		guard !isFinished else {
			assertionFailure("Called “addFrame” after it finished.")
			throw Error.invalidState
		}

		let pixels = try pixels(of: image)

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
			let muxer,
			!queuedFrames.isEmpty
		else {
			throw Error.missingFrames
		}

		isFinished = true

		// A non-zero first timestamp is the duration of the last frame. This is how the loop delay is passed in.
		let lastFrameDuration = max(firstTimestamp > 0.01 ? firstTimestamp : lastFrameInterval, Self.minimumLastFrameDuration)
		let endMilliseconds = max(milliseconds(for: lastTimestamp + lastFrameDuration), lastMilliseconds + 1)

		// A single frame is a normal image.
		if storedFrameCount == 0, queuedFrames.count == 1 {
			return try queuedFrames.removeFirst().encoding.data()
		}

		try storeQueuedFrames(untilCount: 0, nextMilliseconds: endMilliseconds)

		var output = WebPData()
		WebPDataInit(&output)
		defer {
			WebPDataClear(&output)
		}

		guard
			WebPMuxAssemble(muxer, &output) == WEBP_MUX_OK,
			let bytes = output.bytes
		else {
			throw Error.encodingFailed("Could not assemble the frames.")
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

	private func pixels(of image: CGImage) throws -> Pixels {
		let pixels = try image.pixels(as: .rgba, premultiplyAlpha: false)

		return Pixels(
			bytes: Data(pixels.bytes),
			width: pixels.width,
			height: pixels.height,
			bytesPerRow: pixels.bytesPerRow
		)
	}

	/**
	- Returns: A picture with the size of the canvas.
	*/
	private func picture(of pixels: Pixels) throws -> Picture {
		let picture = try Picture(width: pixels.width, height: pixels.height)

		let isImported = pixels.bytes.withUnsafeBytes {
			WebPPictureImportRGBA(&picture.value, $0.bindMemory(to: UInt8.self).baseAddress, Int32(pixels.bytesPerRow))
		}

		guard isImported != 0 else {
			throw Error.encodingFailed("Could not import the frame (\(picture.value.error_code.rawValue)).")
		}

		if (pixels.width, pixels.height) != canvasSize {
			guard WebPPictureRescale(&picture.value, Int32(canvasSize.width), Int32(canvasSize.height)) != 0 else {
				throw Error.encodingFailed("Could not resize the frame (\(picture.value.error_code.rawValue)).")
			}
		}

		return picture
	}

	private func encode(_ pixels: Pixels, presentationTimestamp: Double) throws {
		if muxer == nil {
			try start(firstFrame: pixels, presentationTimestamp: presentationTimestamp)
		}

		let picture = try picture(of: pixels)

		// The duration of a frame cannot be zero.
		let timestamp = max(milliseconds(for: presentationTimestamp), lastMilliseconds + 1)

		// Without an update, the last queued frame is shown for longer.
		if let update = try prepareUpdate(&picture.value) {
			// Make room first, so that there are never more frames in memory than allowed.
			try storeQueuedFrames(untilCount: maximumQueuedFrameCount - 1, nextMilliseconds: timestamp)

			let encoding = Encoding { [config, cancellation] in
				try Self.encode(update, of: picture, config: config, cancellation: cancellation)
			}

			queuedFrames.append(QueuedFrame(update: update, encoding: encoding, milliseconds: timestamp))
		}

		if nextFrameNumber > 0 {
			lastFrameInterval = presentationTimestamp - lastTimestamp
		}

		lastTimestamp = presentationTimestamp
		lastMilliseconds = timestamp
		nextFrameNumber += 1
		onProgress?()
	}

	private func start(firstFrame: Pixels, presentationTimestamp: Double) throws {
		let size = dimensions ?? (firstFrame.width, firstFrame.height)

		guard
			size.width <= Self.maximumDimension,
			size.height <= Self.maximumDimension
		else {
			throw Error.dimensionsTooLarge(width: size.width, height: size.height)
		}

		guard size.width > 0, size.height > 0 else {
			throw Error.encodingFailed("The frame is empty.")
		}

		guard let muxer = WebPMuxNew() else {
			throw Error.encodingFailed("Could not create the muxer.")
		}

		self.muxer = muxer

		var parameters = WebPMuxAnimParams(bgcolor: 0xFF_FF_FF_FF, loop_count: Int32(loopCount))

		guard
			WebPMuxSetCanvasSize(muxer, Int32(size.width), Int32(size.height)) == WEBP_MUX_OK,
			WebPMuxSetAnimationParams(muxer, &parameters) == WEBP_MUX_OK
		else {
			throw Error.encodingFailed("Could not configure the muxer.")
		}

		canvasSize = size
		firstTimestamp = presentationTimestamp

		// One frame per core, but fewer for large frames to limit the memory usage. Encoding a frame needs about 16 bytes per pixel, including the frame itself.
		let maximumQueuedBytes = 1_000_000_000
		maximumQueuedFrameCount = (maximumQueuedBytes / (size.width * size.height * 16)).clamped(to: 1...ProcessInfo.processInfo.activeProcessorCount)
	}

	/**
	How much a color channel can differ from what is visible before the area is updated.

	It's 2 at 100% quality and 6 at 80%.
	*/
	private var tolerance: UInt8 {
		UInt8((2 + ((100 - config.quality) / 5)).rounded().clamped(to: 2...16))
	}

	/**
	Finds the part of the picture that has to be stored, and makes the rest of the picture transparent if it can be skipped.

	- Returns: `nil` if the picture looks the same as what is visible.
	*/
	private func prepareUpdate(_ picture: inout WebPPicture) throws -> Update? {
		// The size of a macroblock, so that skipped and stored areas do not share one.
		let blockSize = 16

		// Updating everything at once compresses better than many scattered blocks when at least this share of the blocks changed.
		let fullUpdateThreshold = 0.15

		guard let pixels = picture.argb else {
			throw Error.encodingFailed("Could not read the frame.")
		}

		let (width, height) = canvasSize
		let stride = Int(picture.argb_stride)

		guard !visiblePixels.isEmpty else {
			visiblePixels = Array(unsafeUninitializedCapacity: width * height) { buffer, initializedCount in
				for y in 0..<height {
					(buffer.baseAddress! + (y * width)).initialize(from: pixels + (y * stride), count: width)
				}

				initializedCount = width * height
			}

			return Update(x: 0, y: 0, width: width, height: height, isBlended: false)
		}

		let tolerance = tolerance
		let columnCount = (width + blockSize - 1) / blockSize
		let rowCount = (height + blockSize - 1) / blockSize

		return visiblePixels.withUnsafeMutableBufferPointer { buffer in
			let visiblePixels = buffer.baseAddress!
			var isBlockChanged = [Bool](repeating: false, count: columnCount * rowCount)
			var changedCount = 0
			var hasTranslucentChange = false
			var changedBounds = BlockBounds()
			// Also includes the differences within the tolerance.
			var differentBounds = BlockBounds()

			for row in 0..<rowCount {
				for column in 0..<columnCount {
					let x = column * blockSize
					let y = row * blockSize
					let blockWidth = min(blockSize, width - x)
					var difference = PixelDifference()

					for line in y..<min(y + blockSize, height) {
						difference.add(
							pixels + ((line * stride) + x),
							visiblePixels + ((line * width) + x),
							count: blockWidth
						)
					}

					guard difference.isDifferent else {
						continue
					}

					differentBounds.add(column: column, row: row)

					guard difference.isAlphaDifferent || difference.largestChannelDifference > tolerance else {
						continue
					}

					isBlockChanged[(row * columnCount) + column] = true
					changedCount += 1
					changedBounds.add(column: column, row: row)
					hasTranslucentChange = hasTranslucentChange || difference.isTranslucent
				}
			}

			guard changedCount > 0 else {
				return nil
			}

			let isMostlyChanged = Double(changedCount) >= Double(changedBounds.count) * fullUpdateThreshold
			let bounds = Double(changedCount) >= Double(columnCount * rowCount) * fullUpdateThreshold ? differentBounds : changedBounds

			// Translucent pixels cannot replace the pixels below them when blending.
			let isBlended = !isMostlyChanged && !hasTranslucentChange

			for row in bounds.rows {
				for column in bounds.columns {
					let x = column * blockSize
					let blockWidth = min(blockSize, width - x)
					let lines = (row * blockSize)..<min((row + 1) * blockSize, height)

					if !isBlended || isBlockChanged[(row * columnCount) + column] {
						for line in lines {
							(visiblePixels + ((line * width) + x)).update(from: pixels + ((line * stride) + x), count: blockWidth)
						}
					} else {
						// A single color compresses best. The average is close to the surrounding pixels, so it does not show at the edges.
						let color = averageColor(visiblePixels + ((lines.lowerBound * width) + x), width: blockWidth, height: lines.count, stride: width)

						for line in lines {
							(pixels + ((line * stride) + x)).update(repeating: color, count: blockWidth)
						}
					}
				}
			}

			let x = bounds.columns.lowerBound * blockSize
			let y = bounds.rows.lowerBound * blockSize

			return Update(
				x: x,
				y: y,
				width: min(bounds.columns.upperBound * blockSize, width) - x,
				height: min(bounds.rows.upperBound * blockSize, height) - y,
				isBlended: isBlended
			)
		}
	}

	/**
	- Returns: The average color with an alpha of zero.
	*/
	private func averageColor(_ pixels: UnsafePointer<UInt32>, width: Int, height: Int, stride: Int) -> UInt32 {
		var red: UInt32 = 0
		var green: UInt32 = 0
		var blue: UInt32 = 0

		for y in 0..<height {
			for x in 0..<width {
				let pixel = pixels[(y * stride) + x]
				red += (pixel >> 16) & 0xFF
				green += (pixel >> 8) & 0xFF
				blue += pixel & 0xFF
			}
		}

		let count = UInt32(width * height)
		return ((red / count) << 16) | ((green / count) << 8) | (blue / count)
	}

	private static func encode(
		_ update: Update,
		of picture: Picture,
		config: WebPConfig,
		cancellation: Cancellation
	) throws -> Data {
		guard !cancellation.isCancelled else {
			throw CancellationError()
		}

		var view = WebPPicture()
		guard
			WebPPictureInit(&view) != 0,
			WebPPictureView(&picture.value, Int32(update.x), Int32(update.y), Int32(update.width), Int32(update.height), &view) != 0
		else {
			throw Error.encodingFailed("Could not crop the frame.")
		}
		defer {
			WebPPictureFree(&view)
		}

		var config = config

		if update.isBlended {
			// The deblocking filter would mix the color of the transparent blocks into the visible ones.
			config.filter_strength = 0
			config.autofilter = 0
		}

		var writer = WebPMemoryWriter()
		WebPMemoryWriterInit(&writer)
		defer {
			WebPMemoryWriterClear(&writer)
		}

		let isEncoded = withUnsafeMutablePointer(to: &writer) {
			view.writer = WebPMemoryWrite
			view.custom_ptr = UnsafeMutableRawPointer($0)
			view.user_data = Unmanaged.passUnretained(cancellation).toOpaque()
			view.progress_hook = { _, picture in
				let cancellation = Unmanaged<Cancellation>.fromOpaque(picture!.pointee.user_data).takeUnretainedValue()
				return cancellation.isCancelled ? 0 : 1
			}

			return withExtendedLifetime(cancellation) {
				WebPEncode(&config, &view) != 0
			}
		}

		guard isEncoded else {
			throw Error.encodingFailed("Could not encode the frame (\(view.error_code.rawValue)).")
		}

		return Data(bytes: writer.mem, count: writer.size)
	}

	/**
	Waits for the oldest frames and stores them until the given number of frames is left.

	- Parameter nextMilliseconds: The time of the frame after the queued ones.
	*/
	private func storeQueuedFrames(untilCount count: Int, nextMilliseconds: Int) throws {
		while queuedFrames.count > count {
			try Task.checkCancellation()
			let frame = queuedFrames.removeFirst()
			try store(frame, endMilliseconds: queuedFrames.first?.milliseconds ?? nextMilliseconds)
		}
	}

	private func store(_ frame: QueuedFrame, endMilliseconds: Int) throws {
		let data = try frame.encoding.data()

		let result = data.withUnsafeBytes {
			var info = WebPMuxFrameInfo()
			info.id = WEBP_CHUNK_ANMF
			info.bitstream = WebPData(bytes: $0.bindMemory(to: UInt8.self).baseAddress, size: $0.count)
			info.x_offset = Int32(frame.update.x)
			info.y_offset = Int32(frame.update.y)
			info.duration = Int32(endMilliseconds - frame.milliseconds)
			info.dispose_method = WEBP_MUX_DISPOSE_NONE
			info.blend_method = frame.update.isBlended ? WEBP_MUX_BLEND : WEBP_MUX_NO_BLEND
			return WebPMuxPushFrame(muxer, &info, 1)
		}

		guard result == WEBP_MUX_OK else {
			throw Error.encodingFailed("Could not store the frame (\(result.rawValue)).")
		}

		storedFrameCount += 1
	}

	private func milliseconds(for presentationTimestamp: Double) -> Int {
		Int(((presentationTimestamp - firstTimestamp) * 1000).rounded())
	}
}

extension WebPEncoder {
	/**
	Measures how many bytes single frames take up in an animation, without creating one.
	*/
	final class FrameMeasurer {
		private let dimensions: (width: Int, height: Int)?
		private let quality: Double
		private let cancellation = Cancellation()
		private var queuedFrames = [Encoding]()
		private var sizes = [Int]()

		init(dimensions: (width: Int, height: Int)?, quality: Double) {
			self.dimensions = dimensions
			self.quality = quality
		}

		deinit {
			cancellation.cancel()
		}

		/**
		Measures the last of the given consecutive frames. The others determine which parts of it have to be stored.
		*/
		func measureLastFrame(of images: [CGImage]) throws {
			guard let image = images.last else {
				return
			}

			// Measuring a frame needs about 40 bytes per pixel, including the previous frames.
			let maximumQueuedBytes = 1_500_000_000
			let pixelCount = dimensions.map { $0.width * $0.height } ?? (image.width * image.height)
			let maximumQueuedFrameCount = (maximumQueuedBytes / max(1, pixelCount * 40)).clamped(to: 1...ProcessInfo.processInfo.activeProcessorCount)
			try finishQueuedFrames(untilCount: maximumQueuedFrameCount - 1)

			queuedFrames.append(Encoding { [dimensions, quality, cancellation] in
				let encoder = try WebPEncoder(dimensions: dimensions, quality: quality, loop: .never)
				return try encoder.encodeLastFrame(of: images, cancellation: cancellation)
			})
		}

		/**
		- Returns: The sizes in the order the frames were added. It's zero if the frame looks the same as the previous one.
		*/
		func finish() throws -> [Int] {
			try finishQueuedFrames(untilCount: 0)
			return sizes
		}

		private func finishQueuedFrames(untilCount count: Int) throws {
			while queuedFrames.count > count {
				try Task.checkCancellation()
				let data = try queuedFrames.removeFirst().data()
				// The header of a frame in an animation is 12 bytes larger than the one of a still image.
				sizes.append(data.isEmpty ? 0 : data.count + 12)
			}
		}
	}

	/**
	- Returns: The data of the last frame, or empty data if it looks the same as the previous one.
	*/
	private func encodeLastFrame(of images: [CGImage], cancellation: Cancellation) throws -> Data {
		// This takes most of the time, but hardly affects the size.
		config.use_sharp_yuv = 0

		for (index, image) in images.enumerated() {
			guard !cancellation.isCancelled else {
				throw CancellationError()
			}

			let pixels = try pixels(of: image)

			if index == 0 {
				try start(firstFrame: pixels, presentationTimestamp: 0)
			}

			let picture = try picture(of: pixels)
			let update = try prepareUpdate(&picture.value)

			if index == images.count - 1, let update {
				return try Self.encode(update, of: picture, config: config, cancellation: cancellation)
			}
		}

		return Data()
	}
}

/**
A picture that frees its pixels when it's no longer used.
*/
private final class Picture: @unchecked Sendable {
	// Only accessed by one thread at a time. The encoder hands it over to the encoding.
	var value = WebPPicture()

	init(width: Int, height: Int) throws {
		guard WebPPictureInit(&value) != 0 else {
			throw WebPEncoder.Error.encodingFailed("Incompatible libwebp version.")
		}

		value.use_argb = 1
		value.width = Int32(width)
		value.height = Int32(height)
	}

	deinit {
		WebPPictureFree(&value)
	}
}

/**
Tells the frames that are being encoded on other threads to stop.
*/
private final class Cancellation: Sendable {
	private let state = Atomic(false)

	var isCancelled: Bool { state.load(ordering: .relaxed) }

	func cancel() {
		state.store(true, ordering: .relaxed)
	}
}

/**
A frame that is being encoded on another thread.
*/
private final class Encoding: @unchecked Sendable {
	private static let queue = DispatchQueue(
		label: "WebPEncoder",
		qos: .userInitiated,
		attributes: .concurrent
	)

	private let group = DispatchGroup()

	// Only accessed by the queue until the group is done and only by the waiting thread after that.
	private var result: Result<Data, any Error>?

	init(_ encode: @escaping @Sendable () throws -> Data) {
		Self.queue.async(group: group) { [self] in
			result = Result(catching: encode)
		}
	}

	/**
	Waits until the frame is encoded.
	*/
	func data() throws -> Data {
		group.wait()

		guard let result else {
			throw WebPEncoder.Error.invalidState
		}

		return try result.get()
	}
}

/**
How much some pixels differ from others.
*/
private struct PixelDifference {
	private(set) var isDifferent = false
	private(set) var isAlphaDifferent = false
	private(set) var isTranslucent = false
	private(set) var largestChannelDifference: UInt8 = 0

	/**
	- Parameter pixels: The new ARGB pixels. Only these are checked for translucency.
	*/
	mutating func add(
		_ pixels: UnsafePointer<UInt32>,
		_ otherPixels: UnsafePointer<UInt32>,
		count: Int
	) {
		var alpha: UInt32 = 0xFF_00_00_00
		for index in 0..<count {
			alpha &= pixels[index]
		}

		if alpha != 0xFF_00_00_00 {
			isTranslucent = true
		}

		// Most of a screen recording does not change, so this is the common path.
		guard memcmp(pixels, otherPixels, count * MemoryLayout<UInt32>.size) != 0 else {
			return
		}

		isDifferent = true

		for index in 0..<count {
			let pixel = pixels[index]
			let otherPixel = otherPixels[index]

			if pixel >> 24 != otherPixel >> 24 {
				isAlphaDifferent = true
			}

			for shift: UInt32 in [0, 8, 16] {
				let channel = UInt8(truncatingIfNeeded: pixel >> shift)
				let otherChannel = UInt8(truncatingIfNeeded: otherPixel >> shift)
				largestChannelDifference = max(largestChannelDifference, max(channel, otherChannel) - min(channel, otherChannel))
			}
		}
	}
}

/**
The smallest rectangle that contains all added blocks.
*/
private struct BlockBounds {
	private(set) var columns = 0..<0
	private(set) var rows = 0..<0

	var count: Int { columns.count * rows.count }

	mutating func add(column: Int, row: Int) {
		guard !columns.isEmpty else {
			columns = column..<(column + 1)
			rows = row..<(row + 1)
			return
		}

		columns = min(columns.lowerBound, column)..<max(columns.upperBound, column + 1)
		rows = min(rows.lowerBound, row)..<max(rows.upperBound, row + 1)
	}
}
