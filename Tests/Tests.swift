import AVFoundation
import CoreGraphics
import ImageIO
import SwiftUI
import Testing
import UniformTypeIdentifiers
import VideoToolbox
@testable import Gifski

struct Tests {
	private func instant(afterSeconds seconds: Double, from startInstant: ContinuousClock.Instant) -> ContinuousClock.Instant {
		startInstant.advanced(by: .seconds(seconds))
	}

	private func seconds(_ duration: Duration) -> Double {
		Double(duration.nanoseconds) / 1_000_000_000
	}

	private func updateAndRequire(
		_ estimator: inout TimeRemainingEstimator,
		progress: Double,
		instant: ContinuousClock.Instant
	) throws -> Duration {
		let timeRemaining = estimator.update(progress: progress, instant: instant)
		return try #require(timeRemaining)
	}

	private func conversion(
		timeRange: ClosedRange<Double>? = nil,
		quality: Double = 1,
		dimensions: (width: Int, height: Int)? = nil,
		frameRate: Int? = nil,
		loop: WebPEncoder.Loop = .never,
		bounce: Bool = false,
		crop: CropRect? = nil,
		trackPreferredTransform: CGAffineTransform? = nil
	) -> GIFGenerator.Conversion {
		let url = URL(filePath: "/dev/null")

		return .init(
			asset: AVURLAsset(url: url),
			sourceURL: url,
			timeRange: timeRange,
			quality: quality,
			dimensions: dimensions,
			frameRate: frameRate,
			loop: loop,
			bounce: bounce,
			crop: crop,
			trackPreferredTransform: trackPreferredTransform
		)
	}

	private func fullPreviewSettings(
		timeRange: ClosedRange<Double>? = nil,
		speed: Double = 1,
		frameRate: Int = 10,
		duration: Duration = .seconds(10)
	) -> SettingsForFullPreview {
		// Defaults keep each preview-reuse test focused on only the setting it changes.
		.init(
			conversion: conversion(timeRange: timeRange),
			speed: speed,
			frameRate: frameRate,
			assetDuration: duration
		)
	}

	private func pixelBuffer() throws -> CVPixelBuffer {
		var pixelBuffer: CVPixelBuffer?
		let status = CVPixelBufferCreate(
			nil,
			1,
			1,
			kCVPixelFormatType_32BGRA,
			nil,
			&pixelBuffer
		)
		#expect(status == kCVReturnSuccess)
		return try #require(pixelBuffer)
	}

	fileprivate func makeTestVideo() async throws -> URL {
		try await makeTestVideo(frameCount: 4) { frameNumber in
			let color = UInt8(frameNumber * 60)
			return try makePixelBuffer(red: color, green: 255 - color, blue: color / 2)
		}
	}

	fileprivate func makeHorizontalSplitTestVideo() async throws -> URL {
		try await makeTestVideo(frameCount: 3) { _ in
			try makeHorizontalSplitPixelBuffer()
		}
	}

	fileprivate func makeTestVideo(
		frameCount: Int,
		size: Int = 16,
		codec: AVVideoCodecType = .h264,
		mediaTimeScale: CMTimeScale? = nil,
		presentationTimeForFrame: (Int) -> CMTime = { .init(value: CMTimeValue($0), timescale: 2) },
		pixelBufferForFrame: (Int) throws -> CVPixelBuffer
	) async throws -> URL {
		let directory = try URL.uniqueTemporaryDirectory()
		let outputURL = directory.appending(path: "test.mov")
		let writer = try AVAssetWriter(outputURL: outputURL, fileType: .mov)
		let input = AVAssetWriterInput(
			mediaType: .video,
			outputSettings: [
				AVVideoCodecKey: codec,
				AVVideoWidthKey: size,
				AVVideoHeightKey: size
			]
		)
		input.expectsMediaDataInRealTime = false

		if let mediaTimeScale {
			input.mediaTimeScale = mediaTimeScale
		}

		let adaptor = AVAssetWriterInputPixelBufferAdaptor(
			assetWriterInput: input,
			sourcePixelBufferAttributes: [
				kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
				kCVPixelBufferWidthKey as String: size,
				kCVPixelBufferHeightKey as String: size
			]
		)

		try #require(writer.canAdd(input))
		writer.add(input)

		try #require(writer.startWriting())
		writer.startSession(atSourceTime: .zero)

		for frameNumber in 0..<frameCount {
			for _ in 0..<100 {
				guard !input.isReadyForMoreMediaData else {
					break
				}
				if let error = writer.error {
					throw error
				}
				try await Task.sleep(for: .milliseconds(10))
			}
			try #require(input.isReadyForMoreMediaData)

			let pixelBuffer = try pixelBufferForFrame(frameNumber)
			let presentationTime = presentationTimeForFrame(frameNumber)
			try #require(adaptor.append(pixelBuffer, withPresentationTime: presentationTime))
		}

		input.markAsFinished()
		await writer.finishWriting()

		if let error = writer.error {
			throw error
		}
		try #require(writer.status == .completed)
		return outputURL
	}

	/**
	Returns the bundled variable-frame-rate fixture used by the video-composition regression tests.
	*/
	private func variableFrameRateTestVideoURL() throws -> URL {
		guard let url = #bundle.url(forResource: "variable-frame-rate-zero-minimum-duration", withExtension: "mp4") else {
			throw "Missing variable-frame-rate test fixture.".toError
		}

