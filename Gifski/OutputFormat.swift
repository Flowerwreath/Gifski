import AppIntents
import CoreGraphics
import Defaults
import UniformTypeIdentifiers

/**
The animated image format to convert to.
*/
enum OutputFormat: String, CaseIterable, Sendable {
	case gif
	case webp

	var title: String {
		switch self {
		case .gif:
			"GIF"
		case .webp:
			"WebP"
		}
	}

	var contentType: UTType {
		switch self {
		case .gif:
			.gif
		case .webp:
			.webP
		}
	}
}

extension OutputFormat: Defaults.Serializable {}

extension OutputFormat: AppEnum {
	static let typeDisplayRepresentation: TypeDisplayRepresentation = "Output Format"

	static let caseDisplayRepresentations: [Self: DisplayRepresentation] = [
		.gif: "GIF",
		.webp: "WebP"
	]
}

/**
An encoder that turns a sequence of frames into animated image data.
*/
protocol AnimatedImageEncoder: AnyObject {
	/**
	Called each time a frame has been encoded. It may be called from any thread.
	*/
	var onProgress: (() -> Void)? { get set }

	/**
	The number of bytes the first frame takes up, or 0 if it's not known.

	It can be much larger than the other frames, as they only store what changed.
	*/
	var firstFrameSize: Int { get }

	/**
	Adds a frame.

	Frames can be added in any order as long as the frame numbers end up being consecutive and start at 0.

	- Parameter presentationTimestamp: In seconds. If the first frame has a non-zero timestamp, all frames are shifted to start at zero and the timestamp is used as the duration of the last frame.
	*/
	func addFrame(
		_ image: CGImage,
		frameNumber: Int,
		presentationTimestamp: Double
	) throws

	func finish() throws -> Data
}

extension Gifski: AnimatedImageEncoder {
	var firstFrameSize: Int { 0 }
}

extension OutputFormat {
	func makeEncoder(
		dimensions: (width: Int, height: Int)?,
		quality: Double,
		loop: Gifski.Loop,
		fast: Bool = false
	) throws -> any AnimatedImageEncoder {
		switch self {
		case .gif:
			try Gifski(
				dimensions: dimensions,
				quality: quality,
				loop: loop,
				fast: fast
			)
		case .webp:
			try WebPEncoder(
				dimensions: dimensions,
				quality: quality,
				loop: loop,
				fast: fast
			)
		}
	}
}