		return url
	}

	/**
	Returns the presentation timestamps of every non-empty sample, optionally rendering the track through a video composition.
	*/
	private func presentationTimestamps(for videoTrack: AVAssetTrack, videoComposition: AVVideoComposition? = nil) async throws -> [CMTime] {
		let asset = try #require(videoTrack.asset)
		let reader = try AVAssetReader(asset: asset)
		let output: AVAssetReaderOutput
		if let videoComposition {
			let compositionOutput = AVAssetReaderVideoCompositionOutput(videoTracks: [videoTrack], videoSettings: CVPixelBuffer.bgra32Attributes)
			compositionOutput.videoComposition = videoComposition
			output = compositionOutput
		} else {
			output = AVAssetReaderTrackOutput(track: videoTrack, outputSettings: nil)
		}
		let provider = reader.outputProvider(for: output)
		try reader.start()
		defer {
			if reader.status == .reading {
				reader.cancelReading()
			}
		}

		var timestamps = [CMTime]()
		while let sampleBuffer = try await provider.next() {
			guard sampleBuffer.sampleCount > 0 else {
				continue
			}

			timestamps.append(sampleBuffer.outputPresentationTimeStamp)
		}

		return timestamps.sorted()
	}

	/**
	Checks that two timestamp collections describe the same presentation timing after normalizing their start times.
	*/
	private func expectSamePresentationTiming(_ expectedTimestamps: [CMTime], _ actualTimestamps: [CMTime]) throws {
		try #require(actualTimestamps.count == expectedTimestamps.count)

		let expectedStart = try #require(expectedTimestamps.first)
		let actualStart = try #require(actualTimestamps.first)
		for (expectedTimestamp, actualTimestamp) in zip(expectedTimestamps, actualTimestamps) {
			let normalizedExpectedTimestamp = (expectedTimestamp - expectedStart).seconds
			let normalizedActualTimestamp = (actualTimestamp - actualStart).seconds
			#expect(abs(normalizedActualTimestamp - normalizedExpectedTimestamp) < 0.001)
		}
	}

	fileprivate func makePixelBuffer(
		red: UInt8,
		green: UInt8,
		blue: UInt8
	) throws -> CVPixelBuffer {
		try makePixelBuffer { _, _ in
			(red, green, blue)
		}
	}

	private func makeHorizontalSplitPixelBuffer() throws -> CVPixelBuffer {
		try makePixelBuffer { x, width in
			let red: UInt8 = x < width / 2 ? 255 : 0
			return (red, 0, 0)
		}
	}

	fileprivate func makePixelBuffer(size: Int = 16, pixelColor: (_ x: Int, _ totalWidth: Int) -> (red: UInt8, green: UInt8, blue: UInt8)) throws -> CVPixelBuffer {
		var newPixelBuffer: CVPixelBuffer?
		let status = CVPixelBufferCreate(
			nil,
			size,
			size,
			kCVPixelFormatType_32BGRA,
			nil,
			&newPixelBuffer
		)
		try #require(status == kCVReturnSuccess)
		let pixelBuffer = try #require(newPixelBuffer)

		CVPixelBufferLockBaseAddress(pixelBuffer, [])
		defer {
			CVPixelBufferUnlockBaseAddress(pixelBuffer, [])
		}

		guard let baseAddress = CVPixelBufferGetBaseAddress(pixelBuffer) else {
			throw "Could not access pixel buffer storage.".toError
		}

		let bytesPerRow = CVPixelBufferGetBytesPerRow(pixelBuffer)
		let height = CVPixelBufferGetHeight(pixelBuffer)
		let width = CVPixelBufferGetWidth(pixelBuffer)
		let buffer = baseAddress.bindMemory(to: UInt8.self, capacity: bytesPerRow * height)

		for y in 0..<height {
			for x in 0..<width {
				let offset = (y * bytesPerRow) + (x * 4)
				let color = pixelColor(x, width)
				buffer[offset] = color.blue
				buffer[offset + 1] = color.green
				buffer[offset + 2] = color.red
				buffer[offset + 3] = 255
			}
		}

		return pixelBuffer
	}

	/**
	Left half opaque red, right half fully transparent.
	*/
	fileprivate func makeTransparentPixelBuffer() throws -> CVPixelBuffer {
		var newPixelBuffer: CVPixelBuffer?
		let status = CVPixelBufferCreate(
			nil,
			16,
			16,
			kCVPixelFormatType_32BGRA,
			nil,
			&newPixelBuffer
		)
		try #require(status == kCVReturnSuccess)
		let pixelBuffer = try #require(newPixelBuffer)

		CVPixelBufferLockBaseAddress(pixelBuffer, [])
		defer {
			CVPixelBufferUnlockBaseAddress(pixelBuffer, [])
		}

		guard let baseAddress = CVPixelBufferGetBaseAddress(pixelBuffer) else {
			throw "Could not access pixel buffer storage.".toError
		}

		let bytesPerRow = CVPixelBufferGetBytesPerRow(pixelBuffer)
		let height = CVPixelBufferGetHeight(pixelBuffer)
		let width = CVPixelBufferGetWidth(pixelBuffer)
		let buffer = baseAddress.bindMemory(to: UInt8.self, capacity: bytesPerRow * height)

		for y in 0..<height {
			for x in 0..<width {
				let offset = (y * bytesPerRow) + (x * 4)
				let isOpaque = x < width / 2
				buffer[offset] = 0 // Blue
				buffer[offset + 1] = 0 // Green
				buffer[offset + 2] = isOpaque ? 255 : 0 // Red
				buffer[offset + 3] = isOpaque ? 255 : 0 // Alpha
			}
		}

		return pixelBuffer
	}

	fileprivate func transparentPixelCount(gifData: Data, frameIndex: Int) throws -> Int {
		let imageSource = try #require(CGImageSourceCreateWithData(gifData as CFData, nil))
		let image = try #require(CGImageSourceCreateImageAtIndex(imageSource, frameIndex, nil))
		return try transparentPixelCount(in: image)
	}

	/**
	Counts fully transparent pixels in a decoded image, independently of whether its format declares an alpha channel.
	*/
	fileprivate func transparentPixelCount(in image: CGImage) throws -> Int {
		let width = image.width
		let height = image.height
		var pixels = [UInt8](repeating: 0, count: width * height * 4)
		let context = try #require(CGContext(
			data: &pixels,
			width: width,
			height: height,
			bitsPerComponent: 8,
			bytesPerRow: width * 4,
			space: CGColorSpaceCreateDeviceRGB(),
			bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
		))

		context.draw(image, in: .init(x: 0, y: 0, width: Double(width), height: Double(height)))

		var count = 0
		for offset in stride(from: 3, to: pixels.count, by: 4) where pixels[offset] == 0 {
			count += 1
		}

		return count
	}

	fileprivate func makeHorizontalSplitCGImage() throws -> CGImage {
		let pixelBuffer = try makeHorizontalSplitPixelBuffer()
		var cgImage: CGImage?
		let status = VTCreateCGImageFromCVPixelBuffer(pixelBuffer, options: nil, imageOut: &cgImage)
		try #require(status == noErr)
		return try #require(cgImage)
	}

	fileprivate func imageDimensions(gifData: Data) throws -> CGSize {
		let imageSource = try #require(CGImageSourceCreateWithData(gifData as CFData, nil))
		let image = try #require(CGImageSourceCreateImageAtIndex(imageSource, 0, nil))
		return .init(width: image.width, height: image.height)
	}

	fileprivate func averageRedValue(gifData: Data, frameIndex: Int) throws -> Double {
		let imageSource = try #require(CGImageSourceCreateWithData(gifData as CFData, nil))
		let image = try #require(CGImageSourceCreateImageAtIndex(imageSource, frameIndex, nil))
		let width = image.width
		let height = image.height
		var pixels = [UInt8](repeating: 0, count: width * height * 4)
		let context = try #require(CGContext(
			data: &pixels,
			width: width,
			height: height,
			bitsPerComponent: 8,
			bytesPerRow: width * 4,
			space: CGColorSpaceCreateDeviceRGB(),
			bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
		))

		context.draw(image, in: .init(x: 0, y: 0, width: Double(width), height: Double(height)))

		var redTotal = 0
		for offset in stride(from: 0, to: pixels.count, by: 4) {
			redTotal += Int(pixels[offset])
		}

		return Double(redTotal) / Double(width * height)
	}

	@Test
	func exportModifiedVideoStateUpdatesProgressSheetVisibilityOnlyWhileExporting() {
		let task = Task {}
		defer {
			task.cancel()
		}
		var state = ExportModifiedVideoState.exporting(task, shouldShowProgressSheet: false)

		let updatedWhileExporting = state.updateProgressSheetVisibility(true)

		#expect(updatedWhileExporting)
		#expect(state == .exporting(task, shouldShowProgressSheet: true))

		state = .idle

		let updatedWhileIdle = state.updateProgressSheetVisibility(true)

		#expect(!updatedWhileIdle)
		#expect(state == .idle)

		state = .finished(URL(filePath: "/dev/null"))

		let updatedWhileFinished = state.updateProgressSheetVisibility(true)

		#expect(!updatedWhileFinished)
		#expect(state == .finished(URL(filePath: "/dev/null")))
	}

	@Test
	func `frame duration is derived from frame rate`() {
		#expect(CMTime.frameDuration(frameRate: 24) == .init(value: 1, timescale: 24))
		#expect(CMTime.frameDuration(frameRate: 2000) == .init(value: 1, timescale: 2000))
	}

	@Test
	func `frame duration preserves fractional frame rates`() {
		#expect(CMTime.frameDuration(frameRate: 23.976) == .init(value: 1001, timescale: 24_000))
		#expect(CMTime.frameDuration(frameRate: 29.97) == .init(value: 1001, timescale: 30_000))
		#expect(CMTime.frameDuration(frameRate: 59.94) == .init(value: 1001, timescale: 60_000))
	}

	@Test
	func `frame duration is nil for unusable frame rates`() {
		#expect(CMTime.frameDuration(frameRate: 0) == nil)
		#expect(CMTime.frameDuration(frameRate: -24) == nil)
		#expect(CMTime.frameDuration(frameRate: .nan) == nil)
		#expect(CMTime.frameDuration(frameRate: .infinity) == nil)
		#expect(CMTime.frameDuration(frameRate: .greatestFiniteMagnitude) == nil)
	}

	@Test
	func `positive time excludes zero, negative, and non-numeric times`() {
		#expect(CMTime(value: 1, timescale: 24).isPositive)
		#expect(!CMTime.zero.isPositive)
		#expect(!CMTime(value: -1, timescale: 24).isPositive)
		#expect(!CMTime.invalid.isPositive)
		#expect(!CMTime.indefinite.isPositive)
		#expect(!CMTime.positiveInfinity.isPositive)
	}

	@Test
	func `common cancellation errors are recognized`() {
		let errors: [Error] = [
			CancellationError(),
			URLError(.cancelled),
			CocoaError(.userCancelled),
			NSError(domain: AVFoundationErrorDomain, code: AVError.operationCancelled.rawValue)
		]

		for error in errors {
			#expect(error.isCancelled)
		}
	}

	@Test
	func `ordinary errors are not treated as cancellation`() {
		let errors: [Error] = [
			URLError(.timedOut),
			CocoaError(.fileReadNoSuchFile),
			NSError(domain: AVFoundationErrorDomain, code: AVError.exportFailed.rawValue),
			NSError(domain: "UnrelatedError", code: URLError.cancelled.rawValue)
		]

		for error in errors {
			#expect(!error.isCancelled)
		}
	}

	@Test
	func keyframeInfoCancelsCompressedSampleReadOnExit() async throws {
		let videoURL = try await makeTestVideo()
		let asset = AVURLAsset(url: videoURL)
		let track = try #require(try await asset.firstVideoTrack)

		let info = try #require(try await track.keyframeInfo())

		#expect(info.frameCount == 4)
		#expect(info.keyframeCount > 0)
	}

	@Test
	func blankFrameTrimmingCancelsCompressedSampleReadOnExit() async throws {
		let videoURL = try await makeTestVideo()
		let asset = AVURLAsset(url: videoURL)
		let track = try #require(try await asset.firstVideoTrack)
		let originalTimeRange = try await track.load(.timeRange)

		let trimmedTrack = try await track.trimmingBlankFrames()
		let trimmedTimeRange = try await trimmedTrack.load(.timeRange)

		#expect(trimmedTimeRange == originalTimeRange)
	}

	@Test
	func fullPreviewWithNoGeneratedFramesThrowsInsteadOfCrashing() async throws {
		let event = FullPreviewGenerationEvent.ready(
			settings: .init(
				conversion: conversion(),
				speed: 1,
				frameRate: 10,
				assetDuration: .seconds(1)
			),
			gifData: [],
			requestID: 0
		)

		let originalFrame = try pixelBuffer()

		await #expect(throws: (any Error).self) {
			_ = try await event.getPreviewFrame(
				originalFrame: originalFrame,
				compositionTime: .zero
			)
		}
	}

	@Test
	func fullPreviewReusesReadyPreviewWhenNewTimeRangeIsContained() {
		// A finished full preview can satisfy narrower trim ranges because it already has frames for the requested slice.
		let oldSettings = fullPreviewSettings(timeRange: 0...10)
		let newSettings = fullPreviewSettings(timeRange: 2...4)

		let needsNewPreview = oldSettings.areSettingsDifferentEnoughForANewFullPreview(
			newSettings: newSettings,
			areCurrentlyGenerating: false,
			oldRequestID: 1,
			newRequestID: 2
		)

		#expect(!needsNewPreview)
	}

	@Test
	func fullPreviewRegeneratesForContainedTimeRangeWhileGenerating() {
		// While generation is in progress, there is no completed frame cache to slice from yet.
		let oldSettings = fullPreviewSettings(timeRange: 0...10)
		let newSettings = fullPreviewSettings(timeRange: 2...4)

		let needsNewPreview = oldSettings.areSettingsDifferentEnoughForANewFullPreview(
			newSettings: newSettings,
			areCurrentlyGenerating: true,
			oldRequestID: 1,
			newRequestID: 2
		)

		#expect(needsNewPreview)
	}

	@Test
	func fullPreviewRegeneratesWhenFrameRateChanges() {
		let oldSettings = fullPreviewSettings(frameRate: 10)
		let newSettings = fullPreviewSettings(frameRate: 12)

		let needsNewPreview = oldSettings.areSettingsDifferentEnoughForANewFullPreview(
			newSettings: newSettings,
			areCurrentlyGenerating: false,
			oldRequestID: 1,
			newRequestID: 2
		)

		#expect(needsNewPreview)
	}

	@Test
	func fullPreviewRegeneratesWhenAssetDurationChanges() {
		let oldSettings = fullPreviewSettings(duration: .seconds(10))
		let newSettings = fullPreviewSettings(duration: .seconds(12))

		let needsNewPreview = oldSettings.areSettingsDifferentEnoughForANewFullPreview(
			newSettings: newSettings,
			areCurrentlyGenerating: false,
			oldRequestID: 1,
			newRequestID: 2
		)

		#expect(needsNewPreview)
	}

	@Test
	func fullPreviewReusesReadyPreviewWhenBothTimeRangesAreNil() {
		let oldSettings = fullPreviewSettings()
		let newSettings = fullPreviewSettings()

		let needsNewPreview = oldSettings.areSettingsDifferentEnoughForANewFullPreview(
			newSettings: newSettings,
			areCurrentlyGenerating: false,
			oldRequestID: 1,
			newRequestID: 2
		)

		#expect(!needsNewPreview)
	}

	@Test
	func fullPreviewReusesReadyPreviewWhenOldTimeRangeIsNilAndNewIsExplicit() {
		// nil means the full duration was previewed, so any explicit sub-range is a subset.
		let oldSettings = fullPreviewSettings()
		let newSettings = fullPreviewSettings(timeRange: 2...4)

		let needsNewPreview = oldSettings.areSettingsDifferentEnoughForANewFullPreview(
			newSettings: newSettings,
			areCurrentlyGenerating: false,
			oldRequestID: 1,
			newRequestID: 2
		)

		#expect(!needsNewPreview)
	}

	@Test
	func fullPreviewRegeneratesWhenNewTimeRangeIsWiderThanOld() {
		// Old previewed a sub-range, new wants the full duration.
		let oldSettings = fullPreviewSettings(timeRange: 2...4)
		let newSettings = fullPreviewSettings()

		let needsNewPreview = oldSettings.areSettingsDifferentEnoughForANewFullPreview(
			newSettings: newSettings,
			areCurrentlyGenerating: false,
			oldRequestID: 1,
			newRequestID: 2
		)

		#expect(needsNewPreview)
	}

	@Test
	func fullPreviewRegeneratesWhenSpeedChanges() {
		let oldSettings = fullPreviewSettings(speed: 1)
		let newSettings = fullPreviewSettings(speed: 2)

		let needsNewPreview = oldSettings.areSettingsDifferentEnoughForANewFullPreview(
			newSettings: newSettings,
			areCurrentlyGenerating: false,
			oldRequestID: 1,
			newRequestID: 2
		)

		#expect(needsNewPreview)
	}

	@Test
	func fullPreviewConversionUsesExplicitPreviewFrameRate() {
		// Full preview strips loop/bounce, but must use the frame rate already adjusted for output speed.
		let settings = SettingsForFullPreview(
			conversion: conversion(
				timeRange: 2...4,
				dimensions: (width: 320, height: 240),
				frameRate: 50,
				loop: .forever,
				bounce: true,
				trackPreferredTransform: .init(translationX: 10, y: 20)
			),
			speed: 1,
			frameRate: 12,
			assetDuration: .seconds(10)
		)

		let converted = settings.conversion.toConversion(
			asset: AVURLAsset(url: URL(filePath: "/dev/null")),
			frameRate: settings.frameRate
		)

		#expect(converted.timeRange == 2...4)
		#expect(converted.dimensions?.width == 320)
		#expect(converted.dimensions?.height == 240)
		#expect(converted.frameRate == 12)
		#expect(!converted.loop.isLooping)
		#expect(!converted.bounce)
		#expect(converted.trackPreferredTransform == .init(translationX: 10, y: 20))
	}

	@Test
	func exportModifiedVideoCreatesMovieFromVideoAsset() async throws {
		let videoURL = try await makeTestVideo()
		defer {
			try? videoURL.deletingLastPathComponent().delete()
		}

		let outputURL = try await exportModifiedVideo(
			conversion: .init(
				asset: AVURLAsset(url: videoURL),
				sourceURL: videoURL,
				timeRange: 0...1.5,
				quality: 1,
				dimensions: (width: 8, height: 8),
				frameRate: 2,
				loop: .never,
				bounce: false,
				crop: .init(x: 0.25, y: 0.25, width: 0.5, height: 0.5)
			)
		)
		defer {
			try? outputURL.delete()
		}

		let asset = AVURLAsset(url: outputURL)
		#expect(outputURL.exists)
		#expect(try await asset.dimensions == .init(width: 8, height: 8))
		#expect(try await asset.load(.duration).seconds > 0)
	}

	@Test
	func `modified video export preserves variable frame rate timing`() async throws {
		let videoURL = try variableFrameRateTestVideoURL()

		let asset = AVURLAsset(url: videoURL)
		let videoTrack = try #require(try await asset.firstVideoTrack)
		#expect(try await videoTrack.load(.minFrameDuration) == .zero)
		let sourceTimestamps = try await presentationTimestamps(for: videoTrack)
		let sourceFrameIntervals = zip(sourceTimestamps, sourceTimestamps.dropFirst()).map { $1 - $0 }
		let firstSourceFrameInterval = try #require(sourceFrameIntervals.first)
		#expect(sourceFrameIntervals.contains { $0 != firstSourceFrameInterval })
		let previewableComposition = try await PreviewableComposition(asset: asset)

		let outputURL = try await exportModifiedVideo(
			conversion: .init(
				asset: previewableComposition,
				sourceURL: videoURL,
				quality: 1,
				dimensions: (width: 8, height: 8),
				frameRate: 2,
				loop: .never,
				bounce: false
			)
		)
		defer {
			try? outputURL.delete()
		}

		let outputAsset = AVURLAsset(url: outputURL)
		let outputVideoTrack = try #require(try await outputAsset.firstVideoTrack)
		let outputTimestamps = try await presentationTimestamps(for: outputVideoTrack)
		#expect(outputURL.exists)
		#expect(try await outputAsset.dimensions == .init(width: 8, height: 8))
		#expect(try await outputAsset.load(.duration).seconds > 0)
		try expectSamePresentationTiming(sourceTimestamps, outputTimestamps)
	}

	@Test
	func `previewable composition renders variable frame rate video at nominal frame rate`() async throws {
		let videoURL = try variableFrameRateTestVideoURL()

		let asset = AVURLAsset(url: videoURL)
		let videoTrack = try #require(try await asset.firstVideoTrack)
		#expect(try await videoTrack.load(.minFrameDuration) == .zero)
		#expect(try await videoTrack.frameRate == 4)

		let previewableComposition = try await PreviewableComposition(asset: asset)
		let previewableVideoTrack = try #require(try await previewableComposition.firstVideoTrack)
		#expect(previewableComposition.videoComposition.frameDuration == .init(value: 1, timescale: 4))
		#expect(previewableComposition.videoComposition.sourceTrackIDForFrameTiming == kCMPersistentTrackID_Invalid)
		let previewTimestamps = try await presentationTimestamps(for: previewableVideoTrack, videoComposition: previewableComposition.videoComposition)
		// The source frame at 1/6 second becomes a new 4 FPS output frame at 1/4 second. Source-timed rendering skips that preview update.
		#expect(previewTimestamps.contains(.init(value: 1, timescale: 4)))
	}

	@Test
	func `previewable composition uses speed adjusted frame rate`() async throws {
		let videoURL = try await makeTestVideo()
		defer {
			try? videoURL.deletingLastPathComponent().delete()
		}

		let asset = AVURLAsset(url: videoURL)
		let sourceVideoTrack = try #require(try await asset.firstVideoTrack)
		let speedAdjustedAsset = try #require(try await sourceVideoTrack.extractToNewAssetAndChangeSpeed(to: 2))
		let speedAdjustedVideoTrack = try #require(try await speedAdjustedAsset.firstVideoTrack)
		#expect(try await speedAdjustedVideoTrack.frameRate == 4)
		#expect(try await speedAdjustedVideoTrack.load(.minFrameDuration) == .init(value: 1, timescale: 2))
		let speedAdjustedTimestamps = try await presentationTimestamps(for: speedAdjustedVideoTrack)

		let previewableComposition = try await PreviewableComposition(asset: speedAdjustedAsset)
		#expect(previewableComposition.videoComposition.frameDuration == .init(value: 1, timescale: 4))

		let outputURL = try await exportModifiedVideo(
			conversion: .init(
				asset: previewableComposition,
				sourceURL: videoURL,
				quality: 1,
				dimensions: (width: 16, height: 16),
				frameRate: 2,
				loop: .never,
				bounce: false
			)
		)
		defer {
			try? outputURL.delete()
		}

		let outputAsset = AVURLAsset(url: outputURL)
		let outputVideoTrack = try #require(try await outputAsset.firstVideoTrack)
		let outputTimestamps = try await presentationTimestamps(for: outputVideoTrack)
		try expectSamePresentationTiming(speedAdjustedTimestamps, outputTimestamps)
	}

	@Test(arguments: [[0, 2, 4, 6], [0, 1, 4, 6]])
	func `modified video export preserves alpha and source frame timing`(frameOffsets: [Int]) async throws {
		let sourceTimestamps = frameOffsets.map { CMTime(value: CMTimeValue($0), timescale: 4) }
		let videoURL = try await makeTestVideo(
			frameCount: sourceTimestamps.count,
			codec: .proRes4444,
			presentationTimeForFrame: { sourceTimestamps[$0] }
		) { _ in
			try makeTransparentPixelBuffer()
		}
		defer {
			try? videoURL.deletingLastPathComponent().delete()
		}

		let asset = AVURLAsset(url: videoURL)
		let previewableComposition = try await PreviewableComposition(asset: asset)
		let outputURL = try await exportModifiedVideo(
			conversion: .init(
				asset: previewableComposition,
				sourceURL: videoURL,
				quality: 1,
				dimensions: (width: 16, height: 16),
				frameRate: 2,
				loop: .never,
				bounce: false
			)
		)
		defer {
			try? outputURL.delete()
		}

		// An alpha-capable source must export as an alpha-capable format (HEVC with alpha in a `.mov`) so transparency is not flattened.
		#expect(outputURL.pathExtension == "mov")
		let outputAsset = AVURLAsset(url: outputURL)
		let outputTrack = try #require(try await outputAsset.firstVideoTrack)
		#expect(try await outputTrack.hasAlphaChannel)
		let outputTimestamps = try await presentationTimestamps(for: outputTrack)
		try expectSamePresentationTiming(sourceTimestamps, outputTimestamps)

		for timestamp in outputTimestamps {
			let image = try #require(try await outputAsset.image(at: timestamp))
			// The right half must remain transparent, while the left half must remain opaque.
			let transparentCount = try transparentPixelCount(in: image)
			#expect(transparentCount > 96)
			#expect(transparentCount < 160)
		}
	}

	@Test
	func effectiveFrameRateRangeUsesSpeedAdjustedVideoFrameRate() {
		#expect(29.97.effectiveFrameRateRange(speed: 1) == 3...30)
		#expect(29.97.effectiveFrameRateRange(speed: 2) == 3...60)
		#expect(29.97.effectiveFrameRateRange(speed: 0.5) == 3...15)
		#expect(59.94.effectiveFrameRateRange(speed: 1) == 3...60)
		#expect(120.0.effectiveFrameRateRange(speed: 1) == 3...60)
		#expect(2.0.effectiveFrameRateRange(speed: 1) == 3...3)
	}

	@Test(arguments: [
		(59.94, 60, 60_000.0 / 1001),
		(29.97, 30, 30_000.0 / 1001),
		(23.976, 24, 24_000.0 / 1001),
		(60, 60, 60),
		(10, 10, 10),
		(4, 4, 4),
		(59.94, 30, 30),
		(120, 60, 60)
	])
	func `output frame rate keeps the exact rate of NTSC video`(videoFrameRate: Double, wholeFrameRate: Int, expectedFrameRate: Double) {
		#expect(videoFrameRate.outputFrameRate(forWholeFrameRate: wholeFrameRate) == expectedFrameRate)
	}

	@Test
	func timeRemainingEstimatorReturnsNilUntilProgressAdvances() async throws {
		var estimator = TimeRemainingEstimator(smoothingFactor: 0.5)
		let startInstant = ContinuousClock().now

		#expect(estimator.update(progress: 0.1, instant: instant(afterSeconds: 0, from: startInstant)) == nil)
		#expect(estimator.update(progress: 0.1, instant: instant(afterSeconds: 1, from: startInstant)) == nil)

		let timeRemaining = try updateAndRequire(&estimator, progress: 0.2, instant: instant(afterSeconds: 2, from: startInstant))
		#expect(timeRemaining > .zero)
	}

	@Test
	func timeRemainingEstimatorUsesExponentialSmoothing() async throws {
		var estimator = TimeRemainingEstimator(smoothingFactor: 0.5)
		let startInstant = ContinuousClock().now

		_ = estimator.update(progress: 0.1, instant: instant(afterSeconds: 0, from: startInstant))
		_ = estimator.update(progress: 0.3, instant: instant(afterSeconds: 2, from: startInstant))

		let timeRemaining = try updateAndRequire(&estimator, progress: 0.4, instant: instant(afterSeconds: 4, from: startInstant))

		let expectedTimeRemaining = 8.0
		let difference = abs(seconds(timeRemaining) - expectedTimeRemaining)
		#expect(difference < 0.0001)
	}

	@Test
	func timeRemainingEstimatorIgnoresZeroTimeDeltaForSpeedUpdates() async throws {
		var estimator = TimeRemainingEstimator(smoothingFactor: 1)
		let startInstant = ContinuousClock().now

		_ = estimator.update(progress: 0.1, instant: instant(afterSeconds: 0, from: startInstant))
		let baselineRemaining = try updateAndRequire(&estimator, progress: 0.2, instant: instant(afterSeconds: 2, from: startInstant))

		let unchangedTimeRemaining = try updateAndRequire(&estimator, progress: 0.3, instant: instant(afterSeconds: 2, from: startInstant))
		let unchangedDifference = abs(seconds(unchangedTimeRemaining) - 14.0)
		#expect(unchangedDifference < 0.0001)

		let laterTimeRemaining = try updateAndRequire(&estimator, progress: 0.4, instant: instant(afterSeconds: 4, from: startInstant))
		#expect(laterTimeRemaining < baselineRemaining)
	}

	@Test
	func timeRemainingEstimatorUsesInstantaneousSpeedWhenSmoothingFactorIsOne() async throws {
		var estimator = TimeRemainingEstimator(smoothingFactor: 1)
		let startInstant = ContinuousClock().now

		_ = estimator.update(progress: 0.1, instant: instant(afterSeconds: 0, from: startInstant))
		_ = estimator.update(progress: 0.2, instant: instant(afterSeconds: 2, from: startInstant))

		let timeRemaining = try updateAndRequire(&estimator, progress: 0.4, instant: instant(afterSeconds: 3, from: startInstant))

		let expectedTimeRemaining = 3.0
		let difference = abs(seconds(timeRemaining) - expectedTimeRemaining)
		#expect(difference < 0.0001)
	}

	@Test
	func timeRemainingEstimatorReturnsZeroAtCompletion() async throws {
		var estimator = TimeRemainingEstimator(smoothingFactor: 0.5)
		let startInstant = ContinuousClock().now

		_ = estimator.update(progress: 0.1, instant: instant(afterSeconds: 0, from: startInstant))
		_ = estimator.update(progress: 0.2, instant: instant(afterSeconds: 2, from: startInstant))

		let timeRemaining = try updateAndRequire(&estimator, progress: 1, instant: instant(afterSeconds: 4, from: startInstant))
		#expect(timeRemaining == .zero)
	}

	@Test
	func timeRemainingEstimatorHandlesRegressingProgress() async throws {
		var estimator = TimeRemainingEstimator(smoothingFactor: 1)
		let startInstant = ContinuousClock().now

		_ = estimator.update(progress: 0.1, instant: instant(afterSeconds: 0, from: startInstant))
		let baselineRemaining = try updateAndRequire(&estimator, progress: 0.2, instant: instant(afterSeconds: 2, from: startInstant))

		let regressedRemaining = try updateAndRequire(&estimator, progress: 0.15, instant: instant(afterSeconds: 3, from: startInstant))
		#expect(regressedRemaining > baselineRemaining)
	}

	@Test
	func timeRemainingEstimatorDecreasesWithConstantSpeed() async throws {
		var estimator = TimeRemainingEstimator(smoothingFactor: 1)
		let startInstant = ContinuousClock().now

		_ = estimator.update(progress: 0.1, instant: instant(afterSeconds: 0, from: startInstant))
		let firstRemaining = try updateAndRequire(&estimator, progress: 0.2, instant: instant(afterSeconds: 2, from: startInstant))
		let secondRemaining = try updateAndRequire(&estimator, progress: 0.3, instant: instant(afterSeconds: 4, from: startInstant))
		let thirdRemaining = try updateAndRequire(&estimator, progress: 0.4, instant: instant(afterSeconds: 6, from: startInstant))

		#expect(secondRemaining < firstRemaining)
		#expect(thirdRemaining < secondRemaining)
	}

	@Test
	func timeRemainingEstimatorIgnoresSamplesBelowMinimumInterval() async throws {
		var estimator = TimeRemainingEstimator(
			smoothingFactor: 1,
			minimumSampleInterval: .seconds(1)
		)
		let startInstant = ContinuousClock().now

		_ = estimator.update(progress: 0.1, instant: instant(afterSeconds: 0, from: startInstant))
		#expect(estimator.update(progress: 0.2, instant: instant(afterSeconds: 0.5, from: startInstant)) == nil)

		let timeRemaining = try updateAndRequire(&estimator, progress: 0.3, instant: instant(afterSeconds: 1.5, from: startInstant))

		let expectedTimeRemaining = 5.25
		let difference = abs(seconds(timeRemaining) - expectedTimeRemaining)
		#expect(difference < 0.0001)
	}

	@Test
	func timeRemainingEstimatorQuantizesSeconds() async throws {
		let quantizedRemaining = TimeRemainingEstimator.quantizedRemaining(
			remaining: .seconds(41),
			secondsStep: .seconds(10),
			secondsDisplayThreshold: .seconds(60)
		)

		#expect(quantizedRemaining == .seconds(40))
	}

	@Test
	func timeRemainingEstimatorClampsSubStepSeconds() async throws {
		let quantizedRemaining = TimeRemainingEstimator.quantizedRemaining(
			remaining: .seconds(7),
			secondsStep: .seconds(10),
			secondsDisplayThreshold: .seconds(60)
		)

		#expect(quantizedRemaining == .seconds(10))
	}

	@Test
	func timeRemainingEstimatorQuantizesMinutesAboveThreshold() async throws {
		let quantizedRemaining = TimeRemainingEstimator.quantizedRemaining(
			remaining: .seconds(80),
			secondsStep: .seconds(10),
			secondsDisplayThreshold: .seconds(60)
		)

		#expect(quantizedRemaining == .seconds(60))
	}

	@Test
	func timeRemainingEstimatorThrottlesUpdates() async throws {
		var estimator = TimeRemainingEstimator(
			minimumUpdateInterval: .seconds(5),
			secondsStep: .seconds(10),
			secondsDisplayThreshold: .seconds(60)
		)
		let startInstant = ContinuousClock().now

		let firstUpdate = estimator.updatePresentation(
			remaining: .seconds(50),
			now: instant(afterSeconds: 0, from: startInstant)
		)
		#expect(firstUpdate == .seconds(50))

		let secondUpdate = estimator.updatePresentation(
			remaining: .seconds(40),
			now: instant(afterSeconds: 2, from: startInstant)
		)
		#expect(secondUpdate == nil)

		let thirdUpdate = estimator.updatePresentation(
			remaining: .seconds(40),
			now: instant(afterSeconds: 6, from: startInstant)
		)
		#expect(thirdUpdate == .seconds(40))
	}

	@Test
	func timeRemainingEstimatorDoesNotIncreasePresentedRemaining() async throws {
		var estimator = TimeRemainingEstimator(
			minimumUpdateInterval: .zero,
			secondsStep: .seconds(10),
			secondsDisplayThreshold: .seconds(60)
		)
		let startInstant = ContinuousClock().now

		let firstUpdate = estimator.updatePresentation(
			remaining: .seconds(40),
			now: instant(afterSeconds: 0, from: startInstant)
		)
		#expect(firstUpdate == .seconds(40))

		let increasedUpdate = estimator.updatePresentation(
			remaining: .seconds(50),
			now: instant(afterSeconds: 1, from: startInstant)
		)
		#expect(increasedUpdate == nil)

		let decreasedUpdate = estimator.updatePresentation(
			remaining: .seconds(30),
			now: instant(afterSeconds: 2, from: startInstant)
		)
		#expect(decreasedUpdate == .seconds(30))
	}

	@Test
	func timeRemainingEstimatorUpdatesWhenSecondsStyleChanges() async throws {
		var estimator = TimeRemainingEstimator(
			minimumUpdateInterval: .seconds(5),
			secondsStep: .seconds(10),
			secondsDisplayThreshold: .seconds(60)
		)
		let startInstant = ContinuousClock().now

		let firstUpdate = estimator.updatePresentation(
			remaining: .seconds(61),
			now: instant(afterSeconds: 0, from: startInstant)
		)
		#expect(firstUpdate == .seconds(60))

		let secondUpdate = estimator.updatePresentation(
			remaining: .seconds(49),
			now: instant(afterSeconds: 1, from: startInstant)
		)
		#expect(secondUpdate == .seconds(40))
	}

	@Test
	func timeRemainingEstimatorShowsMinutesAtThreshold() async throws {
		var estimator = TimeRemainingEstimator(
			minimumUpdateInterval: .zero,
			secondsStep: .seconds(10),
			secondsDisplayThreshold: .seconds(60)
		)
		let startInstant = ContinuousClock().now

		let update = estimator.updatePresentation(
			remaining: .seconds(59),
			now: instant(afterSeconds: 0, from: startInstant)
		)

		#expect(update == .seconds(50))
	}

	@Test
	func percentFormattedMarksPixelDimensionsAsApproximate() async throws {
		let originalSize = CGSize(width: 1920, height: 1080)
		let pixelDimensions = Dimensions.pixels(CGSize(width: 800, height: 450), originalSize: originalSize)
		#expect(pixelDimensions.percentFormatted.hasPrefix("~"))

		let percentDimensions = Dimensions.percent(0.5, originalSize: originalSize)
		#expect(!percentDimensions.percentFormatted.hasPrefix("~"))
	}

	@Test
	func settingOriginalSizePreservesPixelValue() {
		let dimensions = Dimensions.pixels(
			CGSize(width: 800, height: 450),
			originalSize: CGSize(width: 1920, height: 1080)
		)

		let croppedDimensions = dimensions.settingOriginalSize(CGSize(width: 1200, height: 675))

		#expect(croppedDimensions.pixels == CGSize(width: 800, height: 450))
		#expect(croppedDimensions.originalSize == CGSize(width: 1200, height: 675))
	}

	@Test
	func settingOriginalSizeFitsOversizedPixels() {
		let dimensions = Dimensions.pixels(
			CGSize(width: 800, height: 450),
			originalSize: CGSize(width: 1920, height: 1080)
		)

		let croppedDimensions = dimensions.settingOriginalSize(CGSize(width: 400, height: 400))

		#expect(croppedDimensions.pixels == CGSize(width: 400, height: 400))
		#expect(croppedDimensions.originalSize == CGSize(width: 400, height: 400))
	}

	@Test
	func settingOriginalSizeRecomputesPixelAspectForNewOriginalSize() {
		let dimensions = Dimensions.pixels(
			CGSize(width: 800, height: 450),
			originalSize: CGSize(width: 1920, height: 1080)
		)

		let croppedDimensions = dimensions.settingOriginalSize(CGSize(width: 1200, height: 1200))

		#expect(croppedDimensions.pixels == CGSize(width: 800, height: 800))
		#expect(croppedDimensions.originalSize == CGSize(width: 1200, height: 1200))
	}

	@Test
	func settingOriginalSizePreservesPercentValue() {
		let dimensions = Dimensions.percent(
			0.5,
			originalSize: CGSize(width: 1920, height: 1080)
		)

		let croppedDimensions = dimensions.settingOriginalSize(CGSize(width: 800, height: 600))

		#expect(croppedDimensions.pixels == CGSize(width: 400, height: 300))
		#expect(croppedDimensions.percent == 0.5)
	}

	@Test
	func uncroppedRenderSizeScalesUpByInverseOfCropFraction() {
		let conversion = conversion(
			dimensions: (width: 400, height: 300),
			crop: .init(x: 0.25, y: 0.25, width: 0.5, height: 0.75)
		)

		#expect(conversion.uncroppedRenderSize(forOutputSize: CGSize(width: 400, height: 300)) == CGSize(width: 800, height: 400))
	}

	@Test
	func uncroppedRenderSizeWithNoCropReturnsOutputSize() {
		let conversion = conversion(dimensions: (width: 400, height: 300))

		#expect(conversion.uncroppedRenderSize(forOutputSize: CGSize(width: 400, height: 300)) == CGSize(width: 400, height: 300))
	}

	@Test
	func appIntentOutputSettingsUseCropSizeForPercentDimensions() throws {
		var crop = Crop_AppEntity()
		crop.mode = .exact
		crop.x = 20
		crop.bottomLeftY = 30
		crop.width = 400
		crop.height = 300

		let intent = ConvertIntent()
		intent.dimensionsType = .percent
		intent.dimensionsPercent = 50
		intent.crop = crop

		let settings = try intent.outputSettings(metadataDimensions: .init(width: 1920, height: 1080))

		#expect(settings.dimensions?.width == 200)
		#expect(settings.dimensions?.height == 150)
	}

	@Test
	func appIntentOutputSettingsWithNoCropUsesFullDimensions() throws {
		let intent = ConvertIntent()
		intent.dimensionsType = .percent
		intent.dimensionsPercent = 50
		intent.crop = nil

		let settings = try intent.outputSettings(metadataDimensions: .init(width: 1920, height: 1080))

		#expect(settings.cropRect == nil)
		#expect(settings.dimensions?.width == 960)
		#expect(settings.dimensions?.height == 540)
	}

	@Test
	func appIntentOutputSettingsUseCropSizeForPixelDimensions() throws {
		var crop = Crop_AppEntity()
		crop.mode = .exact
		crop.x = 0
		crop.bottomLeftY = 0
		crop.width = 400
		crop.height = 200

		let intent = ConvertIntent()
		intent.dimensionsType = .pixels
		intent.dimensionsWidth = 200
		intent.crop = crop

		let settings = try intent.outputSettings(metadataDimensions: .init(width: 1920, height: 1080))

		#expect(settings.dimensions?.width == 200)
		#expect(settings.dimensions?.height == 100)
	}

	@Test
	func croppedSizeWithInitialCropReturnsOriginalDimensions() {
		let size = CropRect.initial.croppedSize(forDimensions: .init(width: 1920, height: 1080))

		#expect(size.width == 1920)
		#expect(size.height == 1080)
	}

	@Test
	func croppedSizeReturnsCropAreaInPixels() {
		let crop = CropRect(x: 0.25, y: 0.25, width: 0.5, height: 0.25)

		#expect(crop.croppedSize(forDimensions: .init(width: 1920, height: 1080)) == .init(width: 960, height: 270))
	}

	@Test
	func croppedSizeTruncatesFractionalPixels() {
		let crop = CropRect(x: 1.0 / 3.0, y: 1.0 / 3.0, width: 1.0 / 3.0, height: 1.0 / 3.0)
		let size = crop.croppedSize(forDimensions: .init(width: 100, height: 100))

		#expect(size.width == 33)
		#expect(size.height == 33)
	}

	@Test
	func cropMinimumSizeUsesOneHundredPixels() {
		let minSize = CropRect.minSize(videoSize: .init(width: 1920, height: 1080))

		#expect(minSize.width == 100.0 / 1920.0)
		#expect(minSize.height == 100.0 / 1080.0)
	}

	@Test
	func cropMinimumSizeIsCappedToSourceDimensions() {
		let minSize = CropRect.minSize(videoSize: .init(width: 50, height: 30))

		#expect(minSize.width == 1.0)
		#expect(minSize.height == 1.0)
	}

	@Test
	func symmetricCropDragOnTinySourceDoesNotTrap() {
		let crop = CropRect.initial
		let minSize = CropRect.minSize(videoSize: .init(width: 50, height: 50))
		let result = crop.applySymmetric(
			position: .topLeft,
			minSize: minSize,
			delta: .init(x: 0.1, y: 0.1)
		)

		#expect(result == crop)
	}

	@Test
	func symmetricCropDragWithAlreadyTooSmallCropDoesNotShrinkFurther() {
		let crop = CropRect(x: 0.4, y: 0.4, width: 0.02, height: 0.02)
		let minSize = crop.effectiveMinSizeForDrag(videoSize: .init(width: 1920, height: 1080))
		let result = crop.applySymmetric(
			position: .topLeft,
			minSize: minSize,
			delta: .init(x: 0.01, y: 0.01)
		)

		#expect(result == crop)
	}

	@Test
	func centeredAspectRatioCropOnTinySourceStaysInBounds() {
		let crop = CropRect.centeredFrom(
			aspectWidth: 16,
			aspectHeight: 9,
			forDimensions: .init(width: 50, height: 30)
		)

		#expect(crop == .initial)
	}

	@Test
	func aspectRatioCropInsideCurrentRectKeepsLongestSideWhenPossible() {
		let crop = CropRect(x: 0.3, y: 0.3, width: 0.4, height: 0.3)
		let result = crop.withAspectRatio(
			aspectWidth: 9,
			aspectHeight: 16,
			forDimensions: .init(width: 1000, height: 1000)
		)

		#expect(result == CropRect(x: 0.3875, y: 0.25, width: 0.225, height: 0.4))
	}

	@Test
	func uncroppedRenderSizeWithInitialCropReturnsOutputSize() {
		let conversion = conversion(
			dimensions: (width: 400, height: 300),
			crop: .initial
		)

		#expect(conversion.uncroppedRenderSize(forOutputSize: CGSize(width: 400, height: 300)) == CGSize(width: 400, height: 300))
	}

	@Test
	func uncroppedRenderSizeWithZeroWidthCropReturnsOutputSize() {
		let conversion = conversion(
			dimensions: (width: 400, height: 300),
			crop: .init(x: 0, y: 0, width: 0, height: 1)
		)

		#expect(conversion.uncroppedRenderSize(forOutputSize: CGSize(width: 400, height: 300)) == CGSize(width: 400, height: 300))
	}

	@Test
	func croppingImageThrowsForOutOfBoundsCrop() throws {
		let frame = try makeHorizontalSplitCGImage()
		let cropRect = CropRect(x: 1, y: 1, width: 0.5, height: 0.5)

		#expect(throws: CropRect.CropError.cropNotInBounds) {
			try cropRect.croppingImage(frame)
		}
	}

	@Test
	func croppingImageCropsToSelectedRegion() async throws {
		let frame = try makeHorizontalSplitCGImage()
		let cropRect = CropRect(x: 0.5, y: 0, width: 0.5, height: 1)
		let croppedFrame = try cropRect.croppingImage(frame)
		let data = try await GIFGenerator.convertOneFrame(
			frame: croppedFrame,
			dimensions: (width: 8, height: 16),
			quality: 0.8
		)

		#expect(croppedFrame.width == 8)
		#expect(croppedFrame.height == 16)
		#expect(try averageRedValue(gifData: data, frameIndex: 0) < 50)
	}

	@Test
	func writeToUniqueFileAddsIncrementingSuffixes() async throws {
		let directory = try URL.uniqueTemporaryDirectory()
		defer {
			try? directory.delete()
		}

		let data = Data("Test".utf8)
		let firstUrl = try data.writeToUniqueFile(in: directory, filename: "Sample", contentType: .webP)
		let secondUrl = try data.writeToUniqueFile(in: directory, filename: "Sample", contentType: .webP)

		#expect(firstUrl.lastPathComponent == "Sample.webp")
		#expect(secondUrl.lastPathComponent == "Sample 2.webp")
		#expect(firstUrl.exists)
		#expect(secondUrl.exists)
	}

	@Test
	func fileSizeEstimateCalibrationUsesLatestRatio() {
		var calibration = FileSizeEstimateCalibration()

		#expect(calibration.calibratedBytes(fromNaiveBytes: 120) == 120)

		calibration.update(naiveBytes: 100, betterBytes: 200)
		#expect(calibration.calibratedBytes(fromNaiveBytes: 150) == 300)

		calibration.update(naiveBytes: 200, betterBytes: 100)
		#expect(calibration.calibratedBytes(fromNaiveBytes: 50) == 25)
	}

	@Test
	func fileSizeEstimateCalibrationIgnoresNonPositiveValues() {
		var calibration = FileSizeEstimateCalibration()

		calibration.update(naiveBytes: 0, betterBytes: 100)
		#expect(calibration.calibratedBytes(fromNaiveBytes: 100) == 100)

		calibration.update(naiveBytes: 100, betterBytes: 0)
		#expect(calibration.calibratedBytes(fromNaiveBytes: 100) == 100)
	}

	@Test
	func fileSizeEstimateCalibrationIgnoresNonFiniteValues() {
		var calibration = FileSizeEstimateCalibration()

		calibration.update(naiveBytes: .infinity, betterBytes: 100)
		#expect(calibration.calibratedBytes(fromNaiveBytes: 100) == 100)

		calibration.update(naiveBytes: 100, betterBytes: .infinity)
		#expect(calibration.calibratedBytes(fromNaiveBytes: 100) == 100)
	}

	@Test
	func loopDelayOffsetOnlyAppliesWhenLooping() {
		let neverOffset: Double = WebPEncoder.Loop.never.isLooping ? 0.4 : 0
		let foreverOffset: Double = WebPEncoder.Loop.forever.isLooping ? 0.4 : 0
		let countOffset: Double = WebPEncoder.Loop.count(3).isLooping ? 0.4 : 0

		#expect(neverOffset == 0)
		#expect(foreverOffset == 0.4)
		#expect(countOffset == 0.4)
	}

	@Test
	func gifDurationUsesTimeRangeAndBounceSetting() {
		// WebP conversion uses bounced duration, while MP4 export asks for the source direction only.
		let bouncing = conversion(timeRange: 1...3, bounce: true)

		#expect(bouncing.gifDuration(assetTimeRange: nil) == .seconds(4))
		#expect(bouncing.gifDuration(assetTimeRange: nil, withBounce: false) == .seconds(2))

		let nonBouncing = conversion(timeRange: 1...3, bounce: false)

		#expect(nonBouncing.gifDuration(assetTimeRange: nil) == .seconds(2))
	}

	@Test
	func gifDurationFallsBackToAssetTimeRange() {
		// Immediate convert/export can rely on the player-reported asset range before the user has trimmed.
		let conversion = conversion()
		let assetTimeRange = CMTimeRange(
			start: .init(seconds: 2, preferredTimescale: .video),
			end: .init(seconds: 7, preferredTimescale: .video)
		)

		#expect(conversion.gifDuration(assetTimeRange: assetTimeRange) == .seconds(5))
	}

	@Test
	func closedRangeTranslationScalesBetweenTimelines() {
		#expect((2.0...4.0).translated(from: 0...10, to: 0...5) == 1...2)
		#expect((0.0...5.0).translated(from: 0...7.5, to: 10...25) == 10...20)
		#expect((12.0...16.0).translated(from: 10...20, to: 100...200) == 120...160)
	}

	@Test
	func closedRangeTranslationClampsToTargetTimeline() {
		#expect((-1.0...12.0).translated(from: 0...10, to: 100...110) == 100...110)
		#expect((3.0...4.0).translated(from: 2...2, to: 10...20) == 10...10)
		// Partial upper-bound overflow: only the upper bound clips.
		#expect((2.0...8.0).translated(from: 0...6, to: 0...10) == (10.0 / 3)...10)
	}

	@Test
	func closedRangeTranslationPreservesIdentity() {
		#expect((2.0...8.0).translated(from: 0...10, to: 0...10) == 2...8)
	}

	@Test
	func closedRangeClampingBoundsClampsToRange() {
		#expect((-1.0...12.0).clampingBounds(to: 0...10) == 0...10)
		#expect((3.0...7.0).clampingBounds(to: 0...10) == 3...7)
		#expect((5.0...15.0).clampingBounds(to: 0...10) == 5...10)
	}

	@Test
	func cropRectConvertsFromRotatedSpaceToNaturalVideoSpace() {
		let conversion = conversion(
			crop: .init(
				x: 0.25,
				y: 0.125,
				width: 0.5,
				height: 0.75
			)
		)
		let cropRect = conversion.cropRectInNaturalSpace(
			naturalSize: .init(
				width: 1920,
				height: 1080
			),
			preferredTransform: .init(
				a: 0,
				b: 1,
				c: -1,
				d: 0,
				tx: 1080,
				ty: 0
			)
		)

		#expect(cropRect == .init(
			x: 240,
			y: 270,
			width: 1440,
			height: 540
		))
	}

	@Test
	func cropRectInNaturalSpaceKeepsIdentityTransformCoordinates() {
		let conversion = conversion(
			crop: .init(
				x: 0.1,
				y: 0.2,
				width: 0.3,
				height: 0.4
			)
		)
		let cropRect = conversion.cropRectInNaturalSpace(
			naturalSize: .init(
				width: 1000,
				height: 500
			),
			preferredTransform: .identity
		)

		#expect(cropRect == .init(
			x: 100,
			y: 100,
			width: 300,
			height: 200
		))
	}

	@Test
	func cropRectInNaturalSpaceUsesFullFrameWhenCropIsNil() {
		// Nil crop is the fast no-crop path, but geometry queries should still resolve it as the full frame.
		let conversion = conversion()
		let cropRect = conversion.cropRectInNaturalSpace(
			naturalSize: .init(
				width: 1920,
				height: 1080
			),
			preferredTransform: .identity
		)

		#expect(cropRect == .init(
			x: 0,
			y: 0,
			width: 1920,
			height: 1080
		))
	}
}

struct LoopingPlayerTests {
	private func makeItem() -> AVPlayerItem {
		AVPlayerItem(url: URL(filePath: "/nonexistent-\(UUID().uuidString).mp4"))
	}

	private func seekToOneSecond(_ player: AVPlayer) {
		player.seek(to: CMTime(seconds: 1, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero)
	}

	private func finish(_ item: AVPlayerItem) {
		NotificationCenter.default.post(name: .AVPlayerItemDidPlayToEndTime, object: item)
	}

	@Test
	func `an unrelated item finishing before an item is set does not start playback`() {
		let player = LoopingPlayer()
		player.loopPlayback = true
		finish(makeItem())
		#expect(player.rate == 0)
	}

	@Test
	func `an item set after an unrelated item finished does not play by itself`() {
		let player = LoopingPlayer()
		player.loopPlayback = true
		finish(makeItem())
		player.replaceCurrentItem(with: makeItem())
		#expect(player.rate == 0)
	}

	@Test
	func `looping before an item is set loops the item set later`() {
		let player = LoopingPlayer()
		player.loopPlayback = true
		let item = makeItem()
		player.replaceCurrentItem(with: item)
		seekToOneSecond(player)
		finish(item)
		#expect(player.currentTime().seconds == 0)
	}

	@Test
	func `the current item finishing seeks back to the start`() {
		let item = makeItem()
		let player = LoopingPlayer(playerItem: item)
		player.loopPlayback = true
		seekToOneSecond(player)
		finish(item)
		#expect(player.currentTime().seconds == 0)
	}

	@Test
	func `an unrelated item finishing does not seek`() {
		let player = LoopingPlayer(playerItem: makeItem())
		player.loopPlayback = true
		seekToOneSecond(player)
		finish(makeItem())
		#expect(player.currentTime().seconds == 1)
	}

	@Test
	func `a replaced item loops`() {
		let player = LoopingPlayer(playerItem: makeItem())
		player.loopPlayback = true
		let replacement = makeItem()
		player.replaceCurrentItem(with: replacement)
		seekToOneSecond(player)
		finish(replacement)
		#expect(player.currentTime().seconds == 0)
	}

	@Test
	func `the old item finishing after a replacement does not seek`() {
		let original = makeItem()
		let player = LoopingPlayer(playerItem: original)
		player.loopPlayback = true
		player.replaceCurrentItem(with: makeItem())
		seekToOneSecond(player)
		finish(original)
		#expect(player.currentTime().seconds == 1)
	}

	@Test
	func `looping seeks to the start of the playback range`() {
		let item = makeItem()
		let player = LoopingPlayer(playerItem: item)
		item.playbackRange = 0.5...2
		player.loopPlayback = true
		seekToOneSecond(player)
		finish(item)
		#expect(player.currentTime().seconds == 0.5)
	}

	@Test
	func `disabling looping stops seeking`() {
		let item = makeItem()
		let player = LoopingPlayer(playerItem: item)
		player.loopPlayback = true
		player.loopPlayback = false
		seekToOneSecond(player)
		finish(item)
		#expect(player.currentTime().seconds == 1)
	}

	@Test
	func `looping sets the action at item end`() {
		let player = LoopingPlayer(playerItem: makeItem())
		player.loopPlayback = true
		#expect(player.actionAtItemEnd == .none)
		player.loopPlayback = false
		#expect(player.actionAtItemEnd == .pause)
	}

	@Test
	func `enabling looping twice still loops`() {
		let item = makeItem()
		let player = LoopingPlayer(playerItem: item)
		player.loopPlayback = true
		player.loopPlayback = true
		seekToOneSecond(player)
		finish(item)
		#expect(player.currentTime().seconds == 0)
	}

	@Test
	func `another looping player does not seek this player`() {
		let item = makeItem()
		let player = LoopingPlayer(playerItem: item)
		let otherItem = makeItem()
		let otherPlayer = LoopingPlayer(playerItem: otherItem)
		player.loopPlayback = true
		otherPlayer.loopPlayback = true
		seekToOneSecond(player)
		seekToOneSecond(otherPlayer)
		finish(otherItem)
		#expect(player.currentTime().seconds == 1)
		#expect(otherPlayer.currentTime().seconds == 0)
	}
}

/**
These block a thread of the Swift concurrency thread pool while reading video frames. They run one at a time, as running all of them in parallel with the other video tests occupies the whole pool, which deadlocks `PreviewVideoCompositor`.
*/
@Suite(.serialized)
struct AnimatedWebPTests {
	private let helpers = Tests()

	private func webPData(
		from videoURL: URL,
		timeRange: ClosedRange<Double>? = nil,
		dimensions: (width: Int, height: Int) = (16, 16),
		frameRate: Int = 2,
		loop: WebPEncoder.Loop = .never,
		bounce: Bool = false,
		loopDelay: Double = 0,
		crop: CropRect? = nil
	) async throws -> Data {
		try await GIFGenerator.run(
			.init(
				asset: AVURLAsset(url: videoURL),
				sourceURL: videoURL,
				timeRange: timeRange,
				quality: 0.8,
				dimensions: dimensions,
				frameRate: frameRate,
				loop: loop,
				bounce: bounce,
				loopDelay: loopDelay,
				crop: crop
			)
		) { _ in }
	}

	private func webPFrameDurations(_ data: Data) throws -> [Double] {
		let imageSource = try #require(CGImageSourceCreateWithData(data as CFData, nil))
		return (0..<CGImageSourceGetCount(imageSource)).map { imageSource.webPFrameDuration(atIndex: $0) }
	}

	private func webPLoopCount(_ data: Data) throws -> Int {
		let imageSource = try #require(CGImageSourceCreateWithData(data as CFData, nil))
		let properties = try #require(CGImageSourceCopyProperties(imageSource, nil) as? [String: Any])
		let webPProperties = try #require(properties[kCGImagePropertyWebPDictionary as String] as? [String: Any])
		return try #require(webPProperties[kCGImagePropertyWebPLoopCount as String] as? Int)
	}

	private func isWebP(_ data: Data) -> Bool {
		data.starts(with: Data("RIFF".utf8)) && data.dropFirst(8).starts(with: Data("WEBP".utf8))
	}

	@Test
	func `animated WebP generation reads frames from video asset`() async throws {
		let videoURL = try await helpers.makeTestVideo()
		defer {
			try? videoURL.deletingLastPathComponent().delete()
		}

		let data = try await webPData(from: videoURL, timeRange: 0...1.5, dimensions: (8, 8))

		#expect(isWebP(data))
		#expect(try helpers.imageDimensions(gifData: data) == .init(width: 8, height: 8))
		#expect(try webPFrameDurations(data) == [0.5, 0.5, 0.5, 0.5])

		let redValues = try (0..<4).map { try helpers.averageRedValue(gifData: data, frameIndex: $0) }
		#expect(zip(redValues, redValues.dropFirst()).allSatisfy { $1 > $0 + 20 })
	}

	struct VideoTiming {
		static let ntsc60 = 60_000.0 / 1001

		let frameRate: Double
		let timescale: CMTimeScale
		var speed = 1.0
		var start = 0.0

		static let all: [Self] = [
			// 600 is the timescale of most Apple devices.
			.init(frameRate: 60, timescale: 600),
			.init(frameRate: 60, timescale: 600, start: 0.5037),
			.init(frameRate: 30, timescale: 600),
			.init(frameRate: 24, timescale: 600),
			.init(frameRate: ntsc60, timescale: 60_000),
			.init(frameRate: ntsc60, timescale: 60_000, start: 0.5037),
			// A frame is not a whole number in these timescales.
			.init(frameRate: ntsc60, timescale: 90_000),
			.init(frameRate: ntsc60, timescale: 600),
			.init(frameRate: 60, timescale: 1000, start: 0.5037),
			// 60 FPS cannot be represented in this timescale.
			.init(frameRate: 30, timescale: 30, speed: 2)
		]

		func presentationTime(forFrame frameNumber: Int) -> CMTime {
			let value = Double(frameNumber) * Double(timescale) / frameRate
			return .init(value: CMTimeValue(value.rounded()), timescale: timescale)
		}
	}

	/**
	Every video frame differs from the previous one, so a repeated or skipped frame shows up as a stored frame that is longer than the others or as a missing one.
	*/
	@Test(arguments: VideoTiming.all)
	func `animated WebP at the frame rate of the video keeps every frame`(timing: VideoTiming) async throws {
		let videoURL = try await helpers.makeTestVideo(
			frameCount: 300,
			// H.264 may repeat a frame to save space.
			codec: .proRes4444,
			mediaTimeScale: timing.timescale,
			presentationTimeForFrame: timing.presentationTime
		) { frameNumber in
			let color: UInt8 = frameNumber.isMultiple(of: 2) ? 40 : 200
			return try helpers.makePixelBuffer(red: color, green: color, blue: color)
		}
		defer {
			try? videoURL.deletingLastPathComponent().delete()
		}

		let videoAsset = AVURLAsset(url: videoURL)
		let videoTrack = try #require(try await videoAsset.firstVideoTrack)
		let asset = try #require(try await videoTrack.extractToNewAssetAndChangeSpeed(to: timing.speed))
		let duration = try await asset.load(.duration).seconds
		let frameRate = timing.frameRate * timing.speed

		let data = try await GIFGenerator.run(
			.init(
				asset: asset,
				sourceURL: videoURL,
				timeRange: timing.start...duration,
				quality: 0.8,
				dimensions: (width: 16, height: 16),
				frameRate: Int(frameRate.rounded()),
				loop: .never,
				bounce: false
			)
		) { _ in }

		// The last frame is shown at the exact end of the video, so the one before it can be longer.
		let durations = try webPFrameDurations(data).dropLast(2)
		let expectedFrameCount = (duration - timing.start) * frameRate
		let wrongDurations = durations.enumerated().filter { abs($0.element - 1 / frameRate) >= 0.0011 }
		#expect(abs(Double(durations.count + 2) - expectedFrameCount) <= 1)
		#expect(wrongDurations.isEmpty)
	}

	/**
	Screen recordings only contain a frame when something on the screen changes.
	*/
	private func makeTestVideoWithPause() async throws -> URL {
		try await helpers.makeTestVideo(
			frameCount: 60,
			codec: .proRes4444,
			mediaTimeScale: 600,
			// 60 FPS with a pause of one second in the middle, so the average is 30 FPS.
			presentationTimeForFrame: { .init(value: CMTimeValue($0 * 10 + ($0 < 30 ? 0 : 600)), timescale: 600) }
		) { frameNumber in
			let color: UInt8 = frameNumber.isMultiple(of: 2) ? 40 : 200
			return try helpers.makePixelBuffer(red: color, green: color, blue: color)
		}
	}

	@Test
	func `frame rate of video with a pause is the one while it moves`() async throws {
		let videoURL = try await makeTestVideoWithPause()
		defer {
			try? videoURL.deletingLastPathComponent().delete()
		}

		let (_, metadata) = try await VideoValidator.validate(videoURL)
		#expect(metadata.frameRate == 60)
	}

	@Test
	func `frame rate ignores timestamps that are rounded to milliseconds`() async throws {
		let videoURL = try await helpers.makeTestVideo(
			frameCount: 96,
			mediaTimeScale: 1000,
			presentationTimeForFrame: VideoTiming(frameRate: 48, timescale: 1000).presentationTime
		) { _ in
			try helpers.makePixelBuffer(red: 0, green: 0, blue: 0)
		}
		defer {
			try? videoURL.deletingLastPathComponent().delete()
		}

		let (_, metadata) = try await VideoValidator.validate(videoURL)
		#expect(metadata.frameRate.rounded() == 48)
	}

	@Test(arguments: [nil, 60])
	func `animated WebP of video with a pause keeps every frame`(frameRate: Int?) async throws {
		let videoURL = try await makeTestVideoWithPause()
		defer {
			try? videoURL.deletingLastPathComponent().delete()
		}

		let data = try await GIFGenerator.run(
			.init(
				asset: AVURLAsset(url: videoURL),
				sourceURL: videoURL,
				quality: 0.8,
				dimensions: (width: 16, height: 16),
				frameRate: frameRate,
				loop: .never,
				bounce: false
			)
		) { _ in }

		let durations = try webPFrameDurations(data)
		#expect(durations.count == 60)
		#expect(durations.filter { $0 > 1 }.count == 1)
	}

	@Test
	func `animated WebP bounce plays the frames forward and then backward`() async throws {
		let videoURL = try await helpers.makeTestVideo()
		defer {
			try? videoURL.deletingLastPathComponent().delete()
		}

		let data = try await webPData(from: videoURL, timeRange: 0...1.5, bounce: true)

		#expect(try webPFrameDurations(data) == [0.5, 0.5, 0.5, 0.5, 0.5])

		let redValues = try (0..<5).map { try helpers.averageRedValue(gifData: data, frameIndex: $0) }
		#expect(redValues[1] > redValues[0] + 20)
		#expect(redValues[2] > redValues[1] + 20)
		#expect(abs(redValues[3] - redValues[1]) < 10)
		#expect(abs(redValues[4] - redValues[0]) < 10)
	}

	@Test(arguments: [
		(WebPEncoder.Loop.forever, 0),
		(.never, 1),
		(.count(3), 4)
	])
	func `animated WebP loop count is the number of times to play`(loop: WebPEncoder.Loop, expectedLoopCount: Int) async throws {
		let videoURL = try await helpers.makeTestVideo()
		defer {
			try? videoURL.deletingLastPathComponent().delete()
		}

		let data = try await webPData(from: videoURL, loop: loop)
		#expect(try webPLoopCount(data) == expectedLoopCount)
	}

	@Test
	func `animated WebP loop delay extends the last frame`() async throws {
		let videoURL = try await helpers.makeTestVideo()
		defer {
			try? videoURL.deletingLastPathComponent().delete()
		}

		let data = try await webPData(from: videoURL, timeRange: 0...1.5, loop: .forever, loopDelay: 2)
		#expect(try webPFrameDurations(data) == [0.5, 0.5, 0.5, 2])
	}

	@Test
	func `animated WebP generation preserves alpha`() async throws {
		let videoURL = try await helpers.makeTestVideo(frameCount: 3, codec: .proRes4444) { _ in
			try helpers.makeTransparentPixelBuffer()
		}
		defer {
			try? videoURL.deletingLastPathComponent().delete()
		}

		let data = try await webPData(from: videoURL, timeRange: 0...1)
		let transparentCount = try helpers.transparentPixelCount(gifData: data, frameIndex: 0)
		#expect(transparentCount > 96)
		#expect(transparentCount < 160)
	}

	@Test
	func `animated WebP generation uses the selected crop region`() async throws {
		let videoURL = try await helpers.makeHorizontalSplitTestVideo()
		defer {
			try? videoURL.deletingLastPathComponent().delete()
		}

		let leftCropData = try await webPData(
			from: videoURL,
			timeRange: 0...1,
			dimensions: (8, 16),
			crop: .init(x: 0, y: 0, width: 0.5, height: 1)
		)

		let rightCropData = try await webPData(
			from: videoURL,
			timeRange: 0...1,
			dimensions: (8, 16),
			crop: .init(x: 0.5, y: 0, width: 0.5, height: 1)
		)

		#expect(try helpers.imageDimensions(gifData: leftCropData) == .init(width: 8, height: 16))
		#expect(try helpers.imageDimensions(gifData: rightCropData) == .init(width: 8, height: 16))
		#expect(try helpers.averageRedValue(gifData: leftCropData, frameIndex: 0) > 200)
		#expect(try helpers.averageRedValue(gifData: rightCropData, frameIndex: 0) < 50)
	}

	@Test
	func `single WebP frame is resized to the requested dimensions`() async throws {
		let data = try await GIFGenerator.convertOneFrame(
			frame: try helpers.makeHorizontalSplitCGImage(),
			dimensions: (width: 8, height: 4),
			quality: 0.8,
			fast: true
		)

		#expect(isWebP(data))
		#expect(try helpers.imageDimensions(gifData: data) == .init(width: 8, height: 4))

		// The live preview loads a single frame like this.
		_ = try await data.convertToTexture()
	}

	@Test
	func `animated WebP preview keeps one texture per output frame when identical frames are merged`() async throws {
		let videoURL = try await helpers.makeTestVideo(frameCount: 6) { frameNumber in
			let color: UInt8 = frameNumber < 4 ? 0 : 200
			return try helpers.makePixelBuffer(red: color, green: 0, blue: 0)
		}
		defer {
			try? videoURL.deletingLastPathComponent().delete()
		}

		let data = try await webPData(from: videoURL, timeRange: 0...2.5)
		let durations = try webPFrameDurations(data)
		#expect(durations.count < 6)
		#expect(abs(durations.reduce(0, +) - 3) < 0.001)

		let textures = try await PreviewRenderer.shared.convertAnimatedWebPToTextures(webPData: data, frameRate: 2).value
		#expect(textures.count == 6)
	}

	@Test
	func `animated WebP does not leave old colors behind when colors change slowly`() throws {
		let frameCount = 60
		let frameRate = 20.0
		let size = 64
		let encoder = try WebPEncoder(quality: 0.8, loop: .never)

		func red(_ frameNumber: Int) -> Int {
			60 + frameNumber * 2
		}

		for frameNumber in 0..<frameCount {
			let context = try #require(makeContext(size: size))
			context.setFillColor(red: Double(red(frameNumber)) / 255, green: 80.0 / 255, blue: 120.0 / 255, alpha: 1)
			context.fill(CGRect(x: 0, y: 0, width: size, height: size))

			// Without other movement, `libwebp` drops similar frames entirely and the error does not build up.
			context.setFillColor(red: 1, green: 1, blue: 1, alpha: 1)
			context.fill(CGRect(x: frameNumber % 16, y: 0, width: 8, height: 8))

			try encoder.addFrame(
				try #require(context.makeImage()),
				frameNumber: frameNumber,
				presentationTimestamp: Double(frameNumber) / frameRate
			)
		}

		let data = try encoder.finish()
		let imageSource = try #require(CGImageSourceCreateWithData(data as CFData, nil))

		// Similar frames can be merged, so this maps each input frame to the output frame shown at that time.
		var visibleFrameIndices = [Int]()
		for (index, duration) in try webPFrameDurations(data).enumerated() {
			visibleFrameIndices += Array(repeating: index, count: Int((duration * frameRate).rounded()))
		}
		try #require(visibleFrameIndices.count == frameCount)

		var largestDifference = 0
		for (frameNumber, index) in visibleFrameIndices.enumerated() {
			let image = try #require(CGImageSourceCreateImageAtIndex(imageSource, index, nil))
			let context = try #require(makeContext(size: size))
			context.draw(image, in: CGRect(x: 0, y: 0, width: size, height: size))
			let pixels = UnsafeRawBufferPointer(start: try #require(context.data), count: context.bytesPerRow * size)

			// Only the right half, as the square moves in the left half.
			for y in 0..<size {
				for x in (size / 2)..<size {
					let difference = abs(Int(pixels[(y * context.bytesPerRow) + (x * 4)]) - red(frameNumber))
					largestDifference = max(largestDifference, difference)
				}
			}
		}

		// The color changes by 118 in total. Each frame may only be off by the tolerance at this quality (6) and the compression itself, no matter how many frames came before it.
		#expect(largestDifference <= 10)
	}

	private func webPData(frameCount: Int, size: Int, draw: (_ context: CGContext, _ frameNumber: Int) -> Void) throws -> Data {
		let encoder = try WebPEncoder(quality: 0.8, loop: .never)

		for frameNumber in 0..<frameCount {
			let context = try #require(makeContext(size: size))
			draw(context, frameNumber)

			try encoder.addFrame(
				try #require(context.makeImage()),
				frameNumber: frameNumber,
				presentationTimestamp: Double(frameNumber) / 20
			)
		}

		return try encoder.finish()
	}

	@Test
	func `animated WebP does not make translucent areas more opaque over time`() throws {
		let size = 64
		let data = try webPData(frameCount: 8, size: size) { context, frameNumber in
			context.setFillColor(red: 1, green: 0, blue: 0, alpha: 0.5)
			context.fill(CGRect(x: 0, y: 0, width: size, height: size))

			// Two opaque corners change, so the unchanged translucent area is in the middle of the changed area.
			context.setFillColor(gray: frameNumber.isMultiple(of: 2) ? 0 : 1, alpha: 1)
			context.fill(CGRect(x: 0, y: 0, width: 8, height: 8))
			context.fill(CGRect(x: size - 8, y: size - 8, width: 8, height: 8))
		}

		let imageSource = try #require(CGImageSourceCreateWithData(data as CFData, nil))
		#expect(CGImageSourceGetCount(imageSource) == 8)

		let lastFrame = try #require(CGImageSourceCreateImageAtIndex(imageSource, 7, nil))
		let context = try #require(makeContext(size: size))
		context.draw(lastFrame, in: CGRect(x: 0, y: 0, width: size, height: size))
		let pixels = UnsafeRawBufferPointer(start: try #require(context.data), count: context.bytesPerRow * size)
		let alpha = Int(pixels[(size / 2 * context.bytesPerRow) + (size / 2 * 4) + 3])
		#expect(abs(alpha - 128) <= 2)
	}

	@Test
	func `animated WebP does not store unchanged areas again`() throws {
		let size = 512
		let backgroundContext = try #require(makeContext(size: size))

		for y in stride(from: 0, to: size, by: 4) {
			for x in stride(from: 0, to: size, by: 4) {
				backgroundContext.setFillColor(gray: Double(((x * x * 31) + (y * y * 17) + (x * y * 7)) % 251) / 251, alpha: 1)
				backgroundContext.fill(CGRect(x: x, y: y, width: 4, height: 4))
			}
		}

		let background = try #require(backgroundContext.makeImage())

		func draw(_ context: CGContext, frameNumber: Int) {
			context.draw(background, in: CGRect(x: 0, y: 0, width: size, height: size))
			context.setFillColor(gray: 1, alpha: 1)
			context.fill(CGRect(x: frameNumber % 16, y: 0, width: 8, height: 8))
		}

		let short = try webPData(frameCount: 2, size: size, draw: draw)
		let long = try webPData(frameCount: 60, size: size, draw: draw)
		#expect(long.count < short.count * 2)
	}

	@Test
	func `animated WebP keeps the colors of thin lines`() throws {
		let size = 64
		let data = try webPData(frameCount: 1, size: size) { context, _ in
			context.setFillColor(gray: 0.1, alpha: 1)
			context.fill(CGRect(x: 0, y: 0, width: size, height: size))
			context.setFillColor(red: 1, green: 0.3, blue: 0.3, alpha: 1)

			for x in stride(from: 1, to: size, by: 5) {
				context.fill(CGRect(x: x, y: 0, width: 1, height: size))
			}
		}

		let imageSource = try #require(CGImageSourceCreateWithData(data as CFData, nil))
		let image = try #require(CGImageSourceCreateImageAtIndex(imageSource, 0, nil))
		let context = try #require(makeContext(size: size))
		context.draw(image, in: CGRect(x: 0, y: 0, width: size, height: size))
		let pixels = UnsafeRawBufferPointer(start: try #require(context.data), count: context.bytesPerRow * size)

		var saturations = [Int]()
		for y in 0..<size {
			for x in stride(from: 1, to: size, by: 5) {
				let offset = (y * context.bytesPerRow) + (x * 4)
				saturations.append(Int(pixels[offset]) - Int(pixels[offset + 1]))
			}
		}

		// The difference between red and green is 178 in the source. The colors are stored at half the resolution, so it cannot be fully preserved.
		let averageSaturation = saturations.reduce(0, +) / saturations.count
		#expect(averageSaturation > 120, "\(averageSaturation)")
	}

	@Test
	func `scaling down keeps thin dark lines dark and the edges opaque`() async throws {
		let sourceSize = 320
		let size = 124
		let lineSpacing = 16

		let videoURL = try await helpers.makeTestVideo(frameCount: 3, size: sourceSize, codec: .proRes4444) { _ in
			try helpers.makePixelBuffer(size: sourceSize) { x, _ in
				x % lineSpacing < 2 ? (0, 0, 0) : (255, 255, 255)
			}
		}
		defer {
			try? videoURL.deletingLastPathComponent().delete()
		}

		let data = try await webPData(from: videoURL, timeRange: 0...1, dimensions: (size, size))
		let imageSource = try #require(CGImageSourceCreateWithData(data as CFData, nil))
		let image = try #require(CGImageSourceCreateImageAtIndex(imageSource, 0, nil))
		#expect(try helpers.transparentPixelCount(in: image) == 0)

		let context = try #require(makeContext(size: size))
		context.draw(image, in: CGRect(x: 0, y: 0, width: size, height: size))
		let pixels = UnsafeRawBufferPointer(start: try #require(context.data), count: context.bytesPerRow * size)

		func value(x: Int, y: Int) -> Int {
			Int(pixels[(y * context.bytesPerRow) + (x * 4)])
		}

		// The line at the left edge is skipped, as it has no pixels on one side.
		let darkestValues = (1..<(sourceSize / lineSpacing)).map { line in
			let center = Int((Double((line * lineSpacing) + 1) * Double(size) / Double(sourceSize)).rounded(.down))
			return ((center - 1)...(center + 1)).map { value(x: $0, y: size / 2) }.min() ?? 255
		}

		let averageDarkestValue = darkestValues.reduce(0, +) / darkestValues.count
		#expect(averageDarkestValue < 110, "\(averageDarkestValue)")
		#expect((0..<size).allSatisfy { value(x: size - 1, y: $0) > 245 })
	}

	@Test
	func `animated WebP cannot be empty`() throws {
		let encoder = try WebPEncoder(dimensions: (0, 0), quality: 0.8, loop: .never)
		let image = try #require(makeContext(size: 8)?.makeImage())

		#expect(throws: WebPEncoder.Error.self) {
			try encoder.addFrame(image, frameNumber: 0, presentationTimestamp: 0)
		}
	}

	@Test(arguments: [
		CropRect(x: 0.111, y: 0.133, width: 0.777, height: 0.733),
		// Less than a pixel at the right edge.
		CropRect(x: 127.7 / 128, y: 0, width: 0.3 / 128, height: 1)
	])
	func `scaling down a crop that starts between pixels keeps the edges opaque`(crop: CropRect) async throws {
		let videoURL = try await helpers.makeTestVideo(frameCount: 3, size: 128, codec: .proRes4444) { _ in
			try helpers.makePixelBuffer(size: 128) { _, _ in (255, 255, 255) }
		}
		defer {
			try? videoURL.deletingLastPathComponent().delete()
		}

		let data = try await webPData(
			from: videoURL,
			timeRange: 0...1,
			dimensions: (63, 61),
			crop: crop
		)

		let imageSource = try #require(CGImageSourceCreateWithData(data as CFData, nil))
		let image = try #require(CGImageSourceCreateImageAtIndex(imageSource, 0, nil))
		let pixels = try image.pixels(as: .rgba, premultiplyAlpha: false)
		let lowestAlpha = stride(from: 3, to: pixels.bytes.count, by: 4).map { pixels.bytes[$0] }.min()
		#expect(lowestAlpha == 255)
	}

	@Test(arguments: [
		// Nothing moves, so there is only one large frame.
		0..<0,
		// It pauses in the middle, which must not look like nothing ever moves.
		0..<35,
		0..<100
	])
	func `animated WebP size estimation is close to the actual size`(movingFrames: Range<Int>) async throws {
		let frameCount = 100
		// ProRes, as the noise of H.264 would make the still frames differ.
		let videoURL = try await helpers.makeTestVideo(frameCount: frameCount, size: 64, codec: .proRes4444) { frameNumber in
			// The first and last frames move.
			let isMoving = movingFrames.contains(min(frameNumber, frameCount - 1 - frameNumber)) || movingFrames.contains(frameNumber)
			let offset = isMoving ? frameNumber * 3 : 0

			return try helpers.makePixelBuffer(size: 64) { x, _ in
				let value = UInt8((((x + offset) / 4) * 73) % 251)
				return (value, 255 - value, 90)
			}
		}
		defer {
			try? videoURL.deletingLastPathComponent().delete()
		}

		let conversion = GIFGenerator.Conversion(
			asset: AVURLAsset(url: videoURL),
			sourceURL: videoURL,
			quality: 0.8,
			dimensions: (width: 64, height: 64),
			frameRate: 2,
			loop: .never,
			bounce: false
		)

		let size = Double(try await GIFGenerator.run(conversion) { _ in }.count)
		let estimatedSize = try await GIFGenerator().estimatedSize(of: conversion)
		#expect(estimatedSize > size * 0.6, "\(estimatedSize / size)")
		#expect(estimatedSize < size * 1.5, "\(estimatedSize / size)")
	}

	struct EstimationCase {
		let movingFrames: [Range<Int>]
		var bounce = false
	}

	@Test(arguments: [
		// Most of a screen recording stands still, so a few short bursts make up most of the size.
		EstimationCase(movingFrames: [130..<160, 320..<350]),
		EstimationCase(movingFrames: [116..<128, 294..<306]),
		EstimationCase(movingFrames: [40..<90, 400..<405, 590..<600]),
		EstimationCase(movingFrames: [0..<600], bounce: true),
		EstimationCase(movingFrames: [130..<160, 320..<350], bounce: true)
	])
	func `animated WebP size estimation does not depend on when it moves`(estimationCase: EstimationCase) async throws {
		let videoURL = try await helpers.makeTestVideo(
			frameCount: 600,
			size: 64,
			codec: .proRes4444,
			mediaTimeScale: 600,
			presentationTimeForFrame: VideoTiming(frameRate: 30, timescale: 600).presentationTime
		) { frameNumber in
			let offset = estimationCase.movingFrames.contains { $0.contains(frameNumber) } ? frameNumber * 3 : 0

			return try helpers.makePixelBuffer(size: 64) { x, _ in
				let value = UInt8((((x + offset) / 4) * 73) % 251)
				return (value, 255 - value, 90)
			}
		}
		defer {
			try? videoURL.deletingLastPathComponent().delete()
		}

		let conversion = GIFGenerator.Conversion(
			asset: AVURLAsset(url: videoURL),
			sourceURL: videoURL,
			quality: 0.8,
			dimensions: (width: 64, height: 64),
			frameRate: 30,
			loop: .never,
			bounce: estimationCase.bounce
		)

		let size = Double(try await GIFGenerator.run(conversion) { _ in }.count)
		let estimatedSize = try await GIFGenerator().estimatedSize(of: conversion)
		#expect(estimatedSize > size * 0.8, "\(estimatedSize / size)")
		#expect(estimatedSize < size * 1.2, "\(estimatedSize / size)")
	}

	@Test
	func `animated WebP size estimation succeeds with the full app pipeline`() async throws {
		let videoURL = try await helpers.makeTestVideo(frameCount: 60) { frameNumber in
			let color = UInt8(frameNumber % 256)
			return try helpers.makePixelBuffer(red: color, green: 255 - color, blue: color / 2)
		}
		defer {
			try? videoURL.deletingLastPathComponent().delete()
		}

		let (validatedAsset, metadata) = try await VideoValidator.validate(videoURL)
		let previewable = try await PreviewableComposition(asset: validatedAsset)

		let estimatedSize = try await GIFGenerator().estimatedSize(
			of: .init(
				asset: previewable,
				sourceURL: videoURL,
				quality: 0.5,
				dimensions: (width: 8, height: 8),
				frameRate: 2,
				loop: .never,
				bounce: false,
				trackPreferredTransform: metadata.trackPreferredTransform
			)
		)

		#expect(estimatedSize > 0)
	}

	@Test(arguments: [4, 10, 30, 50])
	func `animated WebP size estimation succeeds with a real video file`(fps: Int) async throws {
		let videoURL = URL(filePath: "/Users/sindresorhus/dev/project-extras/Gifski/Fixture/60fps - short.mp4")
		guard videoURL.exists else {
			return
		}

		let (validatedAsset, metadata) = try await VideoValidator.validate(videoURL)

		let estimatedSize = try await GIFGenerator().estimatedSize(
			of: .init(
				asset: validatedAsset,
				sourceURL: videoURL,
				quality: 0.5,
				dimensions: (width: 320, height: 180),
				frameRate: fps,
				loop: .never,
				bounce: false,
				trackPreferredTransform: metadata.trackPreferredTransform
			)
		)

		#expect(estimatedSize > 0)
	}

	private func makeContext(size: Int) -> CGContext? {
		CGContext(
			data: nil,
			width: size,
			height: size,
			bitsPerComponent: 8,
			bytesPerRow: size * 4,
			space: CGColorSpaceCreateDeviceRGB(),
			bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
		)
	}

	@Test
	func `animated WebP encoder fails when a frame is missing`() throws {
		let encoder = try WebPEncoder(quality: 1, loop: .never)
		let image = try helpers.makeHorizontalSplitCGImage()
		try encoder.addFrame(image, frameNumber: 0, presentationTimestamp: 0)
		try encoder.addFrame(image, frameNumber: 2, presentationTimestamp: 1)
		#expect(throws: WebPEncoder.Error.self) {
			try encoder.finish()
		}
	}
}
