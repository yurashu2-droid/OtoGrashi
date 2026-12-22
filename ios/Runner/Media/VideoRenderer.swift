import AVFoundation
import CoreImage
import CoreText
import Foundation
import Vision

private func videoRenderDiagnostic(_ message: @autoclosure () -> String) {
  #if DEBUG
    print(message())
  #endif
}

enum VideoRenderError: Error, Equatable {
  case unsupportedContract
  case missingAsset
  case sourceReadFailed
  case writerFailed
  case cancelled
}

enum VideoLayoutPayload: String, Decodable {
  case buildUp
  case stacked
  case sequentialFocus
  case photoDump
}

enum RenderQualityPayload: String, Decodable {
  case preview
  case full

  var dimensions: (width: Int, height: Int) {
    switch self {
    case .preview: (360, 640)
    case .full: (1080, 1920)
    }
  }
}

struct ClipCropPayload: Decodable {
  let assetId: String
  let crop: NormalizedCropPayload
}

struct LyricCuePayload: Decodable {
  let eventIndex: Int
  let text: String
  let offsets: [Int]
  /// Characters that open a new word.
  let breaks: [Int]?
  /// Plain speech outside the beat.
  let spoken: Bool?
}

struct VideoCaptionPayload: Decodable {
  let text: String
  let x: Double
  let y: Double
  let destinationStartSample: Int
  let durationSamples: Int
}

struct VideoSceneEventPayload: Decodable {
  let destinationStartSample: Int
  let durationSamples: Int
  let assetIds: [String]
  let primaryAssetId: String?

  var destinationEndSample: Int {
    let (end, overflow) = destinationStartSample.addingReportingOverflow(durationSamples)
    return overflow ? Int.max : end
  }
}

struct VideoEffectsPayload: Decodable {
  let enabled: [String]
}

struct VideoRecipePayload: Decodable {
  let schemaVersion: Int
  let totalSamples: Int
  let layout: VideoLayoutPayload
  let clipCrops: [ClipCropPayload]
  let captions: [VideoCaptionPayload]
  let lyrics: [LyricCuePayload]
  let events: [VideoSceneEventPayload]
  let effects: VideoEffectsPayload
  let clipNames: [String: String]
  /// Whose everyday this is: the cover of a MAD reads "〇〇の日常".
  let ownerName: String?

  private enum CodingKeys: String, CodingKey {
    case schemaVersion, totalSamples, layout, clipCrops, captions, lyrics, events, effects, clipNames, ownerName
  }

  init(from decoder: Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    schemaVersion = try container.decode(Int.self, forKey: .schemaVersion)
    totalSamples = try container.decodeIfPresent(Int.self, forKey: .totalSamples) ?? 720_000
    layout = try container.decode(VideoLayoutPayload.self, forKey: .layout)
    clipCrops = try Self.decodeBounded(
      ClipCropPayload.self, from: container, forKey: .clipCrops, maximum: 6
    )
    captions = try Self.decodeBounded(
      VideoCaptionPayload.self, from: container, forKey: .captions, maximum: 12
    )
    lyrics = container.contains(.lyrics) ? try Self.decodeBounded(
      LyricCuePayload.self, from: container, forKey: .lyrics, maximum: 128
    ) : []
    events = try Self.decodeBounded(
      VideoSceneEventPayload.self, from: container, forKey: .events,
      maximum: ArrangementPayload.maximumEvents * 2 + 1
    )
    effects = try container.decodeIfPresent(VideoEffectsPayload.self, forKey: .effects)
      ?? VideoEffectsPayload(enabled: [])
    clipNames = try container.decodeIfPresent([String: String].self, forKey: .clipNames) ?? [:]
    ownerName = try container.decodeIfPresent(String.self, forKey: .ownerName)
    let cropIds = clipCrops.map(\.assetId)
    guard schemaVersion == 1, [720_000, 1_440_000, 1_872_000].contains(totalSamples),
      (1...6).contains(clipCrops.count),
      captions.count <= 12,
      events.count <= ArrangementPayload.maximumEvents * 2 + 1,
      !events.isEmpty,
      Set(cropIds).count == cropIds.count,
      clipCrops.allSatisfy({ !$0.assetId.isEmpty && $0.crop.isValid }),
      clipNames.count <= 6,
      clipNames.allSatisfy({ cropIds.contains($0.key) &&
        !$0.value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty &&
        $0.value.count <= 40 }),
      ownerName == nil || (!ownerName!.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty &&
        ownerName!.count <= 20),
      effects.enabled.count <= 3,
      Set(effects.enabled).count == effects.enabled.count,
      effects.enabled.allSatisfy({ ["mirrorCuts", "beatPunch", "echoTiles"].contains($0) }),
      events.first?.destinationStartSample == 0,
      events.last?.destinationEndSample == totalSamples
    else { throw VideoRenderError.unsupportedContract }
    for (index, event) in events.enumerated() {
      guard event.destinationStartSample >= 0,
        event.durationSamples > 0,
        event.destinationEndSample <= totalSamples,
        (1...6).contains(event.assetIds.count),
        Set(event.assetIds).count == event.assetIds.count,
        event.assetIds.allSatisfy(cropIds.contains),
        event.primaryAssetId.map(event.assetIds.contains) ?? true,
        index == 0 || events[index - 1].destinationEndSample == event.destinationStartSample
      else { throw VideoRenderError.unsupportedContract }
    }
    for caption in captions {
      let (end, overflow) = caption.destinationStartSample.addingReportingOverflow(
        caption.durationSamples
      )
      guard !overflow, caption.text.count <= 80,
        caption.x.isFinite, caption.y.isFinite,
        (0...1).contains(caption.x), (0...1).contains(caption.y),
        caption.destinationStartSample >= 0,
        caption.durationSamples > 0,
        end <= totalSamples
      else { throw VideoRenderError.unsupportedContract }
    }
  }

  private static func decodeBounded<Value: Decodable>(
    _ type: Value.Type,
    from container: KeyedDecodingContainer<CodingKeys>,
    forKey key: CodingKeys,
    maximum: Int
  ) throws -> [Value] {
    var values = try container.nestedUnkeyedContainer(forKey: key)
    if let count = values.count, count > maximum {
      throw VideoRenderError.unsupportedContract
    }
    var decoded: [Value] = []
    while !values.isAtEnd {
      guard decoded.count < maximum else { throw VideoRenderError.unsupportedContract }
      decoded.append(try values.decode(Value.self))
    }
    return decoded
  }
}

struct VideoRenderRequestPayload: Decodable {
  let schemaVersion: Int
  let operationId: String
  let projectId: String
  let revision: Int
  let arrangement: ArrangementPayload
  let video: VideoRecipePayload
  let quality: RenderQualityPayload
  var videoFPS: Int { arrangement.performanceMode == "lyricMad" && quality == .full ? 60 : 30 }

  private enum CodingKeys: String, CodingKey {
    case schemaVersion, operationId, projectId, revision, arrangement, video, quality
  }

  init(from decoder: Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    schemaVersion = try container.decode(Int.self, forKey: .schemaVersion)
    operationId = try container.decode(String.self, forKey: .operationId)
    projectId = try container.decode(String.self, forKey: .projectId)
    revision = try container.decode(Int.self, forKey: .revision)
    arrangement = try container.decode(ArrangementPayload.self, forKey: .arrangement)
    video = try container.decode(VideoRecipePayload.self, forKey: .video)
    quality = try container.decode(RenderQualityPayload.self, forKey: .quality)
    guard video.totalSamples == arrangement.totalSamples, schemaVersion == 1, !operationId.isEmpty, !projectId.isEmpty, revision >= 0,
      Set(video.clipCrops.map(\.assetId)) == Set(arrangement.sourceAssetIds)
    else { throw VideoRenderError.unsupportedContract }
  }
}

struct VideoRenderReport {
  let url: URL
  let frameCount: Int
  let width: Int
  let height: Int
}

/// Switching on willResignActive waits for any in-flight GPU draw to finish.
/// Subsequent frames use the same image graph and color space on the CPU.
final class VideoRenderContext: @unchecked Sendable {
  private let lock = NSLock()
  private let interruptionLock = NSLock()
  private let cancellation: CancellationToken?
  private var interrupted = false
  private var backgrounded = false
  private lazy var hardware = CIContext(options: [.cacheIntermediates: false])
  private lazy var software = CIContext(options: [
    .cacheIntermediates: false, .useSoftwareRenderer: true,
  ])

  init(cancellation: CancellationToken? = nil) {
    self.cancellation = cancellation
  }

  var usesSoftwareRenderer: Bool {
    lock.lock()
    defer { lock.unlock() }
    return backgrounded
  }

  func setBackgrounded(_ value: Bool) {
    lock.lock()
    backgrounded = value
    lock.unlock()
  }

  func render(
    _ image: CIImage, to buffer: CVPixelBuffer, bounds: CGRect, colorSpace: CGColorSpace?
  ) {
    withRenderer { renderer, _ in
      renderer.render(image, to: buffer, bounds: bounds, colorSpace: colorSpace)
    }
  }

  func withRenderer<Value>(_ work: (CIContext, Bool) -> Value) -> Value {
    lock.lock()
    defer { lock.unlock() }
    return work(backgrounded ? software : hardware, backgrounded)
  }

  func cancelInterruptedAttempt() {
    interruptionLock.lock()
    interrupted = true
    interruptionLock.unlock()
    cancellation?.cancel()
  }

  var wasInterrupted: Bool {
    interruptionLock.lock()
    defer { interruptionLock.unlock() }
    return interrupted
  }
}

struct VideoRenderer {
  static let frameCount = 450
  static let framesPerSecond = 30
  let audioRenderer: AudioRenderer
  private let context: VideoRenderContext
  private let progress: ((String, Double) -> Void)?

  init(
    audioRenderer: AudioRenderer = AudioRenderer(),
    context: VideoRenderContext = VideoRenderContext(),
    progress: ((String, Double) -> Void)? = nil
  ) {
    self.audioRenderer = audioRenderer
    self.context = context
    self.progress = progress
  }

  static func nearestFrame(forSample sample: Int) -> Int {
    (sample * framesPerSecond + 24_000) / 48_000
  }

  func render(
    request: VideoRenderRequestPayload,
    assets: [String: URL],
    outputURL: URL,
    cancellation: CancellationToken
  ) async throws -> VideoRenderReport {
    try checkCancellation(cancellation)
    let fps = request.videoFPS
    let samplesPerFrame = 48_000 / fps
    let outputFrames = request.arrangement.totalSamples / samplesPerFrame
    let requiredIds = Set(request.arrangement.videoEvents.map(\.assetId))
      .union(request.video.events.flatMap(\.assetIds))
    guard requiredIds.allSatisfy({ assets[$0] != nil }) else {
      throw VideoRenderError.missingAsset
    }
    let renderStartNs = DispatchTime.now().uptimeNanoseconds
    let audioURL = outputURL.deletingPathExtension().appendingPathExtension("caf")
    defer { try? FileManager.default.removeItem(at: audioURL) }
    let dimensions = request.quality.dimensions
    // Run audio rendering and video source provider setup concurrently.
    async let audioReportTask = audioRenderer.render(
      arrangement: request.arrangement,
      assets: assets,
      outputURL: audioURL,
      cancellation: cancellation,
      onProgress: { index, total in
        progress?("audio", 0.48 * Double(index) / Double(max(1, total)))
      }
    )
    async let providersTask = makeProviders(
      assets: assets,
      requiredIds: requiredIds,
      videoEvents: request.arrangement.videoEvents,
      scenes: request.video.events,
      layout: request.video.layout,
      maximumSize: CGSize(width: dimensions.width, height: dimensions.height),
      cancellation: cancellation
    )
    let (audioReport, providers) = try await (audioReportTask, providersTask)
    let prepElapsedMs = (DispatchTime.now().uptimeNanoseconds &- renderStartNs) / 1_000_000
    videoRenderDiagnostic("VIDEO_STAGE audio_and_providers_complete count=\(providers.count) elapsed_ms=\(prepElapsedMs)")
    try checkCancellation(cancellation)
    let lyrics = request.arrangement.performanceMode == "lyricMad"
      ? try LyricDirector(request, peaks: audioReport.eventPeaks, context: context) : nil
    if let lyrics {
      try await lyrics.prepare { event, sample in
        try await madImage(event, sample, request: request, providers: providers)
      }
      try checkCancellation(cancellation)
    }
    let waveformPeaks: [CGFloat]
    if lyrics == nil && (request.video.layout == .buildUp || request.arrangement.performanceMode != "natural") {
      waveformPeaks = (try? Self.waveformPeaks(from: audioURL)) ?? []
    } else {
      waveformPeaks = []
    }
    let prepared = PreparedRenderData(request: request)
    progress?("video", 0.5)
    let mad = request.arrangement.performanceMode == "mad"
      ? MadDirector(request: request, peaks: audioReport.eventPeaks, context: context) : nil
    // stills for the あつめる form, taken once per render
    let collectCache = CollectStillCache()
    // the とびだす form draws a 3D scene; it is built once per render
    let windowFrames = request.arrangement.performanceMode == "window"
      ? WindowFrameRenderer(width: dimensions.width, height: dimensions.height, ground: Self.performanceGround("window")) : nil
    if FileManager.default.fileExists(atPath: outputURL.path) {
      try FileManager.default.removeItem(at: outputURL)
    }
    let writer = try AVAssetWriter(outputURL: outputURL, fileType: .mp4)
    let videoInput = AVAssetWriterInput(
      mediaType: .video,
      outputSettings: [
        AVVideoCodecKey: AVVideoCodecType.h264,
        AVVideoWidthKey: dimensions.width,
        AVVideoHeightKey: dimensions.height,
        AVVideoCompressionPropertiesKey: [
          AVVideoAverageBitRateKey: request.quality == .full ? (fps == 60 ? 14_000_000 : 8_000_000) : 900_000,
          AVVideoExpectedSourceFrameRateKey: fps,
          AVVideoMaxKeyFrameIntervalKey: fps,
        ],
        AVVideoColorPropertiesKey: [
          AVVideoColorPrimariesKey: AVVideoColorPrimaries_ITU_R_709_2,
          AVVideoTransferFunctionKey: AVVideoTransferFunction_ITU_R_709_2,
          AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_709_2,
        ],
      ]
    )
    videoInput.expectsMediaDataInRealTime = false
    let adaptor = AVAssetWriterInputPixelBufferAdaptor(
      assetWriterInput: videoInput,
      sourcePixelBufferAttributes: [
        kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
        kCVPixelBufferWidthKey as String: dimensions.width,
        kCVPixelBufferHeightKey as String: dimensions.height,
        kCVPixelBufferIOSurfacePropertiesKey as String: [:],
      ]
    )
    let audioInput = AVAssetWriterInput(
      mediaType: .audio,
      outputSettings: [
        AVFormatIDKey: kAudioFormatMPEG4AAC,
        AVSampleRateKey: 48_000,
        AVNumberOfChannelsKey: 1,
        AVEncoderBitRateKey: 128_000,
      ]
    )
    audioInput.expectsMediaDataInRealTime = false
    guard writer.canAdd(videoInput), writer.canAdd(audioInput) else {
      throw VideoRenderError.writerFailed
    }
    writer.add(videoInput)
    writer.add(audioInput)
    guard writer.startWriting() else { throw VideoRenderError.writerFailed }
    videoRenderDiagnostic("VIDEO_STAGE writer_started status=\(writer.status.rawValue)")
    writer.startSession(atSourceTime: .zero)
    let writerProgress = VideoWriterProgress()
    let watchdog = VideoWriterWatchdog(progress: writerProgress) {
      cancellation.cancel()
      providers.values.forEach { $0.cancelImageGeneration() }
      writer.cancelWriting()
      videoRenderDiagnostic(
        "VIDEO_STAGE writer_watchdog stalled \(writerDiagnosticState(writer, videoInput: videoInput, audioInput: audioInput))"
      )
    }
    let watchdogTask = Task {
      while !Task.isCancelled {
        try? await Task.sleep(nanoseconds: 250_000_000)
        guard !Task.isCancelled else { break }
        if cancellation.isCancelled || writer.status == .failed || writer.status == .cancelled {
          providers.values.forEach { $0.cancelImageGeneration() }
          writer.cancelWriting()
          break
        }
        if watchdog.check() { break }
      }
    }

    let audioTask = Task { () -> Result<Void, Error> in
      do {
        try await appendAudio(
          audioURL,
          to: audioInput,
          videoInput: videoInput,
          writer: writer,
          cancellation: cancellation,
          progress: writerProgress
        )
        audioInput.markAsFinished()
        videoRenderDiagnostic(
          "VIDEO_STAGE input_finished role=audio \(writerDiagnosticState(writer, videoInput: videoInput, audioInput: audioInput))"
        )
        return .success(())
      } catch {
        cancellation.cancel()
        return .failure(error)
      }
    }
    do {
      for frame in 0..<outputFrames {
        try checkCancellation(cancellation)
        try await waitUntilReady(
          videoInput,
          role: "video",
          index: frame,
          videoInput: videoInput,
          audioInput: audioInput,
          writer: writer,
          cancellation: cancellation,
          progress: writerProgress
        )
        guard let pool = adaptor.pixelBufferPool else {
          throw VideoRenderError.writerFailed
        }
        var optionalBuffer: CVPixelBuffer?
        guard CVPixelBufferPoolCreatePixelBuffer(nil, pool, &optionalBuffer) == kCVReturnSuccess,
          let buffer = optionalBuffer
        else { throw VideoRenderError.writerFailed }
        try await withTaskCancellationHandler(operation: {
          if let lyrics {
            let sample = frame * samplesPerFrame
            try await lyrics.draw(sample, into: buffer) { event, sample in
              try await madImage(event, sample, request: request, providers: providers)
            }
            try drawCaptions(request.video.captions.filter {
              sample >= $0.destinationStartSample && sample < $0.destinationStartSample + $0.durationSamples
            }, into: buffer, width: dimensions.width, height: dimensions.height)
          } else if let mad {
            try await mad.draw(frame: frame, width: dimensions.width, height: dimensions.height,
              into: buffer, context: context) { event, sample in
              try await madImage(event, sample, request: request, providers: providers)
            }
          } else {
            try await drawFrame(
              frame,
              request: request,
              prepared: prepared,
              providers: providers,
              waveformPeaks: waveformPeaks,
              eventPeaks: audioReport.eventPeaks,
              into: buffer,
              width: dimensions.width,
              height: dimensions.height,
              collectCache: collectCache,
              windowFrames: windowFrames
            )
          }
        }, onCancel: {
          providers.values.forEach { $0.cancelImageGeneration() }
        })
        guard adaptor.append(
          buffer,
          withPresentationTime: CMTime(value: CMTimeValue(frame), timescale: CMTimeScale(fps))
        ) else {
          videoRenderDiagnostic(
            "VIDEO_STAGE append_failed role=video index=\(frame) \(writerDiagnosticState(writer, videoInput: videoInput, audioInput: audioInput))"
          )
          throw VideoRenderError.writerFailed
        }
        writerProgress.markProgress()
        if frame == 0 || frame % fps == 0 || frame == outputFrames - 1 {
          progress?("video", 0.5 + 0.43 * Double(frame + 1) / Double(outputFrames))
          videoRenderDiagnostic(
            "VIDEO_STAGE video_frame frame=\(frame) pts=\(CMTime(value: CMTimeValue(frame), timescale: CMTimeScale(fps)))"
          )
        }
        if frame == 0 { videoRenderDiagnostic("VIDEO_STAGE first_video_append") }
      }
      videoInput.markAsFinished()
      videoRenderDiagnostic(
        "VIDEO_STAGE input_finished role=video \(writerDiagnosticState(writer, videoInput: videoInput, audioInput: audioInput))"
      )
      let audioResult = await audioTask.value
      try audioResult.get()
      // Keep cancellation/stall detection alive through finishWriting too.
      // Previously a finalization stall could leave Flutter waiting forever.
      writerProgress.markProgress()
      progress?("finalizing", 0.94)
      writer.endSession(atSourceTime: CMTime(value: CMTimeValue(request.arrangement.totalSamples), timescale: 48_000))
      videoRenderDiagnostic(
        "VIDEO_STAGE finish_writing begin \(writerDiagnosticState(writer, videoInput: videoInput, audioInput: audioInput))"
      )
      await withCheckedContinuation { continuation in
        writer.finishWriting { continuation.resume() }
      }
      watchdogTask.cancel()
      _ = await watchdogTask.value
      videoRenderDiagnostic(
        "VIDEO_STAGE finish_writing end total_elapsed_ms=\((DispatchTime.now().uptimeNanoseconds &- renderStartNs) / 1_000_000) \(writerDiagnosticState(writer, videoInput: videoInput, audioInput: audioInput))"
      )
      guard writer.status == .completed else { throw VideoRenderError.writerFailed }
      try checkCancellation(cancellation)
      return VideoRenderReport(
        url: outputURL,
        frameCount: outputFrames,
        width: dimensions.width,
        height: dimensions.height
      )
    } catch {
      cancellation.cancel()
      watchdogTask.cancel()
      _ = await watchdogTask.value
      providers.values.forEach { $0.cancelImageGeneration() }
      audioTask.cancel()
      let audioResult = await audioTask.value
      writer.cancelWriting()
      try? FileManager.default.removeItem(at: outputURL)
      let primaryError: Error = watchdog.didStall ? VideoRenderError.writerFailed : error
      if case let .failure(audioError) = audioResult {
        throw Self.preferredProducerError(primary: primaryError, audio: audioError)
      }
      throw primaryError
    }
  }

  /// The picture a MAD event shows at an output sample, cropped like any clip.
  private func madImage(_ event: MadVideoEvent, _ sample: Int, request: VideoRenderRequestPayload,
                        providers: [String: SourceProvider]) async throws -> CIImage {
    guard let provider = providers[event.assetId] else { throw VideoRenderError.missingAsset }
    let requested = CMTime(value: CMTimeValue(event.sourceSample(sample)), timescale: 48_000)
    let last = CMTimeMaximum(.zero, provider.duration - CMTime(value: 1, timescale: 600))
    let time = CMTimeMinimum(last, CMTimeMaximum(.zero, requested))
    var image = CIImage(cgImage: try await provider.image(at: time))
    if let crop = request.video.clipCrops.first(where: { $0.assetId == event.assetId })?.crop {
      image = image.cropped(to: CGRect(x: image.extent.minX + CGFloat(crop.x) * image.extent.width,
        y: image.extent.minY + CGFloat(1 - crop.y - crop.height) * image.extent.height,
        width: CGFloat(crop.width) * image.extent.width, height: CGFloat(crop.height) * image.extent.height))
      image = image.transformed(by: CGAffineTransform(translationX: -image.extent.minX, y: -image.extent.minY))
    }
    return image
  }

  static func preferredProducerError(primary: Error, audio: Error) -> Error {
    guard primary as? VideoRenderError == .cancelled,
      !isCancellationError(audio)
    else { return primary }
    return audio
  }

  private static func isCancellationError(_ error: Error) -> Bool {
    error is CancellationError || error as? VideoRenderError == .cancelled
  }

  private func makeProviders(
    assets: [String: URL],
    requiredIds: Set<String>,
    videoEvents: [VideoEventPayload],
    scenes: [VideoSceneEventPayload],
    layout: VideoLayoutPayload,
    maximumSize: CGSize,
    cancellation: CancellationToken
  ) async throws
    -> [String: SourceProvider]
  {
    let sourceRanges = Self.sourceRangesByAsset(videoEvents: videoEvents)
    return try await withThrowingTaskGroup(of: (String, SourceProvider).self) { group in
      for id in requiredIds {
        guard let url = assets[id] else { throw VideoRenderError.missingAsset }
        let ranges = sourceRanges[id] ?? []
        group.addTask {
          let asset = AVURLAsset(url: url)
          let duration = try await asset.load(.duration)
          guard duration.isNumeric, duration > .zero else {
            throw VideoRenderError.sourceReadFailed
          }
          let generator = AVAssetImageGenerator(asset: asset)
          generator.appliesPreferredTrackTransform = true
          generator.maximumSize = maximumSize
          generator.dynamicRangePolicy = .forceSDR
          let halfFrame = CMTime(value: 1, timescale: 60)
          generator.requestedTimeToleranceBefore = halfFrame
          generator.requestedTimeToleranceAfter = halfFrame
          guard let track = try await asset.loadTracks(withMediaType: .video).first else {
            throw VideoRenderError.sourceReadFailed
          }
          let timestamps = try Self.scanSourceTimestamps(
            asset: asset,
            track: track,
            timeRanges: ranges,
            cancellation: cancellation
          )
          return (
            id,
            SourceProvider(
              generator: generator,
              duration: duration,
              timestamps: timestamps,
              sourceRanges: ranges
            )
          )
        }
      }
      var result: [String: SourceProvider] = [:]
      result.reserveCapacity(requiredIds.count)
      for try await (id, provider) in group {
        result[id] = provider
      }
      return result
    }
  }

  static func sourceRangesByAsset(
    videoEvents: [VideoEventPayload]
  ) -> [String: [CMTimeRange]] {
    var ranges: [String: [CMTimeRange]] = [:]
    for event in videoEvents {
      guard event.sourceVideoStartTime.denominator > 0, event.durationSamples > 0 else {
        continue
      }
      let timescale = CMTimeScale(event.sourceVideoStartTime.denominator)
      let start = CMTime(
        value: CMTimeValue(event.sourceVideoStartTime.numerator),
        timescale: timescale
      )
      let duration = CMTime(value: CMTimeValue(event.effectiveSourceDurationSamples), timescale: timescale)
      guard start.isNumeric, duration.isNumeric, duration > .zero else { continue }
      ranges[event.assetId, default: []].append(
        CMTimeRange(start: start, duration: duration)
      )
    }
    return ranges.mapValues { mergeSourceRanges($0) }
  }

  private static func mergeSourceRanges(_ ranges: [CMTimeRange]) -> [CMTimeRange] {
    let sorted = ranges.sorted { CMTimeCompare($0.start, $1.start) < 0 }
    var merged: [CMTimeRange] = []
    for range in sorted {
      guard range.isValid, range.duration > .zero else { continue }
      guard let previous = merged.last else {
        merged.append(range)
        continue
      }
      let previousEnd = previous.end
      if CMTimeCompare(range.start, previousEnd) <= 0 {
        let end = CMTimeCompare(previousEnd, range.end) >= 0 ? previousEnd : range.end
        merged[merged.count - 1] = CMTimeRange(
          start: previous.start,
          end: end
        )
      } else {
        merged.append(range)
      }
    }
    return merged
  }

  func sourceTimestamps(
    asset: AVAsset,
    track: AVAssetTrack,
    timeRanges: [CMTimeRange] = [],
    cancellation: CancellationToken? = nil
  ) throws -> [CMTime] {
    try Self.scanSourceTimestamps(
      asset: asset,
      track: track,
      timeRanges: timeRanges,
      cancellation: cancellation
    )
  }

  private static func scanSourceTimestamps(
    asset: AVAsset,
    track: AVAssetTrack,
    timeRanges: [CMTimeRange] = [],
    cancellation: CancellationToken? = nil
  ) throws -> [CMTime] {
    var timestamps: [CMTime] = []
    var scannedSamples = 0
    let ranges = timeRanges.isEmpty ? [nil] : timeRanges.map(Optional.some)
    for range in ranges {
      let reader = try AVAssetReader(asset: asset)
      let output = AVAssetReaderTrackOutput(track: track, outputSettings: nil)
      output.alwaysCopiesSampleData = false
      let acceptedRange = range.map(Self.expandedSourceRange)
      if let range, let acceptedRange {
        reader.timeRange = acceptedRange
        videoRenderDiagnostic(
          "VIDEO_STAGE source_pts_reader bounded start=\(range.start) duration=\(range.duration)"
        )
      }
      guard reader.canAdd(output) else {
        videoRenderDiagnostic("VIDEO_STAGE source_pts_reader cannot_add_output")
        throw VideoRenderError.sourceReadFailed
      }
      reader.add(output)
      guard reader.startReading() else {
        videoRenderDiagnostic("VIDEO_STAGE source_pts_reader start_failed")
        throw VideoRenderError.sourceReadFailed
      }
      while let sample = output.copyNextSampleBuffer() {
        if let cancellation, cancellation.isCancelled || Task.isCancelled {
          throw VideoRenderError.cancelled
        }
        scannedSamples += 1
        guard scannedSamples <= 2_100 else {
          videoRenderDiagnostic(
            "VIDEO_STAGE source_pts_reader scan_cap scanned=\(scannedSamples) frames=\(timestamps.count)"
          )
          throw VideoRenderError.sourceReadFailed
        }
        if let timestamp = try Self.sourceTimestamp(from: sample) {
          if let acceptedRange {
            if CMTimeCompare(timestamp, acceptedRange.start) < 0 ||
              CMTimeCompare(timestamp, acceptedRange.end) > 0 {
              continue
            }
          }
          guard timestamps.count < 2_000 else {
            videoRenderDiagnostic(
              "VIDEO_STAGE source_pts_reader frame_cap count=\(timestamps.count)"
            )
            throw VideoRenderError.sourceReadFailed
          }
          timestamps.append(timestamp)
        }
      }
      videoRenderDiagnostic(
        "VIDEO_STAGE source_pts_reader status=\(reader.status.rawValue) count=\(timestamps.count) error=\(String(reflecting: reader.error))"
      )
      if let error = reader.error {
        videoRenderDiagnostic(
          "VIDEO_STAGE source_pts_reader_error reflected=\(String(reflecting: error))"
        )
        throw error
      }
      guard reader.status == .completed else {
        videoRenderDiagnostic(
          "VIDEO_STAGE source_pts_reader incomplete status=\(reader.status.rawValue) count=\(timestamps.count)"
        )
        throw VideoRenderError.sourceReadFailed
      }
    }
    guard !timestamps.isEmpty else {
      videoRenderDiagnostic(
        "VIDEO_STAGE source_pts_reader incomplete_or_empty count=\(timestamps.count)"
      )
      throw VideoRenderError.sourceReadFailed
    }
    // Compressed packets may arrive in decode order (B-frames), not presentation order.
    return timestamps.sorted { CMTimeCompare($0, $1) < 0 }.reduce(into: [CMTime]()) { result, timestamp in
      if result.last.map({ CMTimeCompare($0, timestamp) != 0 }) ?? true {
        result.append(timestamp)
      }
    }
  }

  private static func expandedSourceRange(_ range: CMTimeRange) -> CMTimeRange {
    let boundary = CMTime(value: 1, timescale: 600)
    let start = CMTimeMaximum(.zero, range.start - boundary)
    let end = range.end + boundary
    return CMTimeRange(start: start, end: end)
  }

  static func sourceTimestamp(from sample: CMSampleBuffer) throws -> CMTime? {
    let sampleCount = CMSampleBufferGetNumSamples(sample)
    if sampleCount == 0 {
      let attachments = CMCopyDictionaryOfAttachments(
        allocator: kCFAllocatorDefault,
        target: sample,
        attachmentMode: kCMAttachmentMode_ShouldPropagate
      ) as? [AnyHashable: Any]
      let keys = attachments?.keys.map { String(describing: $0) }.sorted() ?? []
      videoRenderDiagnostic(
        "VIDEO_STAGE source_pts_reader skipped_marker samples=0 keys=\(keys)"
      )
      return nil
    }
    do {
      return try sourceTimestamp(
        sampleCount: sampleCount,
        presentationTimestamp: CMSampleBufferGetPresentationTimeStamp(sample)
      )
    } catch {
      videoRenderDiagnostic(
        "VIDEO_STAGE source_pts_reader invalid_media_pts samples=\(sampleCount)"
      )
      throw error
    }
  }

  static func sourceTimestamp(
    sampleCount: Int,
    presentationTimestamp: CMTime
  ) throws -> CMTime? {
    guard sampleCount > 0 else { return nil }
    guard presentationTimestamp.isNumeric else { throw VideoRenderError.sourceReadFailed }
    return presentationTimestamp
  }

  fileprivate struct IndexedVideoEvent {
    let originalIndex: Int
    let event: VideoEventPayload
  }

  /// Precomputed per-render lookup tables so per-frame drawing never re-sorts
  /// or linearly scans all video events on every frame.
  fileprivate struct PreparedRenderData {
    let sortedEvents: [IndexedVideoEvent]
    let performanceKeys: [String]
    let performanceEventsByKey: [String: [IndexedVideoEvent]]
    let windowKeys: [String]
    let windowEventsByKey: [String: [IndexedVideoEvent]]
    let cropsByAssetId: [String: NormalizedCropPayload]

    init(request: VideoRenderRequestPayload) {
      let sorted = request.arrangement.videoEvents.enumerated().sorted {
        $0.element.destinationStartSample == $1.element.destinationStartSample
          ? $0.offset < $1.offset
          : $0.element.destinationStartSample < $1.element.destinationStartSample
      }.map { IndexedVideoEvent(originalIndex: $0.offset, event: $0.element) }
      sortedEvents = sorted

      var perfKeys: [String] = []
      var perfMap: [String: [IndexedVideoEvent]] = [:]
      var winKeys: [String] = []
      var winMap: [String: [IndexedVideoEvent]] = [:]
      for item in sorted {
        let pKey = "\(item.event.assetId)#\(item.event.partIndex ?? 0)"
        if perfMap[pKey] == nil { perfKeys.append(pKey) }
        perfMap[pKey, default: []].append(item)

        let aKey = item.event.assetId
        if winMap[aKey] == nil { winKeys.append(aKey) }
        winMap[aKey, default: []].append(item)
      }
      performanceKeys = perfKeys
      performanceEventsByKey = perfMap
      windowKeys = Array(winKeys.prefix(6))
      windowEventsByKey = winMap

      var crops: [String: NormalizedCropPayload] = [:]
      for clipCrop in request.video.clipCrops {
        crops[clipCrop.assetId] = clipCrop.crop
      }
      cropsByAssetId = crops
    }
  }

  private func drawFrame(
    _ frame: Int,
    request: VideoRenderRequestPayload,
    prepared: PreparedRenderData,
    providers: [String: SourceProvider],
    waveformPeaks: [CGFloat],
    eventPeaks: [[Float]],
    into buffer: CVPixelBuffer,
    width: Int,
    height: Int,
    collectCache: CollectStillCache? = nil,
    windowFrames: WindowFrameRenderer? = nil
  ) async throws {
    let sample = frame * 1_600
    if request.arrangement.performanceMode == "window", let windowFrames {
      try await drawWindowFrame(frame, request: request, prepared: prepared, providers: providers,
        eventPeaks: eventPeaks, renderer: windowFrames, into: buffer, width: width, height: height)
      return
    }
    if request.arrangement.performanceMode == "collect" {
      try await drawCollectFrame(frame, request: request, providers: providers,
        cache: collectCache ?? CollectStillCache(), into: buffer, width: width, height: height)
      return
    }
    if request.arrangement.performanceMode != "natural" {
      try await drawPerformanceFrame(frame, request: request, prepared: prepared, providers: providers,
        waveformPeaks: waveformPeaks, eventPeaks: eventPeaks, into: buffer, width: width, height: height)
      return
    }
    guard let scene = request.video.events.first(where: {
      sample >= $0.destinationStartSample && sample < $0.destinationEndSample
    }) else { throw VideoRenderError.unsupportedContract }
    var canvas = CIImage(color: CIColor.black).cropped(
      to: CGRect(x: 0, y: 0, width: width, height: height)
    )
    // The sound clock is authoritative even when opening an older bar-based
    // recipe. Never hide an audible source behind a silent selected picture.
    let active = request.arrangement.videoEvents.filter {
      sample >= $0.destinationStartSample && sample < $0.destinationStartSample + $0.durationSamples
    }
    let activeIds = Set(active.map(\.assetId))
    let visibleAssetIds = active.isEmpty
      ? Self.visibleAssetIds(scene: scene, layout: request.video.layout)
      : scene.assetIds.filter(activeIds.contains) + active.map(\.assetId)
        .filter { !scene.assetIds.contains($0) }
        .reduce(into: [String]()) { if !$0.contains($1) { $0.append($1) } }
    // Sequential focus still foregrounds the speaker, but the other audible
    // voices get their own panels instead of being invisible.
    let renderLayout: VideoLayoutPayload = request.video.layout == .sequentialFocus && visibleAssetIds.count > 1
      ? .buildUp : request.video.layout
    let targets = Self.targetRects(
      count: visibleAssetIds.count,
      layout: renderLayout,
      width: CGFloat(width),
      height: CGFloat(height)
    )
    for (index, id) in visibleAssetIds.enumerated() {
      guard let provider = providers[id],
        let crop = request.video.clipCrops.first(where: { $0.assetId == id })?.crop
      else { throw VideoRenderError.missingAsset }
      let target = targets[index]
      let tileCount = request.video.effects.enabled.contains("echoTiles") || request.video.layout == .buildUp
        ? Self.buildUpTileCount(assetId: id, sample: sample, events: request.arrangement.events)
        : 1
      let activeVideoEvents = request.arrangement.videoEvents.filter { event in
        event.assetId == id && sample >= event.destinationStartSample &&
          sample < event.destinationStartSample + event.durationSamples
      }
      for (tileIndex, tile) in Self.tileRects(in: target, count: tileCount).enumerated() {
        let matchingEvents = activeVideoEvents.isEmpty
          ? request.arrangement.videoEvents
          : [activeVideoEvents[activeVideoEvents.count - 1
              - min(tileIndex, activeVideoEvents.count - 1)]]
        let sourceTime = Self.sourceTime(
          assetId: id,
          sample: sample,
          events: matchingEvents,
          duration: provider.duration
        )
        let image = CIImage(cgImage: try await provider.image(at: sourceTime))
        let sourceCrop = CGRect(
          x: image.extent.minX + CGFloat(crop.x) * image.extent.width,
          y: image.extent.minY + CGFloat(1 - crop.y - crop.height) * image.extent.height,
          width: CGFloat(crop.width) * image.extent.width,
          height: CGFloat(crop.height) * image.extent.height
        )
        var cropped = image.cropped(to: sourceCrop)
        let current = activeVideoEvents.isEmpty ? nil : matchingEvents.first
        if request.video.effects.enabled.contains("mirrorCuts"), current?.isMirrored == true {
          cropped = cropped.transformed(by: CGAffineTransform(a: -1, b: 0, c: 0, d: 1,
            tx: cropped.extent.minX + cropped.extent.maxX, ty: 0))
        }
        let audioEvent = current.flatMap { v in request.arrangement.events.first {
          $0.assetId == v.assetId && $0.destinationStartSample == v.destinationStartSample &&
            $0.durationSamples == v.durationSamples &&
            $0.effectiveSourceDurationSamples == v.effectiveSourceDurationSamples &&
            $0.sourceStartSample == v.sourceVideoStartTime.numerator
        }}
        let age = audioEvent.map { Self.musicalAccentAge(event: $0, sample: sample) } ?? 48_000
        let punch: CGFloat = request.video.effects.enabled.contains("beatPunch")
          ? 1 + 0.09 * CGFloat(max(0, 1 - Double(age) / 7_200)) : 1
        let scale = max(tile.width / cropped.extent.width, tile.height / cropped.extent.height) * punch
        let scaled = cropped.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
        let translated = scaled.transformed(
          by: CGAffineTransform(
            translationX: tile.midX - scaled.extent.midX,
            y: tile.midY - scaled.extent.midY
          )
        ).cropped(to: tile)
        canvas = translated.composited(over: canvas)
      }
    }
    context.render(
      canvas,
      to: buffer,
      bounds: CGRect(x: 0, y: 0, width: width, height: height),
      colorSpace: CGColorSpace(name: CGColorSpace.itur_709)
    )
    try drawCaptions(
      request.video.captions.filter {
        sample >= $0.destinationStartSample
          && sample < $0.destinationStartSample + $0.durationSamples
      },
      into: buffer,
      width: width,
      height: height
    )
    if request.video.layout == .buildUp {
      try drawRhythmAccents(
        events: request.arrangement.events,
        sample: sample,
        visibleAssetIds: visibleAssetIds,
        targets: targets,
        waveformPeaks: waveformPeaks,
        into: buffer,
        width: width,
        height: height
      )
    }
    try drawSoundNames(
      names: request.video.clipNames,
      events: request.arrangement.events,
      sample: sample,
      visibleAssetIds: visibleAssetIds,
      targets: targets,
      layout: request.video.layout,
      into: buffer,
      width: width,
      height: height
    )
  }

  // All performance pictures are driven by the same bounded audio events.
  // Inactive pads hold a real frame; only sounding pads bounce and emit rings.
  private struct PerformanceCard {
    let event: VideoEventPayload
    let playing: Bool
    let rect: CGRect
    let index: Int
    let age: Int
    let peaks: [Float]
    let voices: Int
  }

  static func performanceRects(count: Int, mode: String, width: CGFloat, height: CGFloat) -> [CGRect] {
    guard count > 0 else { return [] }
    let margin = width * 0.06
    let gap = width * 0.035
    let top = height * 0.79
    let usableHeight = height * 0.62
    let columns = mode == "mosaic" ? 3 : count > 6 ? 3 : count == 1 ? 1 : 2
    let rows = mode == "mosaic" ? max(3, (count + 2) / 3) : (count + columns - 1) / columns
    let cellWidth = (width - 2 * margin - CGFloat(columns - 1) * gap) / CGFloat(columns)
    let cellHeight = (usableHeight - CGFloat(rows - 1) * gap) / CGFloat(rows)
    return (0..<count).map { i in
      let w = mode == "vinyl" ? min(cellWidth, cellHeight - width * 0.045) : cellWidth
      let h = mode == "mosaic" ? min(cellHeight, w * 1.34) : mode == "vinyl" ? w : min(cellHeight, w * 1.14)
      return CGRect(x: margin + CGFloat(i % columns) * (cellWidth + gap) + (cellWidth - w) / 2,
        y: top - CGFloat(i / columns) * (cellHeight + gap) - h, width: w, height: h)
    }
  }

  private func drawPerformanceFrame(_ frame: Int, request: VideoRenderRequestPayload,
    prepared: PreparedRenderData,
    providers: [String: SourceProvider], waveformPeaks: [CGFloat], eventPeaks: [[Float]], into buffer: CVPixelBuffer,
    width: Int, height: Int) async throws {
    let sample = frame * 1600
    let mode = request.arrangement.performanceMode
    let w = CGFloat(width), h = CGFloat(height)
    let bounds = CGRect(x: 0, y: 0, width: w, height: h)
    func key(_ e: VideoEventPayload) -> String { "\(e.assetId)#\(e.partIndex ?? 0)" }
    var keys = prepared.performanceKeys
    let active = prepared.sortedEvents.filter {
      sample >= $0.event.destinationStartSample && sample < $0.event.destinationStartSample + $0.event.durationSamples
    }
    var activeByKey: [String: [IndexedVideoEvent]] = [:]
    for item in active { activeByKey[key(item.event), default: []].append(item) }
    // Protect audible cards when a large bank needs pagination.
    if keys.count > 18 {
      let live = keys.filter { activeByKey[$0] != nil }
      keys = live + keys.filter { activeByKey[$0] == nil }.prefix(max(0, 18 - live.count))
    }
    var rects = Self.performanceRects(count: keys.count, mode: mode, width: w, height: h)
    if mode == "voiceLead", let phrase = request.arrangement.events.last(where: {
      $0.treatment == "phrase" && sample >= $0.destinationStartSample && sample < $0.destinationStartSample + $0.durationSamples
    }), let main = keys.firstIndex(of: "\(phrase.assetId)#\(phrase.partIndex ?? 0)") {
      // The speaker is foreground, but every backing source remains visible.
      let others = keys.indices.filter { $0 != main }
      rects[main] = CGRect(x: w * 0.06, y: h * 0.36, width: w * 0.88, height: h * 0.43)
      for (position, index) in others.enumerated() {
        let columns = max(1, min(4, others.count)), row = position / max(1, min(4, others.count))
        let rows = max(1, (others.count + columns - 1) / columns)
        let gap = w * 0.02
        let size = min(w * 0.2, (h * 0.22 - CGFloat(rows - 1) * gap) / CGFloat(rows))
        rects[index] = CGRect(x: w * 0.06 + CGFloat(position % columns) * w * 0.225,
          y: h * 0.32 - CGFloat(row + 1) * size - CGFloat(row) * gap, width: size, height: size)
      }
    }
    // Resolve per-card state first so source frames can be fetched concurrently.
    struct PendingCard {
      let index: Int
      let indexed: IndexedVideoEvent
      let provider: SourceProvider
      let sourceTime: CMTime
      let isPlaying: Bool
      let age: Int
      let tile: CGRect
      let peaks: [Float]
      let voices: Int
    }
    var pending: [PendingCard] = []
    pending.reserveCapacity(keys.count)
    for (index, identity) in keys.enumerated() {
      let all = prepared.performanceEventsByKey[identity] ?? []
      let live = activeByKey[identity] ?? []
      let historical = all.last { $0.event.destinationStartSample <= sample }
      if (mode == "mosaic" || mode == "loopStation"), historical == nil { continue }
      guard let chosen = live.last ?? historical ?? all.first,
        let provider = providers[chosen.event.assetId] else { continue }
      let event = chosen.event
      let audioIndex = chosen.originalIndex
      let peaks = audioIndex < eventPeaks.count ? eventPeaks[audioIndex] : []
      let localFrame = max(0, sample - event.destinationStartSample) / 1600
      let audible = peaks.isEmpty || (localFrame < peaks.count && peaks[localFrame] > 0.0001)
      let isPlaying = !live.isEmpty && audible
      let age = isPlaying ? sample - event.destinationStartSample : 48000
      // Beat-aware punch inside a long word, without rewinding its video.
      let curve = request.arrangement.events[audioIndex].pitchSteps ?? []
      let onset = curve.last { $0.offsetSamples <= age }?.offsetSamples ?? 0
      let punch = isPlaying ? CGFloat(max(0, 1 - Double(age - onset) / 6500)) : 0
      let baseRect = rects[index]
      let factor: CGFloat = mode == "sampler" || mode == "neonTune" ? 0.94 + 0.06 * punch : 1
      var tile = baseRect.insetBy(dx: baseRect.width * (1 - factor) / 2, dy: baseRect.height * (1 - factor) / 2)
      tile.origin.y += punch * w * 0.009
      let timeSample = event.destinationStartSample + min(max(0, sample - event.destinationStartSample), event.durationSamples - 1)
      let sourceTime = Self.sourceTime(assetId: event.assetId, sample: timeSample, events: [event], duration: provider.duration)
      pending.append(PendingCard(index: index, indexed: chosen, provider: provider, sourceTime: sourceTime,
        isPlaying: isPlaying, age: age, tile: tile, peaks: peaks, voices: live.count))
    }
    var fetchedImages = [CGImage?](repeating: nil, count: pending.count)
    try await withThrowingTaskGroup(of: (Int, CGImage).self) { group in
      for (slot, item) in pending.enumerated() {
        let provider = item.provider
        let sourceTime = item.sourceTime
        group.addTask {
          (slot, try await provider.image(at: sourceTime))
        }
      }
      for try await (slot, cgImage) in group {
        fetchedImages[slot] = cgImage
      }
    }
    // a flat pastel ground per mode, like the app (no dark stage)
    var canvas = CIImage(color: CIColor(cgColor: Self.performanceGround(mode))).cropped(to: bounds)
    var cards: [PerformanceCard] = []
    for (slot, item) in pending.enumerated() {
      guard let cgImage = fetchedImages[slot] else { continue }
      let event = item.indexed.event
      let tile = item.tile
      let isPlaying = item.isPlaying
      let sourceTime = item.sourceTime
      var image = CIImage(cgImage: cgImage)
      if let crop = prepared.cropsByAssetId[event.assetId] {
        image = image.cropped(to: CGRect(x: image.extent.minX + CGFloat(crop.x) * image.extent.width,
          y: image.extent.minY + CGFloat(1 - crop.y - crop.height) * image.extent.height,
          width: CGFloat(crop.width) * image.extent.width, height: CGFloat(crop.height) * image.extent.height))
      }
      if event.isMirrored && mode != "vinyl" {
        image = image.transformed(by: CGAffineTransform(a: -1, b: 0, c: 0, d: 1, tx: image.extent.midX * 2, ty: 0))
      }
      let scale = max(tile.width / image.extent.width, tile.height / image.extent.height)
      image = image.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
      image = image.transformed(by: CGAffineTransform(translationX: tile.midX - image.extent.midX, y: tile.midY - image.extent.midY))
      if mode == "vinyl" {
        // Rotation follows source time, so the disc also reverses on scratches.
        let angle = CGFloat(CMTimeGetSeconds(sourceTime) * 2.4)
        let rotate = CGAffineTransform(translationX: tile.midX, y: tile.midY)
          .rotated(by: angle).translatedBy(x: -tile.midX, y: -tile.midY)
        image = image.transformed(by: rotate)
      } else if mode == "neonTune" && isPlaying {
        image = image.clampedToExtent().applyingFilter("CITwirlDistortion", parameters: [
          "inputCenter": CIVector(x: tile.midX, y: tile.midY),
          "inputRadius": min(tile.width, tile.height) * 0.75,
          "inputAngle": sin(Double(sample) / 48000 * 4) * 0.24
        ]).applyingFilter("CIHueAdjust", parameters: ["inputAngle": Double(sample) / 48000 * 0.9])
      }
      image = image.cropped(to: tile)
      // waiting sounds go soft and pale, not dark
      if !isPlaying { image = image.applyingFilter("CIColorControls", parameters: ["inputSaturation": 0.45, "inputBrightness": 0.04, "inputContrast": 0.92]) }
      if mode == "vinyl" {
        let radius = min(tile.width, tile.height) / 2
        guard let mask = CIFilter(name: "CIRadialGradient", parameters: [
          "inputCenter": CIVector(x: tile.midX, y: tile.midY), "inputRadius0": radius - 1,
          "inputRadius1": radius, "inputColor0": CIColor.white, "inputColor1": CIColor.black
        ])?.outputImage else { throw VideoRenderError.writerFailed }
        canvas = image.applyingFilter("CIBlendWithMask", parameters: ["inputBackgroundImage": canvas, "inputMaskImage": mask]).cropped(to: bounds)
      } else { canvas = image.composited(over: canvas) }
      cards.append(PerformanceCard(event: event, playing: isPlaying, rect: tile, index: item.index, age: item.age, peaks: item.peaks, voices: item.voices))
    }
    context.render(canvas, to: buffer, bounds: bounds, colorSpace: CGColorSpace(name: CGColorSpace.itur_709))
    try drawPerformanceOverlay(cards, frame: frame, request: request, peaks: waveformPeaks,
      into: buffer, width: width, height: height)
    try drawCaptions(request.video.captions.filter { sample >= $0.destinationStartSample && sample < $0.destinationStartSample + $0.durationSamples }, into: buffer, width: width, height: height)
  }

  /// The calm ground each performance mode is drawn on.
  static func performanceGround(_ mode: String) -> CGColor {
    switch mode {
    case "mosaic": return CGColor(red: 0.98, green: 0.96, blue: 0.93, alpha: 1)
    case "vinyl": return CGColor(red: 0.94, green: 0.93, blue: 0.98, alpha: 1)
    case "sampler": return CGColor(red: 0.92, green: 0.97, blue: 0.95, alpha: 1)
    case "voiceLead": return CGColor(red: 0.93, green: 0.96, blue: 0.99, alpha: 1)
    case "neonTune": return CGColor(red: 0.99, green: 0.94, blue: 0.95, alpha: 1)
    case "loopStation": return CGColor(red: 0.99, green: 0.97, blue: 0.90, alpha: 1)
    case "window": return CGColor(red: 0.95, green: 0.95, blue: 0.97, alpha: 1)
    default: return CGColor(red: 0.976, green: 0.976, blue: 0.976, alpha: 1)
    }
  }

  /// The app's per-sound colours, in capture order.
  static let soundPalette: [CGColor] = [
    CGColor(red: 0.937, green: 0.443, blue: 0.424, alpha: 1),
    CGColor(red: 0.612, green: 0.518, blue: 0.941, alpha: 1),
    CGColor(red: 0.949, green: 0.663, blue: 0.231, alpha: 1),
    CGColor(red: 0.310, green: 0.682, blue: 0.549, alpha: 1),
    CGColor(red: 0.306, green: 0.592, blue: 0.878, alpha: 1),
    CGColor(red: 0.878, green: 0.443, blue: 0.706, alpha: 1),
  ]

  private func drawPerformanceOverlay(_ cards: [PerformanceCard], frame: Int,
    request: VideoRenderRequestPayload, peaks: [CGFloat], into buffer: CVPixelBuffer,
    width: Int, height: Int) throws {
    CVPixelBufferLockBaseAddress(buffer, [])
    defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
    guard let base = CVPixelBufferGetBaseAddress(buffer), let g = CGContext(data: base,
      width: width, height: height, bitsPerComponent: 8, bytesPerRow: CVPixelBufferGetBytesPerRow(buffer),
      space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue)
    else { throw VideoRenderError.writerFailed }
    let w = CGFloat(width), h = CGFloat(height), mode = request.arrangement.performanceMode
    let ink = CGColor(red: 0.2, green: 0.2, blue: 0.2, alpha: 1)
    let muted = CGColor(red: 0.54, green: 0.54, blue: 0.54, alpha: 1)
    let white = CGColor(gray: 1, alpha: 1)
    let ground = Self.performanceGround(mode)
    func line(_ string: String, _ size: CGFloat, _ color: CGColor) -> CTLine {
      let attrs: [NSAttributedString.Key: Any] = [
        NSAttributedString.Key(kCTFontAttributeName as String): CTFontCreateWithName("HiraginoSans-W6" as CFString, size, nil),
        NSAttributedString.Key(kCTForegroundColorAttributeName as String): color]
      return CTLineCreateWithAttributedString(NSAttributedString(string: string, attributes: attrs))
    }
    // A small rounded pill with text (and an optional colour dot).
    func pill(_ string: String, x: CGFloat, y: CGFloat, size: CGFloat, dot: CGColor? = nil,
      fill: CGColor = CGColor(gray: 1, alpha: 0.92), color: CGColor = CGColor(red: 0.2, green: 0.2, blue: 0.2, alpha: 1)) {
      let text = line(string, size, color)
      let textWidth = CGFloat(CTLineGetTypographicBounds(text, nil, nil, nil))
      let padX = size * 0.7, height = size * 1.75
      let dotSpace: CGFloat = dot == nil ? 0 : size * 0.85
      let rect = CGRect(x: x, y: y, width: textWidth + padX * 2 + dotSpace, height: height)
      g.setFillColor(fill)
      g.addPath(CGPath(roundedRect: rect, cornerWidth: height / 2, cornerHeight: height / 2, transform: nil))
      g.fillPath()
      if let dot {
        g.setFillColor(dot)
        g.fillEllipse(in: CGRect(x: x + padX * 0.8, y: y + height / 2 - size * 0.25, width: size * 0.5, height: size * 0.5))
      }
      g.textPosition = CGPoint(x: x + padX + dotSpace, y: y + height * 0.3)
      CTLineDraw(text, g)
    }

    for card in cards {
      let color = Self.soundPalette[card.index % Self.soundPalette.count], r = card.rect
      let border = w * 0.012
      if mode == "vinyl" {
        // a record: soft grooves, a coloured label and a white rim
        g.setStrokeColor(CGColor(gray: 1, alpha: 0.45))
        g.setLineWidth(w * 0.002)
        for k in [0.08, 0.15, 0.22] { g.strokeEllipse(in: r.insetBy(dx: r.width * k, dy: r.height * k)) }
        g.setFillColor(ground); g.fillEllipse(in: r.insetBy(dx: r.width * 0.34, dy: r.height * 0.34))
        g.setFillColor(color); g.fillEllipse(in: r.insetBy(dx: r.width * 0.38, dy: r.height * 0.38))
        g.setFillColor(ground); g.fillEllipse(in: r.insetBy(dx: r.width * 0.475, dy: r.height * 0.475))
        g.setStrokeColor(white); g.setLineWidth(border); g.strokeEllipse(in: r)
        if card.playing {
          g.setStrokeColor(color); g.setLineWidth(w * 0.006)
          g.strokeEllipse(in: r.insetBy(dx: -border * 1.3, dy: -border * 1.3))
        }
      } else {
        // a sticker: rounded corners cut from the ground, a white edge
        let radius = min(r.width, r.height) * 0.12
        let rounded = CGPath(roundedRect: r, cornerWidth: radius, cornerHeight: radius, transform: nil)
        g.saveGState()
        g.addRect(r.insetBy(dx: -1, dy: -1)); g.addPath(rounded)
        g.setFillColor(ground); g.fillPath(using: .evenOdd)
        g.restoreGState()
        g.addPath(rounded); g.setStrokeColor(white); g.setLineWidth(border); g.strokePath()
        if card.playing {
          let outer = r.insetBy(dx: -border * 1.4, dy: -border * 1.4)
          g.addPath(CGPath(roundedRect: outer, cornerWidth: radius + border * 1.4,
            cornerHeight: radius + border * 1.4, transform: nil))
          g.setStrokeColor(color); g.setLineWidth(w * 0.006); g.strokePath()
        }
      }
      // the sound's name as a small pill under it
      let title = request.video.clipNames[card.event.assetId] ?? "音 \(card.index + 1)"
      let part = card.event.partIndex ?? 0
      let name = String((part > 0 ? "\(title) ·\(part + 1)" : title).prefix(12))
      let labelSize = min(w * 0.024, max(w * 0.016, r.width * 0.075))
      g.saveGState()
      g.clip(to: CGRect(x: r.minX - w * 0.01, y: r.minY - labelSize * 2.6, width: r.width + w * 0.02, height: labelSize * 2.4))
      pill(name, x: r.minX, y: r.minY - labelSize * 2.4, size: labelSize, dot: color,
        color: card.playing ? ink : muted)
      g.restoreGState()
      if card.playing && (mode == "sampler" || mode == "neonTune" || mode == "loopStation") {
        let radius = min(r.width, r.height) * 0.44
        // Each pad follows its OWN post-fade rendered samples, not another voice in the mix.
        for k in 0..<40 {
          let a = Double(k) * Double.pi * 2 / 40
          let envelopeFrame = card.age / 1600 + k / 5 - 4
          let level = card.peaks.isEmpty ? CGFloat(0) : CGFloat(card.peaks[max(0, min(card.peaks.count - 1, envelopeFrame))])
          let length = w * 0.008 + min(1, level) * w * 0.032
          let x = CGFloat(cos(a)), y = CGFloat(sin(a))
          g.move(to: CGPoint(x: r.midX + x * radius, y: r.midY + y * radius))
          g.addLine(to: CGPoint(x: r.midX + x * (radius + length), y: r.midY + y * (radius + length)))
        }
        g.setStrokeColor(CGColor(gray: 1, alpha: 0.9)); g.setLineCap(.round)
        g.setLineWidth(w * 0.005); g.strokePath()
      }
      if card.voices > 1 {
        pill("×\(card.voices)", x: r.maxX - w * 0.1, y: r.maxY - w * 0.06, size: w * 0.022, fill: color, color: white)
      }
      if card.playing && card.event.isReversed {
        pill("巻き戻し", x: r.minX + w * 0.015, y: r.maxY - w * 0.06, size: w * 0.022)
      }
    }
    // the mode's name, small, top left (no big English titles)
    let title = ["mosaic": "どんどん増殖", "vinyl": "声レコード", "sampler": "サンプラー",
      "voiceLead": "メロディ＋会話", "neonTune": "虹色チューン", "loopStation": "ループ育成"][mode] ?? "オトグラシ"
    pill(title, x: w * 0.06, y: h * 0.905, size: w * 0.03, dot: Self.soundPalette[0])
    // the bar as sixteen quiet dots
    let beat = frame * 1600 / 22500
    let dot = w * 0.014, step = w * 0.034
    let left = (w - step * 15 - dot) / 2
    for index in 0..<16 {
      g.setFillColor(index == beat % 16
        ? Self.soundPalette[beat / 16 % Self.soundPalette.count]
        : CGColor(red: 0.2, green: 0.2, blue: 0.2, alpha: 0.14))
      g.fillEllipse(in: CGRect(x: left + CGFloat(index) * step, y: h * 0.06, width: dot, height: dot))
    }
    _ = peaks
  }

  static func targetRects(
    count: Int,
    layout: VideoLayoutPayload,
    width: CGFloat,
    height: CGFloat
  ) -> [CGRect] {
    guard count > 0 else { return [] }
    if count > 3 {
      let columns = 2
      let rows = (count + columns - 1) / columns
      return (0..<count).map { index in
        CGRect(x: CGFloat(index % columns) * width / CGFloat(columns),
          y: height - CGFloat(index / columns + 1) * height / CGFloat(rows),
          width: width / CGFloat(columns), height: height / CGFloat(rows))
      }
    }
    switch layout {
    case .buildUp:
      switch count {
      case 1:
        return [CGRect(x: 0, y: 0, width: width, height: height)]
      case 2:
        return [
          CGRect(x: 0, y: 0, width: width, height: height * 0.45),
          CGRect(x: 0, y: height * 0.45, width: width, height: height * 0.55),
        ]
      default:
        return [
          CGRect(x: 0, y: 0, width: width, height: height * 0.45),
          CGRect(x: 0, y: height * 0.45, width: width / 2, height: height * 0.55),
          CGRect(x: width / 2, y: height * 0.45, width: width / 2, height: height * 0.55),
        ]
      }
    case .stacked:
      let row = height / CGFloat(count)
      return (0..<count).map {
        CGRect(
          x: 0,
          y: height - CGFloat($0 + 1) * row,
          width: width,
          height: row
        )
      }
    case .sequentialFocus:
      return Array(repeating: CGRect(x: 0, y: 0, width: width, height: height), count: count)
    case .photoDump:
      let inset = width * 0.06
      let cardWidth = width * 0.74
      let cardHeight = height * 0.48
      return (0..<count).map { index in
        let top = height * (0.08 + CGFloat(index) * 0.17)
        return CGRect(
          x: inset + CGFloat(index) * width * 0.08,
          y: height - top - cardHeight,
          width: cardWidth,
          height: cardHeight
        )
      }
    }
  }

  /// A beat can change inside a continuous spoken phrase. Animate that beat
  /// without seeking the source video back to the start of the sentence.
  static func musicalAccentAge(event: SoundEventPayload, sample: Int) -> Int {
    let offset = max(0, sample - event.destinationStartSample)
    let onset = event.pitchSteps?.last(where: { $0.offsetSamples <= offset })?.offsetSamples ?? 0
    return offset - onset
  }

  static func buildUpTileCount(
    assetId: String,
    sample: Int,
    events: [SoundEventPayload]
  ) -> Int {
    let voices = events.filter {
      $0.assetId == assetId && sample >= $0.destinationStartSample &&
        sample < $0.destinationStartSample + $0.durationSamples
    }.count
    return max(1, min(4, voices))
  }

  static func tileRects(in target: CGRect, count: Int) -> [CGRect] {
    switch count {
    case 2:
      if target.width < target.height * 0.7 {
        return [
          CGRect(x: target.minX, y: target.minY, width: target.width, height: target.height / 2),
          CGRect(x: target.minX, y: target.midY, width: target.width, height: target.height / 2),
        ]
      }
      return [
        CGRect(x: target.minX, y: target.minY, width: target.width / 2, height: target.height),
        CGRect(x: target.midX, y: target.minY, width: target.width / 2, height: target.height),
      ]
    case 3, 4:
      return (0..<count).map { index in
        CGRect(
          x: target.minX + CGFloat(index % 2) * target.width / 2,
          y: target.minY + CGFloat(index / 2) * target.height / 2,
          width: target.width / 2,
          height: target.height / 2
        )
      }
    default:
      return [target]
    }
  }

  static func visibleAssetIds(
    scene: VideoSceneEventPayload,
    layout: VideoLayoutPayload
  ) -> [String] {
    guard layout == .sequentialFocus else { return scene.assetIds }
    if let primary = scene.primaryAssetId, scene.assetIds.contains(primary) {
      return [primary]
    }
    return Array(scene.assetIds.prefix(1))
  }

  static func sourceTime(
    assetId: String,
    sample: Int,
    events: [VideoEventPayload],
    duration: CMTime
  ) -> CMTime {
    let candidates = events.filter { $0.assetId == assetId }
      .sorted { $0.destinationStartSample < $1.destinationStartSample }
    let event = candidates.last(where: {
      sample >= $0.destinationStartSample &&
        sample < $0.destinationStartSample + $0.durationSamples
    }) ?? candidates.last(where: { $0.destinationStartSample <= sample }) ?? candidates.first
    guard let event else { return .zero }
    let eventDuration = max(1, event.durationSamples)
    let offset = min(eventDuration - 1, max(0, sample - event.destinationStartSample))
    let timescale = CMTimeScale(event.sourceVideoStartTime.denominator)
    let mappedOffset: Int
    if let sourceCount = event.sourceDurationSamples {
      mappedOffset = EverydayAudioDSP.sourceOffset(outputOffset: offset,
        sourceCount: sourceCount, reverse: event.isReversed)
    } else {
      // Legacy payloads retain their original once/hold timing.
      mappedOffset = offset
    }
    let sourceSample = event.sourceVideoStartTime.numerator + mappedOffset
    let requested = CMTime(value: CMTimeValue(sourceSample), timescale: timescale)
    guard duration.isNumeric, duration > .zero else { return .zero }
    let lastFrame = CMTimeMaximum(.zero, duration - CMTime(value: 1, timescale: 600))
    return CMTimeMinimum(lastFrame, CMTimeMaximum(.zero, requested))
  }

  private static func waveformPeaks(from url: URL) throws -> [CGFloat] {
    let file = try AVAudioFile(forReading: url)
    guard let buffer = AVAudioPCMBuffer(
      pcmFormat: file.processingFormat,
      frameCapacity: AVAudioFrameCount(min(file.length, 1_440_000))
    ) else { throw VideoRenderError.sourceReadFailed }
    try file.read(into: buffer, frameCount: buffer.frameCapacity)
    guard let samples = buffer.floatChannelData?[0] else {
      throw VideoRenderError.sourceReadFailed
    }
    var peaks = Array(repeating: CGFloat(0), count: max(1, (Int(buffer.frameLength) + 1599) / 1600))
    for sample in 0..<Int(buffer.frameLength) {
      let frame = sample / 1_600
      peaks[frame] = max(peaks[frame], CGFloat(abs(samples[sample])))
    }
    return peaks
  }

  private func drawCaptions(
    _ captions: [VideoCaptionPayload],
    into buffer: CVPixelBuffer,
    width: Int,
    height: Int
  ) throws {
    guard !captions.isEmpty else { return }
    CVPixelBufferLockBaseAddress(buffer, [])
    defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
    guard let base = CVPixelBufferGetBaseAddress(buffer),
      let graphics = CGContext(
        data: base,
        width: width,
        height: height,
        bitsPerComponent: 8,
        bytesPerRow: CVPixelBufferGetBytesPerRow(buffer),
        space: CGColorSpaceCreateDeviceRGB(),
        bitmapInfo: CGBitmapInfo.byteOrder32Little.rawValue
          | CGImageAlphaInfo.premultipliedFirst.rawValue
      )
    else { throw VideoRenderError.writerFailed }
    for caption in captions {
      let rect = Self.captionRect(for: caption, width: width, height: height)
      let attributes: [NSAttributedString.Key: Any] = [
        NSAttributedString.Key(kCTFontAttributeName as String): CTFontCreateWithName(
          "HiraginoSans-W6" as CFString,
          CGFloat(width) * 0.07,
          nil
        ),
        NSAttributedString.Key(kCTForegroundColorAttributeName as String): CGColor(
          red: 1,
          green: 1,
          blue: 1,
          alpha: 1
        ),
      ]
      let text = NSAttributedString(string: caption.text, attributes: attributes)
      let setter = CTFramesetterCreateWithAttributedString(text)
      let path = CGPath(rect: rect, transform: nil)
      graphics.saveGState()
      graphics.setShadow(
        offset: CGSize(width: 0, height: -CGFloat(width) * 0.004),
        blur: CGFloat(width) * 0.018,
        color: CGColor(red: 0.08, green: 0.06, blue: 0.08, alpha: 0.85)
      )
      CTFrameDraw(CTFramesetterCreateFrame(setter, CFRange(), path, nil), graphics)
      graphics.restoreGState()

      let accentX = min(CGFloat(width) * 0.88, rect.maxX + CGFloat(width) * 0.01)
      let accentY = rect.maxY - CGFloat(width) * 0.015
      graphics.setStrokeColor(CGColor(red: 0.73, green: 0.63, blue: 1, alpha: 1))
      graphics.setLineCap(.round)
      graphics.setLineWidth(CGFloat(width) * 0.009)
      graphics.move(to: CGPoint(x: accentX, y: accentY))
      graphics.addLine(to: CGPoint(x: accentX + CGFloat(width) * 0.018,
                                   y: accentY + CGFloat(width) * 0.045))
      graphics.move(to: CGPoint(x: accentX + CGFloat(width) * 0.04,
                                y: accentY - CGFloat(width) * 0.012))
      graphics.addLine(to: CGPoint(x: accentX + CGFloat(width) * 0.068,
                                   y: accentY + CGFloat(width) * 0.012))
      graphics.strokePath()
    }
  }

  static func captionRect(for caption: VideoCaptionPayload, width: Int, height: Int) -> CGRect {
    let canvasWidth = CGFloat(width)
    let canvasHeight = CGFloat(height)
    let estimatedTextWidth = CGFloat(caption.text.count) * canvasWidth * 0.0665
    let labelWidth = min(canvasWidth * 0.84, max(canvasWidth * 0.26, estimatedTextWidth))
    let labelHeight = canvasHeight * 0.18
    let marginX = canvasWidth * 0.08
    let centerX = min(
      max(CGFloat(caption.x) * canvasWidth, marginX + labelWidth / 2),
      canvasWidth - marginX - labelWidth / 2
    )
    let top = min(max(CGFloat(caption.y) * canvasHeight, canvasHeight * 0.08),
                  canvasHeight * 0.74)
    return CGRect(
      x: centerX - labelWidth / 2,
      y: canvasHeight - top - labelHeight,
      width: labelWidth,
      height: labelHeight
    )
  }

  static func namedActiveAssetIds(
    names: [String: String],
    events: [SoundEventPayload],
    sample: Int,
    visibleAssetIds: [String]
  ) -> [String] {
    visibleAssetIds.filter { id in
      names[id] != nil && events.contains { event in
        event.assetId == id && event.gain > 0 &&
          sample >= event.destinationStartSample &&
          sample < event.destinationStartSample + event.durationSamples
      }
    }
  }

  private func drawSoundNames(
    names: [String: String],
    events: [SoundEventPayload],
    sample: Int,
    visibleAssetIds: [String],
    targets: [CGRect],
    layout: VideoLayoutPayload,
    into buffer: CVPixelBuffer,
    width: Int,
    height: Int
  ) throws {
    let activeIds = Self.namedActiveAssetIds(
      names: names, events: events, sample: sample, visibleAssetIds: visibleAssetIds
    )
    guard !activeIds.isEmpty else { return }
    CVPixelBufferLockBaseAddress(buffer, [])
    defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
    guard let base = CVPixelBufferGetBaseAddress(buffer),
      let graphics = CGContext(
        data: base,
        width: width,
        height: height,
        bitsPerComponent: 8,
        bytesPerRow: CVPixelBufferGetBytesPerRow(buffer),
        space: CGColorSpaceCreateDeviceRGB(),
        bitmapInfo: CGBitmapInfo.byteOrder32Little.rawValue
          | CGImageAlphaInfo.premultipliedFirst.rawValue
      )
    else { throw VideoRenderError.writerFailed }

    let sticker = layout == .buildUp || layout == .photoDump
    for id in activeIds {
      guard let name = names[id], let index = visibleAssetIds.firstIndex(of: id),
        index < targets.count else { continue }
      let target = targets[index]
      let fontSize = max(12, min(CGFloat(width) * 0.055, target.width * 0.09))
      let padding = fontSize * 0.65
      let maxTextWidth = min(target.width * 0.78, CGFloat(width) * 0.78)
      let characterLimit = max(4, Int(maxTextWidth / fontSize) - 1)
      let displayed = name.count > characterLimit
        ? String(name.prefix(characterLimit - 1)) + "…" : name
      let font = CTFontCreateWithName("HiraginoSans-W6" as CFString, fontSize, nil)
      let foreground = sticker
        ? CGColor(red: 0.14, green: 0.10, blue: 0.15, alpha: 1)
        : CGColor(red: 1, green: 1, blue: 1, alpha: 1)
      let attributed = NSAttributedString(string: displayed, attributes: [
        NSAttributedString.Key(kCTFontAttributeName as String): font,
        NSAttributedString.Key(kCTForegroundColorAttributeName as String): foreground,
      ])
      let line = CTLineCreateWithAttributedString(attributed)
      let textWidth = min(maxTextWidth, CGFloat(CTLineGetTypographicBounds(line, nil, nil, nil)))
      let labelWidth = min(target.width * 0.9, textWidth + padding * 2)
      let labelHeight = fontSize * 1.8
      let inset = max(CGFloat(width) * 0.035, target.width * 0.055)
      let x = sticker ? target.minX + inset : target.midX - labelWidth / 2
      let y = min(
        max(target.minY + target.height * 0.08, CGFloat(height) * 0.10),
        min(target.maxY - labelHeight - inset, CGFloat(height) * 0.88 - labelHeight)
      )
      let rect = CGRect(x: x, y: y, width: labelWidth, height: labelHeight)
      graphics.saveGState()
      let background = sticker
        ? CGColor(red: 1, green: 0.97, blue: 0.93, alpha: 0.94)
        : CGColor(red: 0.07, green: 0.05, blue: 0.10, alpha: 0.78)
      graphics.setFillColor(background)
      graphics.addPath(CGPath(
        roundedRect: rect,
        cornerWidth: sticker ? labelHeight * 0.18 : labelHeight * 0.5,
        cornerHeight: sticker ? labelHeight * 0.18 : labelHeight * 0.5,
        transform: nil
      ))
      graphics.fillPath()
      graphics.setFillColor(sticker
        ? CGColor(red: 0.99, green: 0.42, blue: 0.43, alpha: 1)
        : CGColor(red: 0.75, green: 0.62, blue: 1, alpha: 1))
      graphics.fill(CGRect(x: rect.minX, y: rect.minY,
                           width: max(2, fontSize * 0.17), height: labelHeight))
      graphics.clip(to: rect.insetBy(dx: padding * 0.5, dy: 0))
      graphics.textPosition = CGPoint(
        x: rect.minX + padding,
        y: rect.minY + (labelHeight - fontSize) * 0.5
      )
      CTLineDraw(line, graphics)
      graphics.restoreGState()
    }
  }

  private func drawRhythmAccents(
    events: [SoundEventPayload],
    sample: Int,
    visibleAssetIds: [String],
    targets: [CGRect],
    waveformPeaks: [CGFloat],
    into buffer: CVPixelBuffer,
    width: Int,
    height: Int
  ) throws {
    let active = events.filter { event in
      let elapsed = sample - event.destinationStartSample
      return elapsed >= 0 && elapsed < 9_600 && visibleAssetIds.contains(event.assetId)
    }
    let waveformEvent = events.last { event in
      let elapsed = sample - event.destinationStartSample
      return elapsed >= 0 && elapsed < 28_800
    }
    guard !active.isEmpty || (waveformEvent != nil && !waveformPeaks.isEmpty)
    else { return }
    CVPixelBufferLockBaseAddress(buffer, [])
    defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
    guard let base = CVPixelBufferGetBaseAddress(buffer),
      let graphics = CGContext(
        data: base,
        width: width,
        height: height,
        bitsPerComponent: 8,
        bytesPerRow: CVPixelBufferGetBytesPerRow(buffer),
        space: CGColorSpaceCreateDeviceRGB(),
        bitmapInfo: CGBitmapInfo.byteOrder32Little.rawValue
          | CGImageAlphaInfo.premultipliedFirst.rawValue
      )
    else { throw VideoRenderError.writerFailed }

    graphics.setLineCap(.round)
    if let waveformEvent, !waveformPeaks.isEmpty {
      let fade = CGFloat(1 - Double(sample - waveformEvent.destinationStartSample) / 28_800)
      let centerY = CGFloat(height) * (visibleAssetIds.count > 1 ? 0.45 : 0.22)
      let step = CGFloat(width) * 0.88 / 48
      let currentFrame = sample / 1_600
      let path = CGMutablePath()
      for bar in 0..<48 {
        let frame = currentFrame + bar - 24
        let peak = waveformPeaks[max(0, min(waveformPeaks.count - 1, frame))]
        let barHeight = CGFloat(height) * (0.004 + 0.068 * min(CGFloat(1), peak).squareRoot())
        let x = CGFloat(width) * 0.06 + (CGFloat(bar) + 0.5) * step
        path.move(to: CGPoint(x: x, y: centerY - barHeight / 2))
        path.addLine(to: CGPoint(x: x, y: centerY + barHeight / 2))
      }
      graphics.setFillColor(CGColor(red: 0, green: 0, blue: 0, alpha: fade * 0.15))
      graphics.fill(CGRect(
        x: 0, y: centerY - CGFloat(height) * 0.055,
        width: CGFloat(width), height: CGFloat(height) * 0.11
      ))
      graphics.addPath(path)
      graphics.setStrokeColor(CGColor(red: 0.12, green: 0.09, blue: 0.08, alpha: fade * 0.55))
      graphics.setLineWidth(max(2, CGFloat(width) * 0.009))
      graphics.strokePath()
      graphics.addPath(path)
      graphics.setStrokeColor(CGColor(red: 0.98, green: 0.52, blue: 0.52, alpha: fade))
      graphics.setLineWidth(max(1, CGFloat(width) * 0.005))
      graphics.strokePath()
    }
    for event in active {
      guard let index = visibleAssetIds.firstIndex(of: event.assetId) else { continue }
      let target = targets[index]
      let size = min(target.width, target.height)
      let center = CGPoint(x: target.maxX - size * 0.18, y: target.midY)
      let alpha = CGFloat(1 - Double(sample - event.destinationStartSample) / 9_600)
      let tint = index.isMultiple(of: 2)
        ? CGColor(red: 0.94, green: 0.36, blue: 0.34, alpha: alpha)
        : CGColor(red: 0.72, green: 0.55, blue: 0.98, alpha: alpha)
      for angle in [-0.6, 0.0, 0.6] {
        let dx = CGFloat(cos(angle))
        let dy = CGFloat(sin(angle))
        let start = CGPoint(
          x: center.x + dx * size * 0.04,
          y: center.y + dy * size * 0.04
        )
        let end = CGPoint(
          x: center.x + dx * size * 0.11,
          y: center.y + dy * size * 0.11
        )
        graphics.move(to: start)
        graphics.addLine(to: end)
        graphics.setStrokeColor(CGColor(red: 1, green: 1, blue: 1, alpha: alpha))
        graphics.setLineWidth(size * 0.019)
        graphics.strokePath()
        graphics.move(to: start)
        graphics.addLine(to: end)
        graphics.setStrokeColor(tint)
        graphics.setLineWidth(size * 0.011)
        graphics.strokePath()
      }
    }
  }

  private func appendAudio(
    _ url: URL,
    to input: AVAssetWriterInput,
    videoInput: AVAssetWriterInput,
    writer: AVAssetWriter,
    cancellation: CancellationToken,
    progress: VideoWriterProgress
  ) async throws {
    let asset = AVURLAsset(url: url)
    guard let track = try await asset.loadTracks(withMediaType: .audio).first else {
      throw VideoRenderError.sourceReadFailed
    }
    let reader = try AVAssetReader(asset: asset)
    let output = AVAssetReaderTrackOutput(track: track, outputSettings: nil)
    guard reader.canAdd(output) else { throw VideoRenderError.sourceReadFailed }
    reader.add(output)
    guard reader.startReading() else { throw VideoRenderError.sourceReadFailed }
    var sampleIndex = 0
    while let sample = output.copyNextSampleBuffer() {
      try checkCancellation(cancellation)
      try await waitUntilReady(
        input,
        role: "audio",
        index: sampleIndex,
        videoInput: videoInput,
        audioInput: input,
        writer: writer,
        cancellation: cancellation,
        progress: progress
      )
      guard input.append(sample) else {
        videoRenderDiagnostic(
          "VIDEO_STAGE append_failed role=audio index=\(sampleIndex) \(writerDiagnosticState(writer, videoInput: videoInput, audioInput: input))"
        )
        throw VideoRenderError.writerFailed
      }
      progress.markProgress()
      if sampleIndex == 0 || sampleIndex % 100 == 0 {
        videoRenderDiagnostic(
          "VIDEO_STAGE audio_sample index=\(sampleIndex) pts=\(CMSampleBufferGetPresentationTimeStamp(sample))"
        )
      }
      if sampleIndex == 0 {
        videoRenderDiagnostic(
          "VIDEO_STAGE first_audio_append \(writerDiagnosticState(writer, videoInput: videoInput, audioInput: input))"
        )
      }
      sampleIndex += 1
    }
    videoRenderDiagnostic(
      "VIDEO_STAGE audio_eof samples=\(sampleIndex) readerStatus=\(reader.status.rawValue) readerError=\(String(reflecting: reader.error)) \(writerDiagnosticState(writer, videoInput: videoInput, audioInput: input))"
    )
    guard reader.status == .completed else { throw VideoRenderError.sourceReadFailed }
  }

  private func waitUntilReady(
    _ input: AVAssetWriterInput,
    role: String,
    index: Int,
    videoInput: AVAssetWriterInput,
    audioInput: AVAssetWriterInput,
    writer: AVAssetWriter,
    cancellation: CancellationToken,
    progress: VideoWriterProgress
  ) async throws {
    while !input.isReadyForMoreMediaData {
      try checkCancellation(cancellation)
      guard writer.status == .writing else {
        videoRenderDiagnostic(
          "VIDEO_STAGE readiness_failed role=\(role) index=\(index) reason=writer_status \(writerDiagnosticState(writer, videoInput: videoInput, audioInput: audioInput))"
        )
        throw VideoRenderError.writerFailed
      }
      guard !progress.hasStalled else {
        videoRenderDiagnostic(
          "VIDEO_STAGE readiness_failed role=\(role) index=\(index) reason=no_progress \(writerDiagnosticState(writer, videoInput: videoInput, audioInput: audioInput))"
        )
        throw VideoRenderError.writerFailed
      }
      try await Task.sleep(nanoseconds: 2_000_000)
    }
  }

  private func writerDiagnosticState(
    _ writer: AVAssetWriter,
    videoInput: AVAssetWriterInput,
    audioInput: AVAssetWriterInput
  ) -> String {
    let reflectedError = String(reflecting: writer.error.map { $0 as NSError })
    return "writerStatus=\(writer.status.rawValue) writerError=\(reflectedError) videoReady=\(videoInput.isReadyForMoreMediaData) audioReady=\(audioInput.isReadyForMoreMediaData)"
  }

  private func checkCancellation(_ token: CancellationToken) throws {
    if token.isCancelled || Task.isCancelled { throw VideoRenderError.cancelled }
  }
}

final class VideoWriterProgress: @unchecked Sendable {
  static let watchdogNanoseconds: UInt64 = 30_000_000_000

  private let lock = NSLock()
  private let now: () -> UInt64
  private var lastProgress: UInt64

  init(now: @escaping () -> UInt64 = { DispatchTime.now().uptimeNanoseconds }) {
    self.now = now
    lastProgress = now()
  }

  var hasStalled: Bool {
    lock.lock()
    defer { lock.unlock() }
    return now() &- lastProgress >= Self.watchdogNanoseconds
  }

  func markProgress() {
    lock.lock()
    lastProgress = now()
    lock.unlock()
  }
}

final class VideoWriterWatchdog: @unchecked Sendable {
  private let onStall: () -> Void
  private var didFire = false
  private let lock = NSLock()
  let progress: VideoWriterProgress

  init(progress: VideoWriterProgress, onStall: @escaping () -> Void) {
    self.progress = progress
    self.onStall = onStall
  }

  convenience init(_ onStall: @escaping () -> Void) {
    self.init(progress: VideoWriterProgress(), onStall: onStall)
  }

  var didStall: Bool {
    lock.lock()
    defer { lock.unlock() }
    return didFire
  }

  @discardableResult
  func check() -> Bool {
    lock.lock()
    if didFire {
      lock.unlock()
      return true
    }
    lock.unlock()
    guard progress.hasStalled else { return false }
    lock.lock()
    if didFire {
      lock.unlock()
      return true
    }
    didFire = true
    lock.unlock()
    onStall()
    return true
  }
}

private actor SourceProvider {
  nonisolated let generator: AVAssetImageGenerator
  nonisolated let duration: CMTime
  nonisolated let timestamps: [CMTime]
  nonisolated let sourceRanges: [CMTimeRange]

  private var cachedImages: [Int: CGImage] = [:]
  private var recentFrames: [Int] = []
  private var cachedBytes = 0
  private let maximumCachedFrames = 48
  private let maximumCachedBytes = 96 * 1024 * 1024
  private let prefetchBatchSize = 10

  init(
    generator: AVAssetImageGenerator,
    duration: CMTime,
    timestamps: [CMTime],
    sourceRanges: [CMTimeRange]
  ) {
    self.generator = generator
    self.duration = duration
    self.timestamps = timestamps
    self.sourceRanges = sourceRanges
  }

  nonisolated func cancelImageGeneration() {
    generator.cancelAllCGImageGeneration()
  }

  func image(at time: CMTime) async throws -> CGImage {
    let index = heldFrameIndex(at: time)
    if let image = cachedImages[index] {
      touch(index)
      return image
    }
    // Decode a small forward batch in one AVAssetImageGenerator pass so sequential playback
    // avoids repeated random-seek keyframe decodes while preserving forceSDR and track transform.
    var batchIndices: [Int] = [index]
    let upper = min(timestamps.count, index + prefetchBatchSize)
    if index + 1 < upper {
      for next in (index + 1)..<upper where cachedImages[next] == nil {
        batchIndices.append(next)
      }
    }
    if batchIndices.count == 1 {
      let generated: (image: CGImage, actualTime: CMTime)
      do {
        generated = try await generator.image(at: timestamps[index])
      } catch {
        let nsError = error as NSError
        videoRenderDiagnostic(
          "VIDEO_STAGE generator_error reflected=\(String(reflecting: error)) domain=\(nsError.domain) code=\(nsError.code)"
        )
        throw error
      }
      store(generated.image, for: index)
      return generated.image
    }

    let requestedTimes = batchIndices.map { NSValue(time: timestamps[$0]) }
    let batchResults: [(index: Int, image: CGImage?, error: Error?)] = await withCheckedContinuation { continuation in
      let lock = NSLock()
      var remaining = requestedTimes.count
      var collected: [(index: Int, image: CGImage?, error: Error?)] = []
      collected.reserveCapacity(requestedTimes.count)
      generator.generateCGImagesAsynchronously(forTimes: requestedTimes) { requestedTime, cgImage, _, result, error in
        let matchedIndex = batchIndices.first { CMTimeCompare(self.timestamps[$0], requestedTime) == 0 }
        lock.lock()
        if let matchedIndex {
          switch result {
          case .succeeded:
            collected.append((matchedIndex, cgImage, nil))
          case .failed, .cancelled:
            collected.append((matchedIndex, nil, error ?? VideoRenderError.cancelled))
          @unknown default:
            collected.append((matchedIndex, nil, error ?? VideoRenderError.sourceReadFailed))
          }
        }
        remaining -= 1
        let done = remaining == 0
        lock.unlock()
        if done {
          continuation.resume(returning: collected)
        }
      }
    }
    var requestedImage: CGImage?
    var requestedError: Error?
    for item in batchResults {
      if let cgImage = item.image {
        store(cgImage, for: item.index)
        if item.index == index {
          requestedImage = cgImage
        }
      } else if item.index == index {
        requestedError = item.error
      }
    }
    if let requestedImage {
      return requestedImage
    }
    if let cached = cachedImages[index] {
      touch(index)
      return cached
    }
    if let requestedError {
      let nsError = requestedError as NSError
      videoRenderDiagnostic(
        "VIDEO_STAGE generator_error reflected=\(String(reflecting: requestedError)) domain=\(nsError.domain) code=\(nsError.code)"
      )
      throw requestedError
    }
    // Fallback to single-frame generation if the batch sequence finished without delivering the target.
    let generated = try await generator.image(at: timestamps[index])
    store(generated.image, for: index)
    return generated.image
  }

  private func touch(_ index: Int) {
    if let pos = recentFrames.firstIndex(of: index) {
      recentFrames.remove(at: pos)
    }
    recentFrames.append(index)
  }

  private func store(_ image: CGImage, for index: Int) {
    let cost = image.bytesPerRow * image.height
    if let existing = cachedImages[index] {
      cachedBytes -= existing.bytesPerRow * existing.height
      if let pos = recentFrames.firstIndex(of: index) {
        recentFrames.remove(at: pos)
      }
    }
    while !recentFrames.isEmpty && (recentFrames.count >= maximumCachedFrames || cachedBytes + cost > maximumCachedBytes) {
      let oldest = recentFrames.removeFirst()
      if let evicted = cachedImages.removeValue(forKey: oldest) {
        cachedBytes -= evicted.bytesPerRow * evicted.height
      }
    }
    if cost <= maximumCachedBytes {
      cachedImages[index] = image
      recentFrames.append(index)
      cachedBytes += cost
    }
  }

  private func heldFrameIndex(at time: CMTime) -> Int {
    var lower = 0
    var upper = timestamps.count
    while lower < upper {
      let middle = (lower + upper) / 2
      if CMTimeCompare(timestamps[middle], time) <= 0 {
        lower = middle + 1
      } else {
        upper = middle
      }
    }
    return max(0, lower - 1)
  }
}

// MARK: - MAD video director

/// One sound of a MAD arrangement as the picture sees it.
struct MadVideoEvent {
  let index: Int
  let assetId: String
  let clip: Int
  let start: Int
  let end: Int
  let role: String
  let pitched: Bool
  let sourceStart: Int
  let sourceSpan: Int
  let reverse: Bool
  let rate: Double?
  let glide: Double?
  let scratch: Double?
  let scratchPeriod: Int?
  let peaks: [Float]
  let peakMax: Float
  /// A stretched syllable: the picture reads its clip at the same pace.
  var stretch: Double? = nil

  func active(_ sample: Int) -> Bool { sample >= start && sample < end }

  /// The same sound read `samples` further into its clip: stacked stills of
  /// one repeated sound step through it frame by frame instead of repeating.
  func advanced(_ samples: Int) -> MadVideoEvent {
    MadVideoEvent(index: index, assetId: assetId, clip: clip, start: start, end: end, role: role,
      pitched: pitched, sourceStart: sourceStart + samples, sourceSpan: sourceSpan, reverse: reverse,
      rate: rate, glide: glide, scratch: scratch, scratchPeriod: scratchPeriod, peaks: peaks,
      peakMax: peakMax, stretch: stretch)
  }

  /// Loudness of this event alone at `sample`, 0...1 of its own peak.
  func level(_ sample: Int) -> Float {
    let i = (sample - start) / 1_600
    guard i >= 0, i < peaks.count, peakMax > 0 else { return 0 }
    return peaks[i] / peakMax
  }

  /// The source time shown at output `sample`: the same positions the sound
  /// reads, so a scratch rocks the face and a finished sound holds its frame.
  func sourceSample(_ sample: Int) -> Int {
    let offset = min(max(0, sample - start), max(0, end - start - 1))
    var position: Double
    if rate != nil || glide != nil || scratch != nil {
      position = SoundEventPayload.motionPosition(at: offset, count: max(1, end - start), rate: rate,
        glide: glide, scratch: scratch, scratchPeriod: scratchPeriod)
      if reverse { position = Double(sourceSpan - 1) - position }
    } else {
      let read = stretch.map { Int(Double(offset) * $0) } ?? offset
      position = Double(EverydayAudioDSP.sourceOffset(outputOffset: read,
        sourceCount: max(1, sourceSpan), reverse: reverse))
    }
    return sourceStart + min(max(0, Int(position)), max(0, sourceSpan - 1))
  }
}

struct MadMask {
  let image: CIImage
  let box: CGRect
  let rowsFilled: Double
  let coverage: Double
}

enum MadShot: String {
  case full, flip, stutter, mirror, burst, pile, cutout, sticker
}

/// Chooses a shot per bar along the song's energy, draws it with the sounding
/// clips only, and adds the moments (a strip of stills for repeats, opening
/// and ending cards, the picture side of master effects).
final class MadDirector {
  private let renderContext: VideoRenderContext
  /// PIL multiplies output-encoded RGB. Use Core Image's color matching to the
  /// writer's actual BT.709 profile around that operation; its ICC transfer
  /// curve is not the simple textbook BT.709 power law.
  private static let videoColorSpace = CGColorSpace(name: CGColorSpace.itur_709)!
  private static let encodedBrightnessKernel: CIColorKernel = {
    guard let kernel = CIColorKernel(source: """
    kernel vec4 encodedBrightness(__sample pixel, float factor, float desaturate, float whiteMix) {
      vec4 straight = unpremultiply(pixel);
      vec3 encoded = clamp(straight.rgb, 0.0, 1.0);
      float grey = dot(encoded, vec3(0.299, 0.587, 0.114));
      encoded = mix(encoded, vec3(grey), desaturate);
      encoded = clamp(encoded * factor, 0.0, 1.0);
      encoded = mix(encoded, vec3(1.0), whiteMix);
      return premultiply(vec4(encoded, straight.a));
    }
    """) else { fatalError("MAD encoded brightness kernel failed to compile") }
    return kernel
  }()

  static let backdrops: [(CGFloat, CGFloat, CGFloat)] = [
    (0.97, 0.75, 0.80), (0.77, 0.89, 0.95), (0.94, 0.91, 0.80), (0.80, 0.93, 0.84),
  ]
  static let colors: [CGColor] = [
    CGColor(red: 0.94, green: 0.44, blue: 0.42, alpha: 1),
    CGColor(red: 0.61, green: 0.52, blue: 0.94, alpha: 1),
    CGColor(red: 0.95, green: 0.66, blue: 0.23, alpha: 1),
    CGColor(red: 0.35, green: 0.71, blue: 0.59, alpha: 1),
    CGColor(red: 0.34, green: 0.63, blue: 0.90, alpha: 1),
    CGColor(red: 0.90, green: 0.47, blue: 0.75, alpha: 1),
  ]
  static let beat = 22_500
  static let bar = 90_000

  let events: [MadVideoEvent]
  /// Quiet plays behind the melody: shown as a corner sticker, never as the
  /// main picture.
  let backing: [MadVideoEvent]
  let assetIds: [String]
  let names: [String]
  let total: Int
  let seed: Int
  let title: String
  let effects: [MasterEffectPayload]
  let plan: [(shot: MadShot, start: Int, end: Int, energy: String)]
  let runs: [[MadVideoEvent]]
  let heard: [Int]
  private var masks: [String: MadMask?] = [:]
  private var maskOrder: [String] = []
  private var subjects: [Int: Bool] = [:]
  private var figures: [Int: Bool] = [:]
  /// Whose everyday this is, for the cover.
  let owner: String
  /// The introductions play as a feed of posts until here; the song proper
  /// opens on `opener`, the last clip introduced, lifted out as a sticker.
  let introEnd: Int
  let posts: [(event: MadVideoEvent, start: Int)]
  let opener: MadVideoEvent?
  private var heldLead: (event: MadVideoEvent, since: Int)?
  private var heldSteps: [String: (value: Int, since: Int)] = [:]

  /// A full-frame picture, zoom step or flip never changes again sooner.
  static let hold = 14_400
  /// Stacked stills of one sound each read this much further into the clip.
  static let frameStep = 4_800
  /// How long before the downbeat the last post starts to lift off.
  static let liftIn = 19_200

  init(request: VideoRenderRequestPayload, peaks: [[Float]], context: VideoRenderContext = VideoRenderContext()) {
    renderContext = context
    let arrangement = request.arrangement
    assetIds = arrangement.sourceAssetIds
    names = assetIds.enumerated().map { request.video.clipNames[$1] ?? "音\($0 + 1)" }
    total = arrangement.totalSamples
    seed = arrangement.seed
    title = arrangement.songTitle ?? "なんでもない日の音"
    effects = arrangement.masterEffects
    var built: [MadVideoEvent] = []
    for (index, event) in arrangement.events.enumerated() {
      let eventPeaks = index < peaks.count ? peaks[index] : []
      built.append(MadVideoEvent(index: index, assetId: event.assetId,
        clip: arrangement.sourceAssetIds.firstIndex(of: event.assetId) ?? 0,
        start: event.destinationStartSample, end: event.destinationStartSample + event.durationSamples,
        role: event.role ?? Self.inferredRole(event),
        pitched: event.targetMidiNote != nil || !(event.pitchSteps ?? []).isEmpty,
        sourceStart: event.sourceStartSample, sourceSpan: event.effectiveSourceDurationSamples,
        reverse: event.isReversed, rate: event.rate, glide: event.glide, scratch: event.scratch,
        scratchPeriod: event.scratchPeriod, peaks: eventPeaks, peakMax: eventPeaks.max() ?? 0,
        stretch: event.stretch))
    }
    events = built.filter { $0.role != "backing" }
    backing = built.filter { $0.role == "backing" }
    owner = request.video.ownerName ?? "わたし"
    let intro = (arrangement.totalSamples > 960_000 ? 2 : 1) * Self.bar
    introEnd = intro
    let feed = Self.feedPosts(built.filter { $0.role != "backing" }, introEnd: intro)
    posts = feed
    opener = feed.last.flatMap { last in
      built.first { $0.clip == last.event.clip && $0.role == "phrase" && abs($0.start - intro) < 1_600 }
    }
    heard = Array(Set(built.map(\.clip))).sorted()
    runs = Self.repeatRuns(events)
    plan = Self.planShots(total: arrangement.totalSamples, seed: arrangement.seed,
      sections: arrangement.sections, soloBars: Set(backing.map { $0.start / Self.bar }))
  }

  // MARK: plan

  /// A repeat strip stays up a beat after its last hit starts, not until a
  /// long sound finishes, so a held phrase never leaves frozen stills behind.
  static func runUntil(_ run: [MadVideoEvent]) -> Int {
    guard let last = run.last else { return 0 }
    return min(last.end, last.start + beat) + 14_400
  }

  /// Arrangements made without MAD roles (原声を楽しむ): a tuned sound is a
  /// melody, a rhythmic cut a chop, anything else a spoken phrase, so the
  /// picture treats them as it treats a MAD.
  static func inferredRole(_ event: SoundEventPayload) -> String {
    if event.targetMidiNote != nil || !(event.pitchSteps ?? []).isEmpty || event.treatment == "tuned" {
      return "melody"
    }
    return event.treatment == "rhythm" ? "chop" : "phrase"
  }

  static func repeatRuns(_ events: [MadVideoEvent]) -> [[MadVideoEvent]] {
    // a delay throw's echoes fade out behind a line; they are not a sound repeated
    let repeatable: Set<String> = ["chop", "fx", "phrase"]
    var runs: [[MadVideoEvent]] = []
    var open: [String: Int] = [:]
    for e in events.sorted(by: { $0.start < $1.start })
    where repeatable.contains(e.role) && !e.pitched {
      let key = "\(e.clip)#\(e.sourceStart)"
      if let r = open[key], let last = runs[r].last, e.start - last.start <= beat * 3 / 4 {
        runs[r].append(e)
      } else {
        open[key] = runs.count
        runs.append([e])
      }
    }
    return runs.filter { $0.count >= 2 }
  }

  /// Shots that show one picture over the whole frame; a backing sticker
  /// only ever sits on one of these.
  static let solo: [MadShot] = [.full, .flip, .stutter]

  static func planShots(total: Int, seed: Int, sections: [SongSectionPayload], soloBars: Set<Int> = [])
    -> [(shot: MadShot, start: Int, end: Int, energy: String)]
  {
    var rng = SeededRandom(seed: UInt64(bitPattern: Int64(seed)) &+ 0x9E37)
    let pools: [String: [MadShot]] = [
      "calm": [.full, .flip, .sticker, .cutout],
      "mid": [.mirror, .stutter, .pile, .flip, .cutout, .sticker],
      "high": [.burst, .mirror, .stutter, .burst],
    ]
    let bleed: Set<MadShot> = [.full, .flip, .stutter, .mirror, .burst]
    let bars = total / bar
    var plan: [(shot: MadShot, start: Int, end: Int, energy: String)] = []
    var used: Set<MadShot> = []
    var last: MadShot?
    var b = 0
    while b < bars {
      let p = Double(b) / Double(bars)
      var energy = p < 0.25 ? "calm" : p < 0.6 ? "mid" : "high"
      if b == bars - 1 { energy = "high" }
      for section in sections where section.fromBar <= b && b < section.toBar {
        energy = section.energy
      }
      var choices = (pools[energy] ?? [.full]).filter {
        $0 != last && !($0 == .pile && (b + 2 > bars - 1 || soloBars.contains(b + 1)))
      }
      if soloBars.contains(b) { choices = solo.filter { $0 != last } }
      if b == 0 { choices = choices.filter { bleed.contains($0) } }
      if choices.isEmpty { choices = [.full] }
      let fresh = choices.filter { !used.contains($0) }
      let pool = fresh.isEmpty ? choices : fresh
      let shot = pool[rng.next(pool.count)]
      used.insert(shot)
      let span = shot == .pile ? 2 : 1
      plan.append((shot, b * bar, min(bars, b + span) * bar, energy))
      b += span
      last = shot
    }
    if !plan.contains(where: { $0.shot == .burst }), let tail = plan.last, !soloBars.contains(tail.start / bar) {
      plan[plan.count - 1] = (.burst, tail.start, tail.end, tail.energy)
    }
    return plan
  }

  // MARK: picking what to show

  func voices(_ s: Int) -> [MadVideoEvent] {
    events.filter { $0.active(s) }.sorted { ($0.start, $0.index) < ($1.start, $1.index) }
  }

  func lastOnset(_ s: Int, _ where_: (MadVideoEvent) -> Bool = { _ in true }) -> MadVideoEvent? {
    var best: MadVideoEvent?
    for e in events where e.start <= s && where_(e) {
      if best == nil || e.start >= best!.start { best = e }
    }
    return best
  }

  /// Effects lead, then a spoken phrase, then the melody (held through its
  /// small gaps for up to a beat), then bass, then whatever sounds.
  func lead(_ s: Int) -> MadVideoEvent {
    let live = voices(s)
    if let fx = live.last(where: { $0.role == "fx" }) { return fx }
    if let p = live.last(where: { $0.role == "phrase" }) { return p }
    if let m = live.last(where: { $0.role == "melody" }) { return m }
    if let held = lastOnset(s, { $0.role == "melody" || $0.role == "phrase" }), s - held.end < Self.beat {
      return held
    }
    if let b = live.last(where: { $0.role == "bass" }) { return b }
    if let any = live.last { return any }
    return lastOnset(s) ?? events.first!
  }

  // MARK: drawing

  func draw(frame: Int, width: Int, height: Int, into buffer: CVPixelBuffer, context: VideoRenderContext,
            image: (MadVideoEvent, Int) async throws -> CIImage) async throws {
    let W = CGFloat(width), H = CGFloat(height)
    var s = frame * 1_600
    // a tape stop slows the picture with the sound
    for fx in effects where fx.type == "tapestop" && s >= fx.startSample && s < fx.startSample + fx.durationSamples {
      let u = Double(s - fx.startSample) / Double(fx.durationSamples)
      s = fx.startSample + Int(Double(fx.durationSamples) * (u - u * u / 2))
    }
    let current = plan.first(where: { $0.start <= s && s < $0.end }) ?? plan[plan.count - 1]
    let canvasRect = CGRect(x: 0, y: 0, width: W, height: H)
    var canvas: CIImage
    var overlays: [(CGContext) -> Void] = []
    var sceneFlash = true
    let longRun = runs.contains { $0.count >= 4 && $0[0].start <= s && s < Self.runUntil($0) }
    if !posts.isEmpty && s < introEnd {
      sceneFlash = false
      canvas = try await feedFrame(s, W: W, H: H, image: image, overlays: &overlays)
    } else if !posts.isEmpty && opener != nil && s < introEnd + Self.bar {
      sceneFlash = false
      // the sticker holds the first bar of the song instead of a board of drum hits
      canvas = try await stickerMoment(s, W: W, H: H, image: image)
    } else if let rewinding = reversing(s) {
      sceneFlash = false
      // the swell is what you hear, so its tape rewind is the ground under the scene
      canvas = try await rewind(rewinding, s, W: W, H: H, image: image, overlays: &overlays)
      if longRun { canvas = try await strip(s, over: canvas, dim: false, W: W, H: H, image: image) }
    } else if longRun && (current.shot == .cutout || current.shot == .sticker) {
      canvas = CIImage(color: backdrop()).cropped(to: canvasRect)
      canvas = try await strip(s, over: canvas, dim: false, W: W, H: H, image: image)
    } else {
      switch current.shot {
      case .full, .flip, .stutter:
        canvas = try await single(s, shot: current.shot, segmentStart: current.start, W: W, H: H,
          image: image, overlays: &overlays)
      case .mirror:
        canvas = try await mirror(s, W: W, H: H, image: image, overlays: &overlays)
      case .burst:
        canvas = try await burst(s, segmentStart: current.start, W: W, H: H, image: image, overlays: &overlays)
      case .pile:
        canvas = try await pile(s, segment: (current.start, current.end), W: W, H: H, image: image, overlays: &overlays)
      case .cutout:
        canvas = try await cutoutShot(s, W: W, H: H, image: image, overlays: &overlays)
      case .sticker:
        canvas = try await sticker(s, W: W, H: H, image: image, overlays: &overlays)
      }
      if current.shot != .cutout && current.shot != .sticker {
        canvas = try await strip(s, over: canvas, dim: true, W: W, H: H, image: image)
      }
      if Self.solo.contains(current.shot) && !longRun {
        canvas = try await backingStickers(s, over: canvas, W: W, H: H, image: image, overlays: &overlays)
      }
    }
    // The lab flashes at the start of every non-calm scene it actually draws.
    if sceneFlash, current.energy != "calm", current.start > 0, s - current.start < 2_880 {
      let a = 0.6 * (1 - Double(s - current.start) / 2_880)
      canvas = Self.encodedBrightness(canvas, factor: 1, whiteMix: CGFloat(a))
    }
    canvas = pictureEffects(canvas, sample: frame * 1_600, W: W, H: H)
    let t = Double(frame) / 30
    let ending = Double(total) / 48_000 - 1.3
    if t >= ending {
      canvas = try await endCard(canvas, t: t - ending, W: W, H: H, image: image)
      overlays = [{ g in self.endText(g, t: t - ending, W: W, H: H) }]
    }
    context.render(canvas.cropped(to: canvasRect), to: buffer, bounds: canvasRect,
      colorSpace: CGColorSpace(name: CGColorSpace.itur_709))
    CVPixelBufferLockBaseAddress(buffer, [])
    defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
    guard let base = CVPixelBufferGetBaseAddress(buffer),
      let g = CGContext(data: base, width: width, height: height, bitsPerComponent: 8,
        bytesPerRow: CVPixelBufferGetBytesPerRow(buffer), space: CGColorSpaceCreateDeviceRGB(),
        bitmapInfo: CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue)
    else { throw VideoRenderError.writerFailed }
    for overlay in overlays { overlay(g) }
    if t < 1.6 && posts.isEmpty { openingText(g, t: t, W: W, H: H) }
  }

  private func backdrop() -> CIColor {
    let c = Self.backdrops[abs(seed) % Self.backdrops.count]
    return CIColor(red: c.0, green: c.1, blue: c.2)
  }

  /// Top-left rect to Core Image coordinates.
  private func ci(_ r: CGRect, _ H: CGFloat) -> CGRect {
    CGRect(x: r.minX, y: H - r.maxY, width: r.width, height: r.height)
  }

  /// Fill `rect` (top-left coordinates) with the picture, faces kept high.
  private func cover(_ picture: CIImage, _ rect: CGRect, H: CGFloat, zoom: CGFloat = 1,
                     mirror: Bool = false, flip: Bool = false, dx: CGFloat = 0) -> CIImage {
    let target = ci(rect, H)
    let e = picture.extent
    guard e.width > 0, e.height > 0 else { return CIImage.empty() }
    let scale = max(target.width / e.width, target.height / e.height) * max(1, zoom)
    let shown = CGSize(width: target.width / scale, height: target.height / scale)
    let cx = min(max(e.midX + dx * e.width, e.minX + shown.width / 2), e.maxX - shown.width / 2)
    let focusFromTop: CGFloat = 0.42
    let cy = min(max(e.maxY - e.height * focusFromTop, e.minY + shown.height / 2), e.maxY - shown.height / 2)
    var t = CGAffineTransform(translationX: -cx, y: -cy)
      .concatenating(CGAffineTransform(scaleX: scale * (mirror ? -1 : 1), y: scale * (flip ? -1 : 1)))
      .concatenating(CGAffineTransform(translationX: target.midX, y: target.midY))
    if picture.extent.isInfinite { t = .identity }
    return picture.transformed(by: t).cropped(to: target)
  }

  private func dimmed(_ image: CIImage, soft: Bool) -> CIImage {
    Self.encodedBrightness(image, factor: soft ? 0.75 : 0.45,
      desaturate: soft ? 0.35 : 0.7)
  }

  private func lit(_ image: CIImage, _ level: Float) -> CIImage {
    level > 0 ? Self.encodedBrightness(image, factor: 1 + 0.18 * CGFloat(level)) : image
  }

  static func encodedBrightness(_ image: CIImage, factor: CGFloat,
                                desaturate: CGFloat = 0, whiteMix: CGFloat = 0) -> CIImage {
    guard factor != 1 || desaturate != 0 || whiteMix != 0 else { return image }
    guard let encoded = image.matchedFromWorkingSpace(to: videoColorSpace),
      let adjusted = encodedBrightnessKernel.apply(extent: encoded.extent,
        arguments: [encoded, factor, desaturate, whiteMix]),
      let output = adjusted.matchedToWorkingSpace(from: videoColorSpace) else {
      fatalError("MAD encoded brightness color matching failed")
    }
    return output
  }

  private func punch(_ age: Int, _ amount: CGFloat = 0.14, _ length: Int = 5_760) -> CGFloat {
    1 + amount * max(0, 1 - CGFloat(age) / CGFloat(length))
  }

  private func panel(_ e: MadVideoEvent, _ s: Int, _ rect: CGRect, H: CGFloat, zoom: CGFloat = 1,
                     mirror: Bool = false, flip: Bool = false, dx: CGFloat = 0, soft: Bool = false,
                     hold: Int = 0, image: (MadVideoEvent, Int) async throws -> CIImage) async throws -> CIImage {
    let live = e.active(s) || (hold > 0 && s >= e.end && s - e.end < hold)
    let picture = try await image(e, s)
    let shot = cover(picture, rect, H: H, zoom: zoom * (1 + 0.04 * CGFloat(live ? e.level(s) : 0)),
      mirror: mirror, flip: flip, dx: dx)
    return live ? lit(shot, e.level(s)) : dimmed(shot, soft: soft)
  }

  // MARK: shots

  private func single(_ s: Int, shot: MadShot, segmentStart: Int, W: CGFloat, H: CGFloat,
                      image: (MadVideoEvent, Int) async throws -> CIImage,
                      overlays: inout [(CGContext) -> Void]) async throws -> CIImage {
    let lead = steadyLead(s)
    let full = CGRect(x: 0, y: 0, width: W, height: H)
    var zoom = accentPunch(lead, s)
    var mirror = false
    var dx: CGFloat = 0
    switch shot {
    case .flip:
      // a face flips on every note; a landscape only flickers, so it keeps still
      let notes = events.filter { $0.start >= segmentStart && $0.start <= s && ($0.role == "melody" || $0.role == "phrase") && $0.pitched }.count
      if await hasFigure(lead.clip, image: image) {
        mirror = notes % 2 == 1
        dx = 0.04 * CGFloat(notes % 3 - 1)
      }
      zoom = 1.08 * accentPunch(lead, s, 0.1)
    case .stutter:
      let steps = Set(events.filter { $0.start >= segmentStart && $0.start <= s }.map { $0.start / (Self.beat / 2) }).count
      zoom = (1 + 0.12 * CGFloat(heldStep("stutter", steps % 4, s))) * accentPunch(lead, s, 0.08)
    default:
      break
    }
    let picture = try await panel(lead, s, full, H: H, zoom: zoom, mirror: mirror, dx: dx, soft: true,
      hold: Self.beat / 2, image: image)
    let count = voices(s).filter { $0.clip == lead.clip }.count
    overlays.append { g in self.label(g, lead, s, CGRect(x: 0, y: 0, width: W, height: H), H: H, count: count) }
    return picture.composited(over: CIImage(color: .black).cropped(to: ci(full, H)))
  }

  private func mirror(_ s: Int, W: CGFloat, H: CGFloat, image: (MadVideoEvent, Int) async throws -> CIImage,
                      overlays: inout [(CGContext) -> Void]) async throws -> CIImage {
    let lead = steadyLead(s)
    let same = voices(s).filter { $0.clip == lead.clip }
    // a face flips on each repeat, as fast as the loop; a landscape is never flipped
    let repeats = await hasFigure(lead.clip, image: image) ? repeatIndex(lead) : 0
    let zoom = 1.06 * accentPunch(lead, s, 0.1)
    let flips = [(false, false), (true, false), (false, true), (true, true)]
    var canvas = CIImage(color: .black).cropped(to: CGRect(x: 0, y: 0, width: W, height: H))
    if same.count >= 3 {
      for (i, origin) in [(0, 0), (1, 0), (0, 1), (1, 1)].enumerated() {
        let rect = CGRect(x: CGFloat(origin.0) * W / 2, y: CGFloat(origin.1) * H / 2, width: W / 2, height: H / 2)
        let f = flips[i]
        canvas = try await panel(lead, s, rect, H: H, zoom: zoom, mirror: f.0, flip: f.1, image: image).composited(over: canvas)
      }
    } else if same.count == 2 {
      for i in 0..<2 {
        let rect = CGRect(x: CGFloat(i) * W / 2, y: 0, width: W / 2, height: H)
        let f = flips[(repeats + i) % 4]
        canvas = try await panel(lead, s, rect, H: H, zoom: zoom, mirror: f.0, flip: f.1, image: image).composited(over: canvas)
      }
    } else {
      let f = flips[repeats % 4]
      canvas = try await panel(lead, s, CGRect(x: 0, y: 0, width: W, height: H), H: H, zoom: zoom,
        mirror: f.0, flip: f.1, soft: true, hold: Self.beat / 2, image: image).composited(over: canvas)
    }
    overlays.append { g in self.label(g, lead, s, CGRect(x: 0, y: 0, width: W, height: H), H: H, count: same.count) }
    return canvas
  }

  private func repeatIndex(_ e: MadVideoEvent) -> Int {
    var n = 0
    var previous = e
    while let before = lastOnset(previous.start - 1, { $0.clip == e.clip }),
      before.sourceStart == e.sourceStart, previous.start - before.start <= Self.beat * 2, n < 16 {
      n += 1
      previous = before
    }
    return n
  }

  private func layout(_ n: Int, W: CGFloat, H: CGFloat) -> [CGRect] {
    guard n > 1 else { return [CGRect(x: 0, y: 0, width: W, height: H)] }
    let rows = n <= 3 ? n : n <= 6 ? (n + 1) / 2 : 3
    var rects: [CGRect] = []
    for r in 0..<rows {
      let k = n / rows + (r < n % rows ? 1 : 0)
      for c in 0..<k {
        rects.append(CGRect(x: CGFloat(c) * W / CGFloat(k), y: CGFloat(r) * H / CGFloat(rows),
          width: W / CGFloat(k), height: H / CGFloat(rows)))
      }
    }
    return rects
  }

  /// One picture per clip heard so far in the bar; the grid grows and resets
  /// on the downbeat, and each clip keeps its place.
  private func burst(_ s: Int, segmentStart: Int, W: CGFloat, H: CGFloat,
                     image: (MadVideoEvent, Int) async throws -> CIImage,
                     overlays: inout [(CGContext) -> Void]) async throws -> CIImage {
    let barStart = segmentStart + (s - segmentStart) / Self.bar * Self.bar
    let window = events.filter { $0.start >= barStart && $0.start <= s }
    guard !window.isEmpty else {
      var ignored: [(CGContext) -> Void] = []
      return try await single(s, shot: .full, segmentStart: segmentStart, W: W, H: H, image: image, overlays: &ignored)
    }
    var clips: [Int] = []
    for e in window.sorted(by: { $0.start < $1.start }) where !clips.contains(e.clip) { clips.append(e.clip) }
    if clips.count > 4 { clips = Array(clips.suffix(4)) }
    let rects = layout(clips.count, W: W, H: H)
    var canvas = CIImage(color: .black).cropped(to: CGRect(x: 0, y: 0, width: W, height: H))
    var shown: [(MadVideoEvent, CGRect, Int)] = []
    for (clip, rect) in zip(clips, rects) {
      let live = voices(s).filter { $0.clip == clip }
      let e = live.last ?? window.filter { $0.clip == clip }.max(by: { $0.start < $1.start })!
      canvas = try await panel(e, s, rect, H: H, zoom: live.isEmpty ? 1 : punch(s - e.start, 0.08, 4_800),
        image: image).composited(over: canvas)
      shown.append((e, rect, live.count))
    }
    overlays.append { g in
      g.setStrokeColor(CGColor(gray: 0, alpha: 1))
      g.setLineWidth(3)
      for (_, rect, _) in shown { g.stroke(self.ci(rect, H)) }
      for (e, rect, count) in shown {
        if e.active(s) {
          let width = 2 + 7 * CGFloat(e.level(s))
          g.setStrokeColor(Self.colors[e.clip % Self.colors.count])
          g.setLineWidth(width)
          g.stroke(self.ci(rect, H).insetBy(dx: width / 2, dy: width / 2))
        }
        self.label(g, e, s, rect, H: H, count: max(1, count))
      }
    }
    return canvas
  }

  /// A new photo card for every sound in the stretch, piling up on paper;
  /// finished ones freeze and fade, and the pile clears at the end.
  private func pile(_ s: Int, segment: (Int, Int), W: CGFloat, H: CGFloat,
                    image: (MadVideoEvent, Int) async throws -> CIImage,
                    overlays: inout [(CGContext) -> Void]) async throws -> CIImage {
    var canvas = CIImage(color: CIColor(red: 0.98, green: 0.95, blue: 0.90)).cropped(to: CGRect(x: 0, y: 0, width: W, height: H))
    var spawned = events.filter { $0.start >= segment.0 && $0.start <= s && $0.role != "hat" && $0.role != "kick" }
      .sorted { $0.start < $1.start }
    if spawned.isEmpty || spawned[0].start > segment.0 + 2_400,
      let carry = lastOnset(segment.0 - 1, { $0.role == "melody" || $0.role == "phrase" }) {
      spawned.insert(carry, at: 0)
    }
    var rng = SeededRandom(seed: UInt64(segment.0 / Self.bar) &* 101 &+ 3)
    let layouts = (0..<(spawned.count + 1)).map { _ in
      (CGFloat(rng.unit()) * 0.64 + 0.18, CGFloat(rng.unit()) * 0.6 + 0.2, (CGFloat(rng.unit()) - 0.5) * 18)
    }
    let cards = Array(spawned.enumerated().suffix(10))
    let clearing = s > segment.1 - 5_760
    var newestMelodic: (MadVideoEvent, CGPoint, CGFloat)?
    for (rank, (idx, e)) in cards.enumerated() {
      let big: CGFloat = ["phrase": 0.86, "melody": 0.66, "bass": 0.5, "chop": 0.46][e.role] ?? 0.38
      let depth = CGFloat(cards.count - 1 - rank)
      let age = CGFloat(max(0, s - e.start)) / 48_000
      let pop = CGFloat(Self.overshoot(Double(age) / 0.25))
      let w = W * big * (1 - 0.04 * depth) * pop
      let h = w * 1.25
      guard w > 4 else { continue }
      let (fx, fy, rot) = layouts[idx]
      var cx = fx * W
      let cy = fy * H
      if clearing { cx += CGFloat(s - (segment.1 - 5_760)) / 5_760 * W * (idx % 2 == 0 ? -1 : 1) }
      let live = e.active(s)
      let photoRect = CGRect(x: cx - w / 2, y: cy - h / 2, width: w, height: h)
      var photo = try await panel(e, live ? s : e.end - 1_600, photoRect, H: H, mirror: idx % 3 == 2, image: image)
      if !live { photo = dimmed(photo, soft: false) }
      let edge = max(6, w * 0.035)
      let frameRect = ci(photoRect, H).insetBy(dx: -edge, dy: -edge)
      var card = photo.composited(over: CIImage(color: .white).cropped(to: frameRect))
      let tilt = (rot + (1 - CGFloat(Self.easeOut(Double(age) / 0.2))) * 10) * .pi / 180
      let centre = CGPoint(x: frameRect.midX, y: frameRect.midY)
      card = card.transformed(by: CGAffineTransform(translationX: -centre.x, y: -centre.y)
        .concatenating(CGAffineTransform(rotationAngle: tilt))
        .concatenating(CGAffineTransform(translationX: centre.x, y: centre.y)))
      canvas = card.composited(over: canvas)
      if rank == cards.count - 1 && e.role != "hat" && e.role != "kick" && e.role != "snare" {
        newestMelodic = (e, CGPoint(x: cx, y: cy + h / 2 + 40), w)
      }
    }
    if let newest = newestMelodic {
      let (e, point, _) = newest
      overlays.append { g in
        self.text(g, self.names[e.clip], at: point, size: 46, color: CGColor(red: 0.14, green: 0.11, blue: 0.10, alpha: 1),
          H: H, font: "HiraMaruProN-W4", centred: true)
      }
    }
    return canvas
  }

  // MARK: cut-outs

  private func mask(_ e: MadVideoEvent, _ s: Int, picture: CIImage, largest: Bool = false) -> MadMask? {
    let key = "\(e.assetId)#\(e.sourceSample(s) / 1_600)\(largest ? "L" : "")"
    if let cached = masks[key] {
      if let pos = maskOrder.firstIndex(of: key) {
        maskOrder.remove(at: pos)
      }
      maskOrder.append(key)
      return cached
    }
    let made = Self.foregroundMask(picture, largest: largest, renderContext: renderContext)
    if maskOrder.count >= 240 {
      let oldest = maskOrder.removeFirst()
      masks.removeValue(forKey: oldest)
    }
    masks[key] = made
    maskOrder.append(key)
    return made
  }

  /// Pixels above half in a Vision mask, sampled every 8th pixel.
  static func maskPixels(_ buffer: CVPixelBuffer) -> Int {
    CVPixelBufferLockBaseAddress(buffer, .readOnly)
    defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
    let w = CVPixelBufferGetWidth(buffer), h = CVPixelBufferGetHeight(buffer)
    guard let base = CVPixelBufferGetBaseAddress(buffer) else { return 0 }
    let row = CVPixelBufferGetBytesPerRow(buffer)
    var on = 0
    for y in stride(from: 0, to: h, by: 8) {
      let line = base.advanced(by: y * row).assumingMemoryBound(to: Float32.self)
      for x in stride(from: 0, to: w, by: 8) where line[x] > 0.5 { on += 1 }
    }
    return on
  }

  /// largest: keep only the biggest subject, so a small sticker never carries
  /// a stray piece of someone at the edge of the frame.
  static func foregroundMask(
    _ picture: CIImage, largest: Bool = false,
    renderContext: VideoRenderContext = VideoRenderContext()
  ) -> MadMask? {
    // Include Vision in the lifecycle barrier. Foreground extraction keeps its
    // existing accelerator; background extraction cannot submit GPU work.
    return renderContext.withRenderer { context, backgrounded in
      // Downscale large inputs before Vision foreground segmentation so 1080p renders run
      // much faster, then scale the resulting mask back to the original picture coordinates.
      let maxVisionDim: CGFloat = 512
      let longestSide = max(picture.extent.width, picture.extent.height)
      let downscale = longestSide > maxVisionDim ? maxVisionDim / longestSide : 1
      let visionInput: CIImage
      if downscale < 1 {
        visionInput = picture
          .transformed(by: CGAffineTransform(translationX: -picture.extent.minX, y: -picture.extent.minY)
            .concatenating(CGAffineTransform(scaleX: downscale, y: downscale)))
      } else {
        visionInput = picture
      }
      let renderExtent = visionInput.extent.integral
      guard !renderExtent.isEmpty, let cg = context.createCGImage(visionInput, from: renderExtent) else { return nil }
      let handler = VNImageRequestHandler(cgImage: cg, options: [:])
      let request = VNGenerateForegroundInstanceMaskRequest()
      request.usesCPUOnly = backgrounded
      do {
        try handler.perform([request])
        guard let observation = request.results?.first else { return nil }
        var instances = observation.allInstances
        if largest, instances.count > 1 {
          var best: (instance: Int, pixels: Int)?
          for instance in instances {
            let single = try observation.generateScaledMaskForImage(forInstances: IndexSet(integer: instance), from: handler)
            let pixels = maskPixels(single)
            if best == nil || pixels > best!.pixels { best = (instance, pixels) }
          }
          if let best { instances = IndexSet(integer: best.instance) }
        }
        let buffer = try observation.generateScaledMaskForImage(forInstances: instances, from: handler)
        CVPixelBufferLockBaseAddress(buffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        let w = CVPixelBufferGetWidth(buffer), h = CVPixelBufferGetHeight(buffer)
        guard w > 0, h > 0, let base = CVPixelBufferGetBaseAddress(buffer) else { return nil }
        let row = CVPixelBufferGetBytesPerRow(buffer)
        let step = downscale < 1 ? 2 : 4
        var minX = w, maxX = -1, minY = h, maxY = -1, on = 0, rowsOn = 0, samples = 0
        for y in stride(from: 0, to: h, by: step) {
          let line = base.advanced(by: y * row).assumingMemoryBound(to: Float32.self)
          var any = false
          for x in stride(from: 0, to: w, by: step) {
            samples += 1
            if line[x] > 0.5 {
              on += 1
              any = true
              minX = min(minX, x); maxX = max(maxX, x); minY = min(minY, y); maxY = max(maxY, y)
            }
          }
          if any { rowsOn += 1 }
        }
        guard maxX >= minX, maxY >= minY else { return nil }
        let scaleX = picture.extent.width / CGFloat(w)
        let scaleY = picture.extent.height / CGFloat(h)
        let maskTransform = CGAffineTransform(scaleX: scaleX, y: scaleY)
          .concatenating(CGAffineTransform(translationX: picture.extent.minX, y: picture.extent.minY))
        let image = CIImage(cvPixelBuffer: buffer).transformed(by: maskTransform)
        // pixel rows run top-down; Core Image runs bottom-up
        let box = CGRect(
          x: picture.extent.minX + CGFloat(minX) * scaleX,
          y: picture.extent.minY + CGFloat(h - 1 - maxY) * scaleY,
          width: CGFloat(maxX - minX + step) * scaleX,
          height: CGFloat(maxY - minY + step) * scaleY
        )
        let boxRows = Double(max(1, (maxY - minY) / step + 1))
        return MadMask(image: image, box: box, rowsFilled: Double(rowsOn) / boxRows,
          coverage: Double(on) / Double(max(1, samples)))
      } catch {
        // Some devices cannot run this Vision request on CPU. Preserve the
        // sticker appearance by retrying in foreground, not publishing a fallback.
        if backgrounded { renderContext.cancelInterruptedAttempt() }
        return nil
      }
    }
  }

  private func hasSubject(_ clip: Int, image: (MadVideoEvent, Int) async throws -> CIImage) async -> Bool {
    if let known = subjects[clip] { return known }
    var votes = 0, count = 0
    for e in (events + backing).filter({ $0.clip == clip }).prefix(3) {
      guard let picture = try? await image(e, e.start) else { continue }
      count += 1
      if let m = mask(e, e.start, picture: picture), m.coverage > 0.05, m.coverage < 0.9, m.rowsFilled > 0.6 {
        votes += 1
      }
    }
    let result = count > 0 && votes * 2 >= count
    subjects[clip] = result
    return result
  }

  /// Whether the clip shows someone or something at all (a face filling the
  /// frame counts); only a bare landscape answers no. Flips follow this, since
  /// a mirrored face reads clearly and a mirrored landscape only flickers.
  private func hasFigure(_ clip: Int, image: (MadVideoEvent, Int) async throws -> CIImage) async -> Bool {
    if let known = figures[clip] { return known }
    var votes = 0, count = 0
    for e in (events + backing).filter({ $0.clip == clip }).prefix(3) {
      guard let picture = try? await image(e, e.start) else { continue }
      count += 1
      if let m = mask(e, e.start, picture: picture), m.coverage > 0.05 { votes += 1 }
    }
    let result = count > 0 && votes * 2 >= count
    figures[clip] = result
    return result
  }

  /// The subject on transparency with a white edge, scaled to `height`.
  private func cutout(_ e: MadVideoEvent, _ s: Int, height: CGFloat, maxWidth: CGFloat, outline: CGFloat,
                      largest: Bool = false,
                      image: (MadVideoEvent, Int) async throws -> CIImage) async throws -> CIImage? {
    let picture = try await image(e, s)
    guard let m = mask(e, s, picture: picture, largest: largest), m.rowsFilled >= 0.6 else { return nil }
    let alpha = m.image.cropped(to: m.box)
    var subject = picture.cropped(to: m.box).applyingFilter("CIBlendWithMask", parameters: [
      kCIInputBackgroundImageKey: CIImage.empty(), kCIInputMaskImageKey: alpha,
    ])
    let scale = min(height / m.box.height, maxWidth / m.box.width)
    if outline > 0 {
      let grown = alpha.applyingFilter("CIMorphologyMaximum", parameters: ["inputRadius": outline / scale])
      let white = CIImage(color: .white).cropped(to: m.box.insetBy(dx: -outline / scale - 2, dy: -outline / scale - 2))
        .applyingFilter("CIBlendWithMask", parameters: [
          kCIInputBackgroundImageKey: CIImage.empty(), kCIInputMaskImageKey: grown,
        ])
      subject = subject.composited(over: white)
    }
    let moved = subject.transformed(by: CGAffineTransform(translationX: -m.box.minX, y: -m.box.minY)
      .concatenating(CGAffineTransform(scaleX: scale, y: scale)))
    return moved
  }

  /// A clip playing quietly behind the melody pops up as a small sticker in
  /// the bottom-right corner, sways with its own level and pops away after.
  private func backingStickers(_ s: Int, over canvas: CIImage, W: CGFloat, H: CGFloat,
                               image: (MadVideoEvent, Int) async throws -> CIImage,
                               overlays: inout [(CGContext) -> Void]) async throws -> CIImage {
    var out = canvas
    let k = W / 720
    let linger = 7_200  // 0.15 s to pop away
    for e in backing where s >= e.start && s < e.end + linger {
      let age = Double(s - e.start) / 48_000
      let scale = s < e.end ? Self.overshoot(age / 0.3) : 1 - Self.easeOut(Double(s - e.end) / Double(linger))
      guard scale > 0.02 else { continue }
      let at = min(s, e.end - 1)
      var piece: CIImage?
      if await hasSubject(e.clip, image: image) {
        piece = try await cutout(e, at, height: H * 0.24, maxWidth: W * 0.34, outline: 8 * k, largest: true,
          image: image)
      }
      if piece == nil { piece = try await photoCard(e, at, height: H * 0.2, H: H, image: image) }
      guard var sticker = piece, !sticker.extent.isEmpty else { continue }
      let level = s < e.end ? Double(e.level(s)) : 0
      let tilt = CGFloat(-6 + 5 * level * sin(age * 9)) * .pi / 180
      let e0 = sticker.extent
      sticker = sticker.transformed(by: CGAffineTransform(translationX: -e0.midX, y: -e0.midY)
        .concatenating(CGAffineTransform(scaleX: CGFloat(scale), y: CGFloat(scale)))
        .concatenating(CGAffineTransform(rotationAngle: tilt)))
      let r = sticker.extent
      let bottom = 170 * k  // Core Image y of the sticker's lower edge
      sticker = sticker.transformed(by: CGAffineTransform(translationX: W - 36 * k - r.maxX, y: bottom - r.minY))
      let shadow = CIImage(color: CIColor(red: 0, green: 0, blue: 0, alpha: 0.35)).cropped(to: sticker.extent)
        .applyingFilter("CIBlendWithAlphaMask", parameters: [
          kCIInputBackgroundImageKey: CIImage.empty(), kCIInputMaskImageKey: sticker,
        ])
        .applyingGaussianBlur(sigma: 10 * k)
        .transformed(by: CGAffineTransform(translationX: 6 * k, y: -10 * k))
      out = sticker.composited(over: shadow.composited(over: out))
      if scale > 0.6 {
        let name = names[e.clip]
        let color = Self.colors[e.clip % Self.colors.count]
        let centre = CGPoint(x: sticker.extent.midX, y: H - sticker.extent.minY)  // top-left coordinates
        overlays.append { g in self.namePill(g, name, centre: centre, color: color, k: k, H: H) }
      }
    }
    return out
  }

  /// A coloured pill with the clip's name, hanging from the bottom of a sticker.
  private func namePill(_ g: CGContext, _ name: String, centre: CGPoint, color: CGColor, k: CGFloat, H: CGFloat) {
    let size = 24 * k
    let attributes: [NSAttributedString.Key: Any] = [
      NSAttributedString.Key(kCTFontAttributeName as String): CTFontCreateWithName("HiraginoSans-W6" as CFString, size, nil),
      NSAttributedString.Key(kCTForegroundColorAttributeName as String): CGColor(gray: 1, alpha: 1),
    ]
    let line = CTLineCreateWithAttributedString(NSAttributedString(string: name, attributes: attributes))
    let tw = CGFloat(CTLineGetTypographicBounds(line, nil, nil, nil))
    let pill = ci(CGRect(x: centre.x - tw / 2 - 14 * k, y: centre.y - 6 * k, width: tw + 28 * k, height: 36 * k), H)
    g.setFillColor(color.copy(alpha: 0.92) ?? color)
    g.addPath(CGPath(roundedRect: pill, cornerWidth: 18 * k, cornerHeight: 18 * k, transform: nil))
    g.fillPath()
    g.textPosition = CGPoint(x: pill.midX - tw / 2, y: pill.midY - size * 0.35)
    CTLineDraw(line, g)
  }

  private func photoCard(_ e: MadVideoEvent, _ s: Int, height: CGFloat, H: CGFloat,
                         image: (MadVideoEvent, Int) async throws -> CIImage) async throws -> CIImage {
    let w = height * 0.75
    let rect = CGRect(x: 0, y: 0, width: w, height: height)
    let picture = try await image(e, s)
    let photo = cover(picture, rect, H: height)
    let edge = max(5, height * 0.03)
    return photo.composited(over: CIImage(color: .white).cropped(to: CGRect(x: -edge, y: -edge,
      width: w + 2 * edge, height: height + 2 * edge)))
  }

  private func place(_ piece: CIImage, centre: CGPoint, bottom: CGFloat? = nil, H: CGFloat, tilt: CGFloat = 0) -> CIImage {
    let e = piece.extent
    var t = CGAffineTransform(translationX: -e.midX, y: -e.midY)
    if tilt != 0 { t = t.concatenating(CGAffineTransform(rotationAngle: tilt * .pi / 180)) }
    let y = bottom.map { H - $0 + e.height / 2 } ?? (H - centre.y)
    return piece.transformed(by: t.concatenating(CGAffineTransform(translationX: centre.x, y: y)))
  }

  /// Flat ground, the figure drops in when it comes back, and each repeat of
  /// its sound within a beat adds a clone to its right, behind it.
  private func cutoutShot(_ s: Int, W: CGFloat, H: CGFloat, image: (MadVideoEvent, Int) async throws -> CIImage,
                          overlays: inout [(CGContext) -> Void]) async throws -> CIImage {
    var canvas = CIImage(color: backdrop()).cropped(to: CGRect(x: 0, y: 0, width: W, height: H))
    let lead = lead(s)
    if voices(s).isEmpty && s - lead.end > 5_760 { return canvas }
    let beatStart = s / Self.beat * Self.beat
    var hits = events.filter { $0.clip == lead.clip && $0.start >= beatStart && $0.start <= s && !$0.pitched }
      .sorted { $0.start < $1.start }
    if hits.isEmpty { hits = [lead] }
    hits = Array(hits.prefix(5))
    var appeared = s
    while appeared > s - 96_000, !voices(appeared - 1_600).isEmpty { appeared -= 1_600 }
    let fall = Self.dropIn(Double(s - appeared) / 48_000, height: H * 0.8)
    // clones need a subject; a landscape shows as a plain full frame
    guard await hasSubject(lead.clip, image: image) else {
      return try await single(s, shot: .full, segmentStart: s, W: W, H: H, image: image, overlays: &overlays)
    }
    var pieces: [(Int, CIImage)] = []
    for (i, e) in hits.enumerated() {
      let at = e.active(s) ? s : e.start
      // each clone is a later frame of the clip, so the row reads frame by frame
      let shown = i == 0 ? e : e.advanced(i * Self.frameStep)
      if let piece = try await cutout(shown, at, height: H * 0.8, maxWidth: W * 0.75, outline: 8, image: image) {
        pieces.append((i, piece))
      }
    }
    // the eye stays on the figure in front, so it steps a little left each
    // time a clone arrives; spacing follows the front figure's width
    let front = pieces.first?.1.extent.width ?? W * 0.5
    let arrivals = hits.dropFirst().map { CGFloat(Self.easeOut(Double(s - $0.start) / 5_760)) }.reduce(0, +)
    let stepLeft = arrivals * W * 0.03
    for (i, piece) in pieces.reversed() {
      let x = W * 0.40 - stepLeft + CGFloat(i) * front * 0.25
      canvas = place(piece, centre: CGPoint(x: x, y: 0), bottom: H * 0.99 + fall, H: H).composited(over: canvas)
    }
    let name = names[lead.clip]
    overlays.append { g in
      for (j, ch) in name.prefix(10).enumerated() {
        self.text(g, String(ch), at: CGPoint(x: W * 0.9, y: H * 0.36 + CGFloat(j) * H * 0.028), size: W * 0.036,
          color: CGColor(gray: 1, alpha: 0.92), H: H, font: "HiraMaruProN-W4", centred: true)
      }
    }
    return canvas
  }

  /// On each beat with a hit the subject is lifted out as a white-edged
  /// sticker over blurred scenery from another sound; then its real
  /// surroundings rise from the bottom and close around it.
  private func sticker(_ s: Int, W: CGFloat, H: CGFloat, image: (MadVideoEvent, Int) async throws -> CIImage,
                       overlays: inout [(CGContext) -> Void]) async throws -> CIImage {
    let lead = lead(s)
    guard await hasSubject(lead.clip, image: image) else {
      return try await single(s, shot: .full, segmentStart: s, W: W, H: H, image: image, overlays: &overlays)
    }
    let full = CGRect(x: 0, y: 0, width: W, height: H)
    let picture = try await image(lead, s)
    let real = cover(picture, full, H: H)
    let hits = events.filter { $0.clip == lead.clip && $0.start <= s && !$0.pitched }
    let beats = Array(Set(hits.map { $0.start / Self.beat })).sorted()
    let lastBeat = beats.last ?? lead.start / Self.beat
    let hitTime = hits.filter { $0.start / Self.beat == lastBeat }.map(\.start).min() ?? lead.start
    let since = Double(s - hitTime) / 48_000
    let others = Array(Set(events.filter { $0.clip != lead.clip }.map(\.clip))).sorted()
    var canvas: CIImage
    if let otherClip = (others.isEmpty ? nil : others[beats.count % others.count]),
      let otherEvent = events.first(where: { $0.clip == otherClip }) {
      let scene = try await image(otherEvent, otherEvent.start)
      let scenery = cover(scene, full, H: H, zoom: 1.08).clampedToExtent()
        .applyingFilter("CIGaussianBlur", parameters: ["inputRadius": W * 0.02])
        .cropped(to: ci(full, H))
      canvas = Self.encodedBrightness(scenery, factor: 0.85)
    } else {
      canvas = CIImage(color: backdrop()).cropped(to: ci(full, H))
    }
    let rise = CGFloat(Self.easeOut((since - 0.06) / 0.35))
    if rise > 0 {
      let risen = CGRect(x: 0, y: 0, width: W, height: H * rise)
      canvas = real.cropped(to: risen).composited(over: canvas)
    }
    if let m = mask(lead, s, picture: picture) {
      // the subject in its own place, pulled in from the frame edge so the
      // white edge closes all the way round
      let placed = cover(m.image, full, H: H).cropped(to: ci(full, H).insetBy(dx: 10, dy: 10))
      let grown = placed.applyingFilter("CIMorphologyMaximum", parameters: ["inputRadius": 10])
      let white = CIImage(color: .white).cropped(to: ci(full, H))
        .applyingFilter("CIBlendWithMask", parameters: [
          kCIInputBackgroundImageKey: CIImage.empty(), kCIInputMaskImageKey: grown,
        ])
      let subject = real.applyingFilter("CIBlendWithMask", parameters: [
        kCIInputBackgroundImageKey: CIImage.empty(), kCIInputMaskImageKey: placed,
      ])
      canvas = subject.composited(over: white.composited(over: canvas))
      if rise > 0 && rise < 1 {
        let line = CIImage(color: CIColor(red: 1, green: 1, blue: 1, alpha: 0.8))
          .cropped(to: CGRect(x: 0, y: H * rise - 3, width: W, height: 6))
        canvas = line.composited(over: canvas)
      }
    }
    let count = voices(s).filter { $0.clip == lead.clip }.count
    overlays.append { g in self.label(g, lead, s, full, H: H, count: count) }
    return canvas
  }

  // MARK: moments

  /// While the same sound repeats, a still captured at each hit joins a strip.
  /// Stills keep their size and place; only the strip slides so the newest
  /// sits in the centre, each one dropping in with a little hop.
  private func strip(_ s: Int, over canvas: CIImage, dim: Bool, W: CGFloat, H: CGFloat,
                     image: (MadVideoEvent, Int) async throws -> CIImage) async throws -> CIImage {
    let active = runs.filter { $0[0].start <= s && s < Self.runUntil($0) }
    guard let run = active.max(by: { a, b in
      let la = a.filter { $0.start <= s }.map(\.start).max() ?? 0
      let lb = b.filter { $0.start <= s }.map(\.start).max() ?? 0
      return (a.count >= 4 ? 1 : 0, la, a.count) < (b.count >= 4 ? 1 : 0, lb, b.count)
    }) else { return canvas }
    var shown: [MadVideoEvent] = []
    var slots: Set<Int> = []
    for e in run where e.start <= s {
      let slot = e.start / (Self.beat / 4)
      if !slots.contains(slot) {
        slots.insert(slot)
        shown.append(e)
      }
    }
    guard shown.count >= (run.count >= 4 ? 1 : 2) else { return canvas }
    var base = dim ? Self.encodedBrightness(canvas, factor: 0.7) : canvas
    let size = H * 0.42
    let step = W * 0.2
    let k = shown.count - 1
    let gap = k > 0 ? max(Self.beat / 4, shown[k].start - shown[k - 1].start) : Self.beat / 4
    let glide = CGFloat(Self.easeOut(Double(s - shown[k].start) / max(1_600, min(4_800, Double(gap) * 0.8))))
    let centre = step * (CGFloat(k) - 1 + glide)
    let offset = W / 2 - centre
    let subject = await hasSubject(run[0].clip, image: image)
    for (i, e) in shown.enumerated() {
      let x = offset + CGFloat(i) * step
      guard x > -step, x < W + step else { continue }
      var piece: CIImage?
      let frame = e.advanced(i * Self.frameStep)  // frame by frame, not copies
      if subject {
        piece = try await cutout(frame, e.start, height: size, maxWidth: W * 0.55, outline: 8, image: image)
      }
      if piece == nil { piece = try await photoCard(frame, e.start, height: size, H: H, image: image) }
      guard let still = piece else { continue }
      let later = shown.first(where: { $0.start > e.start })?.start ?? e.start + 48_000
      let duration = max(1_600, min(6_720, Int(Double(later - e.start) * 0.7)))
      let age = s - e.start
      var tilt: CGFloat = [-5, 3, -2, 5, -4][i % 5]
      var drop: CGFloat = 0
      if age < duration {
        let u = CGFloat(age) / CGFloat(duration)
        drop = -H * 0.3 * (1 - u * u)
        tilt += 10 * (1 - u) * (i % 2 == 0 ? -1 : 1)
      } else if age < duration + 4_800 {
        drop = -H * 0.025 * CGFloat(sin(Double.pi * Double(age - duration) / 4_800))
      }
      let y = H * 0.42 + (i % 2 == 0 ? -18 : 18) + drop
      base = place(still, centre: CGPoint(x: x, y: y), H: H, tilt: tilt).composited(over: base)
    }
    return base
  }

  /// The picture side of master effects.
  private func pictureEffects(_ canvas: CIImage, sample s: Int, W: CGFloat, H: CGFloat) -> CIImage {
    var out = canvas
    let rect = CGRect(x: 0, y: 0, width: W, height: H)
    for fx in effects where s >= fx.startSample && s < fx.startSample + fx.durationSamples {
      let u = CGFloat(s - fx.startSample) / CGFloat(fx.durationSamples)
      switch fx.type {
      case "tapestop":
        out = Self.encodedBrightness(out, factor: 1 - 0.7 * u * u)
      case "sweep":
        out = out.clampedToExtent().applyingFilter("CIGaussianBlur", parameters: ["inputRadius": W * 0.022 * pow(1 - u, 1.5)])
          .cropped(to: rect)
      case "bitcrush":
        out = out.applyingFilter("CIPixellate", parameters: ["inputScale": max(4, W / 52), kCIInputCenterKey: CIVector(x: 0, y: 0)])
          .cropped(to: rect)
      case "sidechain":
        if let kick = (fx.kickSamples ?? []).last(where: { $0 <= s }), s - kick < 9_600 {
          let z = 1 + 0.05 * (1 - CGFloat(s - kick) / 9_600)
          out = out.transformed(by: CGAffineTransform(translationX: -W / 2, y: -H / 2)
            .concatenating(CGAffineTransform(scaleX: z, y: z))
            .concatenating(CGAffineTransform(translationX: W / 2, y: H / 2))).cropped(to: rect)
        }
      case "halftime":
        let z = 1 + 0.14 * u
        out = out.transformed(by: CGAffineTransform(translationX: -W / 2, y: -H / 2)
          .concatenating(CGAffineTransform(scaleX: z, y: z))
          .concatenating(CGAffineTransform(translationX: W / 2, y: H / 2))).cropped(to: rect)
      default:
        break
      }
    }
    return out
  }

  private func endCard(_ canvas: CIImage, t: Double, W: CGFloat, H: CGFloat,
                       image: (MadVideoEvent, Int) async throws -> CIImage) async throws -> CIImage {
    let rect = CGRect(x: 0, y: 0, width: W, height: H)
    var card = CIImage(color: CIColor(red: 0.14, green: 0.11, blue: 0.10)).cropped(to: rect)
    let cw = (W - 72) / 2, ch = (H * 0.56 - 24) / 2
    for i in 0..<min(4, max(1, heard.count)) {
      let clip = heard[i % heard.count]
      guard let e = events.first(where: { $0.clip == clip }) else { continue }
      let appear = CGFloat(Self.easeOut((t - Double(i) * 0.08) / 0.2))
      guard appear > 0 else { continue }
      let x = 24 + CGFloat(i % 2) * (cw + 24)
      let y = 110 + CGFloat(i / 2) * (ch + 24) + (1 - appear) * 80
      let picture = try await image(e, e.start)
      card = cover(picture, CGRect(x: x, y: y, width: cw, height: ch), H: H).composited(over: card)
    }
    let wipe = CGFloat(Self.easeOut(t / 0.2))
    return wipe >= 1 ? card : card.cropped(to: CGRect(x: 0, y: 0, width: W, height: H * wipe)).composited(over: canvas)
  }

  // MARK: text

  private func text(_ g: CGContext, _ string: String, at point: CGPoint, size: CGFloat, color: CGColor, H: CGFloat,
                    font: String = "HiraginoSans-W6", centred: Bool = false, shadow: Bool = false) {
    let attributes: [NSAttributedString.Key: Any] = [
      NSAttributedString.Key(kCTFontAttributeName as String): CTFontCreateWithName(font as CFString, size, nil),
      NSAttributedString.Key(kCTForegroundColorAttributeName as String): color,
    ]
    let line = CTLineCreateWithAttributedString(NSAttributedString(string: string, attributes: attributes))
    let width = CGFloat(CTLineGetTypographicBounds(line, nil, nil, nil))
    g.saveGState()
    if shadow { g.setShadow(offset: CGSize(width: 0, height: -3), blur: 12, color: CGColor(gray: 0, alpha: 0.55)) }
    g.textPosition = CGPoint(x: centred ? point.x - width / 2 : point.x, y: H - point.y - size * 0.35)
    CTLineDraw(line, g)
    g.restoreGState()
  }

  /// Small caption for a sounding picture: colour dot, name, live level bars.
  private func label(_ g: CGContext, _ e: MadVideoEvent, _ s: Int, _ rect: CGRect, H: CGFloat, count: Int) {
    guard e.active(s), rect.width >= 150, rect.height >= 120 else { return }
    let k = min(1, max(0.6, rect.width / 520)) * H / 1_280
    let name = names[e.clip] + (count > 1 ? "  ×\(count)" : "")
    let size = 26 * k
    let attributes: [NSAttributedString.Key: Any] = [
      NSAttributedString.Key(kCTFontAttributeName as String): CTFontCreateWithName("HiraginoSans-W6" as CFString, size, nil),
      NSAttributedString.Key(kCTForegroundColorAttributeName as String): CGColor(gray: 1, alpha: 1),
    ]
    let line = CTLineCreateWithAttributedString(NSAttributedString(string: name, attributes: attributes))
    let tw = CGFloat(CTLineGetTypographicBounds(line, nil, nil, nil))
    let ph = 46 * k, pw = tw + 96 * k
    let pill = ci(CGRect(x: rect.minX + 16 * k, y: rect.maxY - ph - 16 * k, width: pw, height: ph), H)
    g.setFillColor(CGColor(red: 0.08, green: 0.06, blue: 0.06, alpha: 0.6))
    g.addPath(CGPath(roundedRect: pill, cornerWidth: ph / 2, cornerHeight: ph / 2, transform: nil))
    g.fillPath()
    let color = Self.colors[e.clip % Self.colors.count]
    g.setFillColor(color)
    g.fillEllipse(in: CGRect(x: pill.minX + 14 * k, y: pill.midY - 7 * k, width: 14 * k, height: 14 * k))
    g.textPosition = CGPoint(x: pill.minX + 38 * k, y: pill.midY - size * 0.35)
    CTLineDraw(line, g)
    let level = CGFloat(e.level(s))
    for b in 0..<4 {
      let bh = (6 + 18 * min(1, level * (1.3 - CGFloat(b) * 0.2))) * k
      let bx = pill.minX + 44 * k + tw + CGFloat(b) * 9 * k
      g.fill(CGRect(x: bx, y: pill.midY - bh / 2, width: 5 * k, height: bh))
    }
  }

  private func openingText(_ g: CGContext, t: Double, W: CGFloat, H: CGFloat) {
    let a = CGFloat(Self.easeOut(t / 0.2) * (1 - Self.easeInOut((t - 1.3) / 0.3)))
    guard a > 0 else { return }
    let scale = W / 720
    text(g, title, at: CGPoint(x: 46 * scale, y: 118 * scale), size: 60 * scale, color: CGColor(gray: 1, alpha: a),
      H: H, shadow: true)
    text(g, heard.map { names[$0] }.joined(separator: " ・ "), at: CGPoint(x: 48 * scale, y: 186 * scale),
      size: 26 * scale, color: CGColor(gray: 1, alpha: a), H: H, shadow: true)
    g.setFillColor(Self.colors[0].copy(alpha: a) ?? Self.colors[0])
    g.fill(ci(CGRect(x: 48 * scale, y: 214 * scale, width: 72 * scale, height: 6 * scale), H))
  }

  private func endText(_ g: CGContext, t: Double, W: CGFloat, H: CGFloat) {
    let a = CGFloat(Self.easeOut((t - 0.35) / 0.25))
    guard a > 0 else { return }
    let scale = W / 720
    text(g, "オトグラシ", at: CGPoint(x: W / 2, y: H * 0.76), size: (96 + 30 * (1 - a)) * scale,
      color: CGColor(gray: 1, alpha: 1), H: H, centred: true)
    text(g, heard.map { names[$0] }.joined(separator: "・") + " でできた\(total / 48_000)秒",
      at: CGPoint(x: W / 2, y: H * 0.84), size: 28 * scale, color: Self.colors[0], H: H,
      font: "HiraMaruProN-W4", centred: true)
  }

  // MARK: easing

  static func easeOut(_ x: Double) -> Double {
    let v = min(1, max(0, x))
    return 1 - pow(1 - v, 3)
  }

  static func easeInOut(_ x: Double) -> Double {
    let v = min(1, max(0, x))
    return v * v * (3 - 2 * v)
  }

  static func overshoot(_ x: Double) -> Double {
    if x >= 1 { return 1 }
    let v = max(0, x)
    return 1 + sin(v * Double.pi * 1.6) * exp(-v * 4) * 0.35 - (1 - easeOut(v)) * 0.35
  }

  /// Falls in from above in ~0.1 s, then a small landing hop.
  static func dropIn(_ age: Double, height: CGFloat) -> CGFloat {
    if age < 0.1 {
      let u = age / 0.1
      return -height * 0.6 * CGFloat(1 - u * u)
    }
    if age < 0.22 { return -height * 0.03 * CGFloat(sin(Double.pi * (age - 0.1) / 0.12)) }
    return 0
  }
}

/// Deterministic generator so the same seed always edits the same video.
struct SeededRandom {
  private var state: UInt64
  init(seed: UInt64) {
    // splitmix64 first, so neighbouring seeds (1, 2, 3...) start far apart
    var z = seed &+ 0x9E3779B97F4A7C15
    z = (z ^ (z >> 30)) &* 0xBF58476D1CE4E5B9
    z = (z ^ (z >> 27)) &* 0x94D049BB133111EB
    z ^= z >> 31
    state = z == 0 ? 0x2545F4914F6CDD1D : z
  }
  mutating func nextRaw() -> UInt64 {
    state ^= state << 13
    state ^= state >> 7
    state ^= state << 17
    return state
  }
  mutating func next(_ bound: Int) -> Int { Int(nextRaw() % UInt64(max(1, bound))) }
  mutating func unit() -> Double { Double(nextRaw() % 1_000_000) / 1_000_000 }
}

// MARK: - MAD opening feed, sticker lift-off, steadiness and tape rewind

extension MadDirector {
  /// The introductions as a feed: one post per clip in the order they speak,
  /// each lasting until the next one starts.
  static func feedPosts(_ events: [MadVideoEvent], introEnd: Int) -> [(event: MadVideoEvent, start: Int)] {
    var posts: [(event: MadVideoEvent, start: Int)] = []
    for e in events.sorted(by: { ($0.start, $0.index) < ($1.start, $1.index) })
    where e.start < introEnd && (e.role == "phrase" || e.role == "chop") {
      if let last = posts.last, last.event.clip == e.clip {
        // the stuttered head leads into its phrase
        if e.role == "phrase" { posts[posts.count - 1] = (e, last.start) }
      } else {
        posts.append((e, e.start))
      }
    }
    return posts
  }

  // MARK: steadiness

  /// The lead picture, never switched to another clip within `hold`, so a
  /// full frame never flickers to something else for a moment.
  func steadyLead(_ s: Int) -> MadVideoEvent {
    let candidate = lead(s)
    if let held = heldLead, s >= held.since, held.event.clip != candidate.clip, s - held.since < Self.hold {
      return held.event
    }
    if let held = heldLead, s >= held.since, held.event.clip == candidate.clip {
      heldLead = (candidate, held.since)
    } else {
      heldLead = (candidate, s)
    }
    return candidate
  }

  /// `value`, unless it changed less than `hold` ago.
  func heldStep(_ key: String, _ value: Int, _ s: Int) -> Int {
    if let old = heldSteps[key], s >= old.since {
      if old.value == value { return value }
      if s - old.since < Self.hold { return old.value }
    }
    heldSteps[key] = (value, s)
    return value
  }

  /// Zoom punch on a spoken, chopped or effect sound only; a sung line stays still.
  func accentPunch(_ e: MadVideoEvent, _ s: Int, _ amount: CGFloat = 0.14, _ length: Int = 5_760) -> CGFloat {
    ["phrase", "chop", "fx", "echo"].contains(e.role)
      ? 1 + amount * max(0, 1 - CGFloat(s - e.start) / CGFloat(length)) : 1
  }

  // MARK: feed

  /// Swiping through a feed: each new clip pushes the last one up and away,
  /// so a phrase cut short reads as a flick to the next post.
  func feedFrame(_ s: Int, W: CGFloat, H: CGFloat, image: (MadVideoEvent, Int) async throws -> CIImage,
                 overlays: inout [(CGContext) -> Void]) async throws -> CIImage {
    let full = CGRect(x: 0, y: 0, width: W, height: H)
    let k = posts.lastIndex(where: { $0.start <= s }) ?? 0
    let (e, start) = posts[k]
    if k == posts.count - 1 && s >= introEnd - Self.liftIn {
      return try await stickerMoment(s, W: W, H: H, image: image)
    }
    let end = k + 1 < posts.count ? posts[k + 1].start : introEnd
    let progress = min(1, max(0, Double(s - start) / Double(max(1, end - start))))
    let current = try await feedPicture(e, s, first: k == 0, W: W, H: H, image: image)
    let swipe = 7_680
    guard k > 0, s - start < swipe else {
      overlays.append { g in self.feedChrome(g, e, progress: progress, dy: 0, first: k == 0, W: W, H: H) }
      return current
    }
    let previous = posts[k - 1].event
    let shift = H * CGFloat(Self.easeOut(Double(s - start) / Double(swipe)))
    let before = try await feedPicture(previous, s, first: k == 1, W: W, H: H, image: image)
    overlays.append { g in
      self.feedChrome(g, previous, progress: 1, dy: -shift, first: k == 1, W: W, H: H)
      self.feedChrome(g, e, progress: progress, dy: H - shift, first: false, W: W, H: H)
    }
    let leaving = before.transformed(by: CGAffineTransform(translationX: 0, y: shift))
    let arriving = current.transformed(by: CGAffineTransform(translationX: 0, y: shift - H))
    return arriving.composited(over: leaving).composited(over: CIImage(color: .black)).cropped(to: full)
  }

  /// One full-screen post; the first carries the cover's faces.
  func feedPicture(_ e: MadVideoEvent, _ s: Int, first: Bool, W: CGFloat, H: CGFloat,
                   image: (MadVideoEvent, Int) async throws -> CIImage) async throws -> CIImage {
    let full = CGRect(x: 0, y: 0, width: W, height: H)
    let k = W / 720
    var out = cover(try await image(e, s), full, H: H)
    if let shade = CIFilter(name: "CILinearGradient", parameters: [
      "inputPoint0": CIVector(x: 0, y: 0), "inputPoint1": CIVector(x: 0, y: H * 0.36),
      "inputColor0": CIColor(red: 0, green: 0, blue: 0, alpha: 0.66),
      "inputColor1": CIColor(red: 0, green: 0, blue: 0, alpha: 0),
    ])?.outputImage {
      out = shade.cropped(to: full).composited(over: out)
    }
    guard first else { return out }
    // the cast as round face stickers, overlapping a little like a group photo
    let n = heard.count
    let disc = (n <= 4 ? 118 : 96) * k
    let step = min(disc + 14 * k, (W - 120 * k) / CGFloat(max(1, n)))
    let x0 = (W - 70 * k - (step * CGFloat(max(0, n - 1)) + disc)) / 2
    let tilts: [CGFloat] = [-6, 4, -3, 6, -5, 3]
    for (i, clip) in heard.enumerated() {
      guard var face = try await faceDisc(clip, size: disc, image: image) else { continue }
      let box = face.extent
      let centre = CGPoint(x: x0 + CGFloat(i) * step + disc / 2, y: H - (420 * k + (i % 2 == 1 ? 12 * k : 0) + disc / 2))
      face = face.transformed(by: CGAffineTransform(translationX: -box.midX, y: -box.midY)
        .concatenating(CGAffineTransform(rotationAngle: tilts[i % tilts.count] * .pi / 180))
        .concatenating(CGAffineTransform(translationX: centre.x, y: centre.y)))
      out = face.composited(over: out)
    }
    return out.cropped(to: full)
  }

  /// A round face sticker of `clip`: its first picture inside a white rim.
  func faceDisc(_ clip: Int, size: CGFloat, image: (MadVideoEvent, Int) async throws -> CIImage) async throws -> CIImage? {
    guard let e = (events + backing).first(where: { $0.clip == clip }) else { return nil }
    let square = cover(try await image(e, e.start), CGRect(x: 0, y: 0, width: size, height: size), H: size)
    let r = size / 2
    let rim = max(3, size * 0.05)
    guard let hole = CIFilter(name: "CIRadialGradient", parameters: [
      "inputCenter": CIVector(x: r, y: r), "inputRadius0": r - 1, "inputRadius1": r,
      "inputColor0": CIColor(red: 1, green: 1, blue: 1, alpha: 1), "inputColor1": CIColor(red: 0, green: 0, blue: 0, alpha: 0),
    ])?.outputImage,
      let ring = CIFilter(name: "CIRadialGradient", parameters: [
        "inputCenter": CIVector(x: r, y: r), "inputRadius0": r + rim - 1, "inputRadius1": r + rim,
        "inputColor0": CIColor(red: 1, green: 1, blue: 1, alpha: 1), "inputColor1": CIColor(red: 1, green: 1, blue: 1, alpha: 0),
      ])?.outputImage
    else { return nil }
    let face = square.applyingFilter("CIBlendWithMask", parameters: [
      kCIInputBackgroundImageKey: CIImage.empty(), kCIInputMaskImageKey: hole.cropped(to: square.extent),
    ])
    return face.composited(over: ring.cropped(to: CGRect(x: -rim, y: -rim, width: size + 2 * rim, height: size + 2 * rim)))
  }

  /// Plausible like and comment counts, fixed per clip and seed; the likes
  /// climb a little while the post is on screen.
  func feedNumbers(_ clip: Int, progress: Double) -> (likes: Int, comments: Int) {
    var rng = SeededRandom(seed: UInt64(bitPattern: Int64(seed &* 31 &+ clip)) &+ 0x51)
    let likes = Int(pow(10, 2.6 + 2.3 * rng.unit()))
    let comments = max(3, Int(Double(likes) * (0.01 + 0.04 * rng.unit())))
    return (likes + Int(progress * Double(likes) * 0.04), comments)
  }

  static func feedCount(_ n: Int) -> String {
    n >= 10_000 ? String(format: "%.1f万", Double(n) / 10_000) : n.formatted()
  }

  /// The post's own layer: side icons with counts, handle, tags, progress bar
  /// and, on the first post, the cover card. dy moves it with a swipe.
  func feedChrome(_ g: CGContext, _ e: MadVideoEvent, progress: Double, dy: CGFloat, first: Bool,
                  W: CGFloat, H: CGFloat) {
    let k = W / 720
    let white = CGColor(gray: 1, alpha: 1)
    let color = Self.colors[e.clip % Self.colors.count]
    func at(_ x: CGFloat, _ y: CGFloat) -> CGPoint { CGPoint(x: x, y: H - y) }
    g.saveGState()
    g.translateBy(x: 0, y: -dy)
    let (likes, comments) = feedNumbers(e.clip, progress: progress)
    let x = W - 62 * k
    var y = H * 0.52
    // like
    g.setFillColor(color)
    g.fillEllipse(in: ci(CGRect(x: x - 22 * k, y: y - 16 * k, width: 23 * k, height: 22 * k), H))
    g.fillEllipse(in: ci(CGRect(x: x - 1 * k, y: y - 16 * k, width: 23 * k, height: 22 * k), H))
    let heart = CGMutablePath()
    heart.move(to: at(x - 21 * k, y - 1 * k))
    heart.addLine(to: at(x + 21 * k, y - 1 * k))
    heart.addLine(to: at(x, y + 22 * k))
    heart.closeSubpath()
    g.addPath(heart)
    g.fillPath()
    text(g, Self.feedCount(likes), at: CGPoint(x: x, y: y + 42 * k), size: 20 * k, color: white, H: H,
      centred: true, shadow: true)
    // comment
    y += 104 * k
    g.setFillColor(white)
    g.addPath(CGPath(roundedRect: ci(CGRect(x: x - 22 * k, y: y - 18 * k, width: 44 * k, height: 30 * k), H),
      cornerWidth: 12 * k, cornerHeight: 12 * k, transform: nil))
    g.fillPath()
    let tail = CGMutablePath()
    tail.move(to: at(x - 8 * k, y + 10 * k))
    tail.addLine(to: at(x + 4 * k, y + 10 * k))
    tail.addLine(to: at(x - 10 * k, y + 22 * k))
    tail.closeSubpath()
    g.addPath(tail)
    g.fillPath()
    text(g, Self.feedCount(comments), at: CGPoint(x: x, y: y + 42 * k), size: 20 * k, color: white, H: H,
      centred: true, shadow: true)
    // share
    y += 104 * k
    let arrow = CGMutablePath()
    let points: [(CGFloat, CGFloat)] = [(-20, 14), (-20, -2), (4, -2), (4, -14), (24, 4), (4, 22), (4, 10), (-8, 10)]
    arrow.move(to: at(x + points[0].0 * k, y + points[0].1 * k))
    for (px, py) in points.dropFirst() { arrow.addLine(to: at(x + px * k, y + py * k)) }
    arrow.closeSubpath()
    g.addPath(arrow)
    g.fillPath()
    text(g, "シェア", at: CGPoint(x: x, y: y + 44 * k), size: 20 * k, color: white, H: H, centred: true, shadow: true)
    // handle, tags and progress
    g.setFillColor(color)
    g.fillEllipse(in: ci(CGRect(x: 28 * k, y: H - 196 * k, width: 48 * k, height: 48 * k), H))
    g.setStrokeColor(white)
    g.setLineWidth(3 * k)
    g.strokeEllipse(in: ci(CGRect(x: 28 * k, y: H - 196 * k, width: 48 * k, height: 48 * k), H))
    text(g, "@" + names[e.clip], at: CGPoint(x: 90 * k, y: H - 172 * k), size: 30 * k, color: white, H: H, shadow: true)
    text(g, "#日常の音  #オトグラシ", at: CGPoint(x: 30 * k, y: H - 118 * k), size: 24 * k,
      color: CGColor(gray: 1, alpha: 0.9), H: H, shadow: true)
    g.setFillColor(CGColor(gray: 1, alpha: 0.27))
    g.fill(ci(CGRect(x: 0, y: H - 6 * k, width: W, height: 6 * k), H))
    g.setFillColor(CGColor(gray: 1, alpha: 0.92))
    g.fill(ci(CGRect(x: 0, y: H - 6 * k, width: W * CGFloat(progress), height: 6 * k), H))
    if first { coverCard(g, W: W, H: H) }
    g.restoreGState()
  }

  /// The first frame is the cover a friend (and a feed thumbnail) sees before
  /// pressing play: whose everyday this is, and that オトグラシ made it. Kept
  /// clear of the app's own buttons at the bottom and right.
  func coverCard(_ g: CGContext, W: CGFloat, H: CGFloat) {
    let k = W / 720
    let rect = ci(CGRect(x: 40 * k, y: 160 * k, width: W - 110 * k, height: 210 * k), H)
    let ink = CGColor(red: 0.14, green: 0.11, blue: 0.10, alpha: 1)
    let coral = Self.colors[0]
    func line(_ string: String, _ font: String, _ size: CGFloat, _ color: CGColor) -> CTLine {
      CTLineCreateWithAttributedString(NSAttributedString(string: string, attributes: [
        NSAttributedString.Key(kCTFontAttributeName as String): CTFontCreateWithName(font as CFString, size, nil),
        NSAttributedString.Key(kCTForegroundColorAttributeName as String): color,
      ]))
    }
    g.saveGState()
    g.translateBy(x: rect.midX, y: rect.midY)
    g.rotate(by: 3 * .pi / 180)
    g.translateBy(x: -rect.midX, y: -rect.midY)
    g.setShadow(offset: CGSize(width: 6 * k, height: -12 * k), blur: 28 * k, color: CGColor(gray: 0, alpha: 0.4))
    g.setFillColor(CGColor(red: 0.984, green: 0.953, blue: 0.902, alpha: 0.98))
    g.addPath(CGPath(roundedRect: rect, cornerWidth: 26 * k, cornerHeight: 26 * k, transform: nil))
    g.fillPath()
    g.setShadow(offset: .zero, blur: 0, color: nil)
    let headline = "\(owner)の日常"
    var size = 104 * k
    var title = line(headline, "HiraginoSans-W6", size, ink)
    while size > 48 * k, CGFloat(CTLineGetTypographicBounds(title, nil, nil, nil)) > rect.width - 68 * k {
      size -= 2 * k
      title = line(headline, "HiraginoSans-W6", size, ink)
    }
    g.textPosition = CGPoint(x: rect.minX + 34 * k, y: rect.maxY - 26 * k - size * 0.88)
    CTLineDraw(title, g)
    let by = line("by オトグラシ", "HiraMaruProN-W4", 32 * k, coral)
    let byWidth = CGFloat(CTLineGetTypographicBounds(by, nil, nil, nil))
    g.textPosition = CGPoint(x: rect.maxX - 34 * k - byWidth, y: rect.minY + 26 * k)
    CTLineDraw(by, g)
    g.restoreGState()
  }

  // MARK: the last post lifts off as a sticker

  /// ぐんっ: the last post punches in, its scene blurs away into a flat ground
  /// and the subject is left as a white-edged sticker, which then bops through
  /// the first bar of the song as its own sound opens it.
  func stickerMoment(_ s: Int, W: CGFloat, H: CGFloat,
                     image: (MadVideoEvent, Int) async throws -> CIImage) async throws -> CIImage {
    let full = CGRect(x: 0, y: 0, width: W, height: H)
    guard let last = posts.last?.event else { return CIImage(color: backdrop()).cropped(to: full) }
    let k = W / 720
    let after = s >= introEnd
    let shown = after ? (opener ?? last) : last
    let at = min(max(s, shown.start), shown.end - 1)
    let picture = try await image(shown, at)
    let u = min(1, max(0, Double(s - (introEnd - Self.liftIn)) / Double(Self.liftIn)))
    let zoom = CGFloat(1 + 0.14 * Self.overshoot(min(1, u / 0.35)))
    let lift = after ? 1.0 : Self.easeOut((u - 0.3) / 0.7)
    let scene = cover(picture, full, H: H, zoom: zoom)
    let blurred = scene.clampedToExtent().applyingGaussianBlur(sigma: (2 + 16 * lift) * Double(k)).cropped(to: full)
    let veil = CIImage(color: backdrop()).cropped(to: full).applyingFilter("CIColorMatrix", parameters: [
      "inputAVector": CIVector(x: 0, y: 0, z: 0, w: CGFloat(0.75 * lift)),
    ])
    var out = veil.composited(over: blurred)
    var piece: CIImage
    if await hasSubject(shown.clip, image: image), let m = mask(shown, at, picture: picture, largest: true) {
      let matte = cover(m.image, full, H: H, zoom: zoom)
      let subject = scene.applyingFilter("CIBlendWithMask", parameters: [
        kCIInputBackgroundImageKey: CIImage.empty(), kCIInputMaskImageKey: matte,
      ])
      let edge = CGFloat(14 * lift) * k
      if edge > 1 {
        // grown past the frame, so the edge also closes where the subject is cut off
        let grown = matte.applyingFilter("CIMorphologyMaximum", parameters: ["inputRadius": edge])
        let white = CIImage(color: .white).cropped(to: grown.extent).applyingFilter("CIBlendWithMask", parameters: [
          kCIInputBackgroundImageKey: CIImage.empty(), kCIInputMaskImageKey: grown,
        ])
        piece = subject.composited(over: white)
      } else {
        piece = subject
      }
    } else {
      // nothing to cut out: the frame becomes a white-edged photo
      let edge = (4 + 12 * CGFloat(lift)) * k
      piece = scene.composited(over: CIImage(color: .white).cropped(to: full.insetBy(dx: -edge, dy: -edge)))
    }
    // it shrinks as it lifts off, so even a close-up leaves ground around it,
    // then pops on the downbeat and bops on each kick
    var scale = 1 - 0.3 * CGFloat(lift)
    var tilt: CGFloat = 0
    if after {
      let b = Double(s - introEnd) / 48_000
      scale *= CGFloat(0.9 + 0.1 * Self.overshoot(b / 0.3))
      let start = introEnd
      if let kick = lastOnset(s, { $0.role == "kick" && $0.start >= start }) {
        scale *= 1 + 0.05 * CGFloat(max(0, 1 - Double(s - kick.start) / 7_200))
      }
      let beat = (s - introEnd) / Self.beat
      tilt = beat == 0 ? -3 * CGFloat(min(1, b / 0.2)) : (beat % 2 == 1 ? 3 : -3)
    }
    let pivot = CGPoint(x: W / 2, y: H * 0.55)
    piece = piece.transformed(by: CGAffineTransform(translationX: -pivot.x, y: -pivot.y)
      .concatenating(CGAffineTransform(scaleX: scale, y: scale))
      .concatenating(CGAffineTransform(rotationAngle: tilt * .pi / 180))
      .concatenating(CGAffineTransform(translationX: pivot.x, y: pivot.y)))
    let shadow = CIImage(color: CIColor(red: 0, green: 0, blue: 0, alpha: 0.35 * CGFloat(lift))).cropped(to: piece.extent)
      .applyingFilter("CIBlendWithAlphaMask", parameters: [
        kCIInputBackgroundImageKey: CIImage.empty(), kCIInputMaskImageKey: piece,
      ])
      .applyingGaussianBlur(sigma: 12 * Double(k))
      .transformed(by: CGAffineTransform(translationX: 8 * k, y: -14 * k))
    out = piece.composited(over: shadow.composited(over: out))
    return out.cropped(to: full)
  }

  // MARK: tape rewind for a reverse swell

  func reversing(_ s: Int) -> MadVideoEvent? {
    events.first { $0.reverse && $0.role == "fx" && $0.active(s) }
  }

  /// The clip itself rewinding on tape: washed colour, red and blue fringes,
  /// rows wobbling and tearing at the bottom, rolling noise bars, a blinking
  /// ◀◀ and a counter running backwards. Everything grows with the swell.
  func rewind(_ e: MadVideoEvent, _ s: Int, W: CGFloat, H: CGFloat,
              image: (MadVideoEvent, Int) async throws -> CIImage,
              overlays: inout [(CGContext) -> Void]) async throws -> CIImage {
    let full = CGRect(x: 0, y: 0, width: W, height: H)
    let k = W / 720
    let u = min(1, max(0, Double(s - e.start) / Double(max(1, e.end - e.start))))
    let strength = CGFloat(0.55 + 0.45 * u)
    let t = Double(s) / 48_000
    let washed = cover(try await image(e, s), full, H: H)
      .applyingFilter("CIColorControls", parameters: ["inputSaturation": 0.65, "inputContrast": 1.15])
    // rows wobble sideways; the bottom of the picture tears to the right
    let bands = 32
    let bandHeight = H / CGFloat(bands)
    var wobbled = CIImage(color: .black).cropped(to: full)
    for band in 0..<bands {
      let top = CGFloat(band) * bandHeight
      var shift = CGFloat(sin(Double(top / k) * 0.045 + t * 55)) * 7 * strength * k
      if top > H * 0.86 { shift += (top - H * 0.86) * 0.9 * strength }
      let slice = washed.cropped(to: ci(CGRect(x: 0, y: top, width: W, height: bandHeight + 1), H))
      wobbled = slice.transformed(by: CGAffineTransform(translationX: shift, y: 0)).composited(over: wobbled)
    }
    let picture = wobbled.cropped(to: full)
    // colour fringes: red one way, blue the other
    let off = (6 + 8 * strength) * k
    let zero = CIVector(x: 0, y: 0, z: 0, w: 0)
    func channel(_ r: CGFloat, _ g: CGFloat, _ b: CGFloat) -> CIImage {
      picture.applyingFilter("CIColorMatrix", parameters: [
        "inputRVector": r > 0 ? CIVector(x: 1, y: 0, z: 0, w: 0) : zero,
        "inputGVector": g > 0 ? CIVector(x: 0, y: 1, z: 0, w: 0) : zero,
        "inputBVector": b > 0 ? CIVector(x: 0, y: 0, z: 1, w: 0) : zero,
      ])
    }
    let red = channel(1, 0, 0).transformed(by: CGAffineTransform(translationX: -off, y: 0))
    let blue = channel(0, 0, 1).transformed(by: CGAffineTransform(translationX: off, y: 0))
    var out = red.applyingFilter("CIAdditionCompositing", parameters: [kCIInputBackgroundImageKey: channel(0, 1, 0)])
      .applyingFilter("CIAdditionCompositing", parameters: [kCIInputBackgroundImageKey: blue])
      .cropped(to: full)
    // scan lines
    if let stripes = CIFilter(name: "CIStripesGenerator", parameters: [
      "inputColor0": CIColor(red: 0, green: 0, blue: 0, alpha: 0.3),
      "inputColor1": CIColor(red: 0, green: 0, blue: 0, alpha: 0),
      "inputWidth": 1.5 * k, "inputSharpness": 1,
    ])?.outputImage {
      out = stripes.transformed(by: CGAffineTransform(rotationAngle: .pi / 2)).cropped(to: full).composited(over: out)
    }
    // noise bars rolling upwards, faster as it rewinds harder
    if let random = CIFilter(name: "CIRandomGenerator")?.outputImage {
      let snow = random.transformed(by: CGAffineTransform(translationX: CGFloat(Int(t * 30) % 97) * 13, y: 0))
        .applyingFilter("CIColorMatrix", parameters: [
          "inputRVector": CIVector(x: 0.7, y: 0, z: 0, w: 0), "inputGVector": CIVector(x: 0.7, y: 0, z: 0, w: 0),
          "inputBVector": CIVector(x: 0.7, y: 0, z: 0, w: 0), "inputAVector": zero,
          "inputBiasVector": CIVector(x: 0.2, y: 0.2, z: 0.2, w: 0.65),
        ])
      for bar in 0..<3 {
        let span = Double(H / k + 200)
        let travel = (t * (700 + 500 * u) + Double(bar) * 520).truncatingRemainder(dividingBy: span)
        let top = (H + 200 * k) - CGFloat(travel) * k
        let rect = ci(CGRect(x: 0, y: top, width: W, height: (18 + 26 * CGFloat(bar)) * k), H).intersection(full)
        if !rect.isNull, rect.height > 0 { out = snow.cropped(to: rect).composited(over: out) }
      }
    }
    let back = max(0, 7.0 - Double(s - e.start) / 48_000 * 9)
    let counter = String(format: "-0:%02d:%02d.%02d", Int(back) / 60, Int(back) % 60, Int(back * 30) % 30)
    let blink = Int(t * 4) % 2 == 0
    overlays.append { g in
      let white = CGColor(gray: 1, alpha: 1)
      if blink {
        self.text(g, "◀◀", at: CGPoint(x: 40 * k, y: 102 * k), size: 76 * k, color: white, H: H, shadow: true)
      }
      self.text(g, "REW", at: CGPoint(x: 178 * k, y: 106 * k), size: 52 * k, color: white, H: H, shadow: true)
      self.text(g, counter, at: CGPoint(x: 44 * k, y: 178 * k), size: 40 * k,
        color: CGColor(gray: 1, alpha: 0.92), H: H, shadow: true)
    }
    return out.cropped(to: full)
  }
}

// MARK: - あつめる (collect)

/// Pictures for the あつめる form, kept for the whole render: each hit is a
/// still taken once, and each sound's face once.
final class CollectStillCache {
  var hits: [Int: CGImage] = [:]
  var faces: [String: CGImage] = [:]
}

/// あつめる: the sounds are collected one at a time (each on its own colour,
/// bouncing in under its name, its face then flying into a tray at the top),
/// then become lanes where every hit leaves a photo at the playhead that
/// drifts left, while the singer's lane grows and draws the tune as notes.
struct CollectFrameRenderer {
  static let bar = 90_000
  static let sampleRate: CGFloat = 48_000

  struct Entry {
    let assetId: String
    let start: Int
    let end: Int
    let eventIndex: Int
  }

  /// The collecting part: each sound's first phrase, in the order heard.
  static func entries(_ arrangement: ArrangementPayload, buildSample: Int) -> [Entry] {
    var firsts: [(String, Int, Int)] = []
    for (index, event) in arrangement.events.enumerated()
    where event.role == "phrase" && event.destinationStartSample < buildSample
      && !firsts.contains(where: { $0.0 == event.assetId }) {
      firsts.append((event.assetId, event.destinationStartSample, index))
    }
    firsts.sort { $0.1 < $1.1 }
    return firsts.enumerated().map { k, item in
      Entry(assetId: item.0, start: item.1,
        end: k + 1 < firsts.count ? firsts[k + 1].1 : buildSample, eventIndex: item.2)
    }
  }

  static func phases(_ arrangement: ArrangementPayload) -> (build: Int, song: Int) {
    let build = arrangement.sections.first { $0.energy == "mid" }?.fromBar ?? 2
    let song = arrangement.sections.first { $0.energy == "high" }?.fromBar ?? build + 3
    return (build * bar, song * bar)
  }

  static func overshoot(_ x: CGFloat) -> CGFloat {
    let t = min(max(x, 0), 1)
    let c = 1.70158 * 1.2
    return 1 + (c + 1) * pow(t - 1, 3) + c * pow(t - 1, 2)
  }

  static func pastel(_ index: Int, mix: CGFloat = 0.72) -> CGColor {
    let base = VideoRenderer.soundPalette[index % VideoRenderer.soundPalette.count]
    let c = base.components ?? [0.9, 0.9, 0.9, 1]
    return CGColor(red: c[0] + (1 - c[0]) * mix, green: c[1] + (1 - c[1]) * mix,
      blue: c[2] + (1 - c[2]) * mix, alpha: 1)
  }

  static func darker(_ index: Int, by k: CGFloat = 0.6) -> CGColor {
    let base = VideoRenderer.soundPalette[index % VideoRenderer.soundPalette.count]
    let c = base.components ?? [0.3, 0.3, 0.3, 1]
    return CGColor(red: c[0] * k, green: c[1] * k, blue: c[2] * k, alpha: 1)
  }

  /// Draws `image` to fill `rect` (cropping the overflow).
  static func fill(_ g: CGContext, _ image: CGImage, _ rect: CGRect) {
    let iw = CGFloat(image.width), ih = CGFloat(image.height)
    let scale = max(rect.width / iw, rect.height / ih)
    let size = CGSize(width: iw * scale, height: ih * scale)
    g.draw(image, in: CGRect(x: rect.midX - size.width / 2, y: rect.midY - size.height / 2,
      width: size.width, height: size.height))
  }

  static func sticker(_ g: CGContext, _ image: CGImage?, _ rect: CGRect, radius: CGFloat,
    edge: CGFloat, fallback: CGColor) {
    let path = CGPath(roundedRect: rect, cornerWidth: radius, cornerHeight: radius, transform: nil)
    g.saveGState()
    g.setShadow(offset: CGSize(width: 0, height: -edge * 0.8), blur: edge * 2.4,
      color: CGColor(gray: 0, alpha: 0.18))
    g.addPath(path); g.setFillColor(CGColor(gray: 1, alpha: 1)); g.fillPath()
    g.restoreGState()
    let inner = rect.insetBy(dx: edge, dy: edge)
    let innerRadius = max(0, radius - edge)
    g.saveGState()
    g.addPath(CGPath(roundedRect: inner, cornerWidth: innerRadius, cornerHeight: innerRadius, transform: nil))
    g.clip()
    if let image { fill(g, image, inner) } else { g.setFillColor(fallback); g.fill(inner) }
    g.restoreGState()
  }

  static func disc(_ g: CGContext, _ image: CGImage?, center: CGPoint, diameter: CGFloat,
    ring: CGColor, fallback: CGColor) {
    let rect = CGRect(x: center.x - diameter / 2, y: center.y - diameter / 2, width: diameter, height: diameter)
    g.setFillColor(ring); g.fillEllipse(in: rect)
    let inner = rect.insetBy(dx: diameter * 0.07, dy: diameter * 0.07)
    g.saveGState(); g.addEllipse(in: inner); g.clip()
    if let image { fill(g, image, inner) } else { g.setFillColor(fallback); g.fill(inner) }
    g.restoreGState()
  }

  static func text(_ g: CGContext, _ string: String, size: CGFloat, color: CGColor,
    centerX: CGFloat? = nil, x: CGFloat = 0, y: CGFloat) {
    let attrs: [NSAttributedString.Key: Any] = [
      NSAttributedString.Key(kCTFontAttributeName as String):
        CTFontCreateWithName("HiraginoSans-W6" as CFString, size, nil),
      NSAttributedString.Key(kCTForegroundColorAttributeName as String): color]
    let line = CTLineCreateWithAttributedString(NSAttributedString(string: string, attributes: attrs))
    let width = CGFloat(CTLineGetTypographicBounds(line, nil, nil, nil))
    g.textPosition = CGPoint(x: centerX.map { $0 - width / 2 } ?? x, y: y)
    CTLineDraw(line, g)
  }
}

extension VideoRenderer {
  /// とびだす: the same "who is sounding" rules as the other forms, drawn as 3D window cards.
  fileprivate func drawWindowFrame(_ frame: Int, request: VideoRenderRequestPayload,
    prepared: PreparedRenderData,
    providers: [String: SourceProvider], eventPeaks: [[Float]], renderer: WindowFrameRenderer,
    into buffer: CVPixelBuffer, width: Int, height: Int) async throws {
    let sample = frame * 1600
    let keys = prepared.windowKeys
    let active = prepared.sortedEvents.filter {
      sample >= $0.event.destinationStartSample && sample < $0.event.destinationStartSample + $0.event.durationSamples
    }
    var activeByAsset: [String: [IndexedVideoEvent]] = [:]
    for item in active { activeByAsset[item.event.assetId, default: []].append(item) }

    struct PendingWindowCard {
      let key: String
      let provider: SourceProvider
      let time: CMTime
      let frameKey: String
      let playing: Bool
      let age: Int
      let punch: CGFloat
    }
    var pending: [PendingWindowCard] = []
    pending.reserveCapacity(keys.count)
    for key in keys {
      let all = prepared.windowEventsByKey[key] ?? []
      let live = activeByAsset[key] ?? []
      guard let chosen = live.last ?? all.last(where: { $0.event.destinationStartSample <= sample }) ?? all.first,
        let provider = providers[key] else { continue }
      let event = chosen.event
      let audioIndex = chosen.originalIndex
      let peaks = audioIndex < eventPeaks.count ? eventPeaks[audioIndex] : []
      let localFrame = max(0, sample - event.destinationStartSample) / 1600
      let audible = peaks.isEmpty || (localFrame < peaks.count && peaks[localFrame] > 0.0001)
      let playing = !live.isEmpty && audible
      let age = playing ? sample - event.destinationStartSample : 48_000
      let punch = playing ? CGFloat(max(0, 1 - Double(age) / 6500)) : 0
      let timeSample = event.destinationStartSample + min(max(0, sample - event.destinationStartSample), event.durationSamples - 1)
      let time = Self.sourceTime(assetId: key, sample: timeSample, events: [event], duration: provider.duration)
      let frameKey = "\(key)@\(Int((CMTimeGetSeconds(time) * 30).rounded()))"
      pending.append(PendingWindowCard(key: key, provider: provider, time: time, frameKey: frameKey,
        playing: playing, age: age, punch: punch))
    }

    var fetchedImages = [CGImage?](repeating: nil, count: pending.count)
    try await withThrowingTaskGroup(of: (Int, CGImage).self) { group in
      for (slot, item) in pending.enumerated() {
        // Skip re-decoding & re-cropping when WindowFrameRenderer already holds this frameKey.
        if renderer.hasCachedCard(key: item.key, frameKey: item.frameKey) { continue }
        let provider = item.provider
        let time = item.time
        group.addTask {
          (slot, try await provider.image(at: time))
        }
      }
      for try await (slot, cgImage) in group {
        fetchedImages[slot] = cgImage
      }
    }

    var cards: [(key: String, image: CGImage?, frameKey: String, playing: Bool, age: Int, punch: CGFloat)] = []
    cards.reserveCapacity(pending.count)
    for (slot, item) in pending.enumerated() {
      var croppedImage: CGImage?
      if var image = fetchedImages[slot] {
        // fill a 3:4 window, keeping any crop the person chose
        let full = CGRect(x: 0, y: 0, width: image.width, height: image.height)
        var area = full
        if let crop = prepared.cropsByAssetId[item.key] {
          area = CGRect(x: CGFloat(crop.x) * full.width, y: CGFloat(crop.y) * full.height,
            width: CGFloat(crop.width) * full.width, height: CGFloat(crop.height) * full.height)
        }
        let target: CGFloat = 3.0 / 4.0
        if area.width / area.height > target {
          let w = area.height * target
          area = CGRect(x: area.midX - w / 2, y: area.minY, width: w, height: area.height)
        } else {
          let h = area.width / target
          area = CGRect(x: area.minX, y: area.midY - h / 2, width: area.width, height: h)
        }
        if let cropped = image.cropping(to: area.integral) { image = cropped }
        croppedImage = image
      }
      cards.append((key: item.key, image: croppedImage, frameKey: item.frameKey, playing: item.playing, age: item.age, punch: item.punch))
    }
    var shown: [String: String] = [:]
    for (index, key) in keys.enumerated() {
      shown[key] = String((request.video.clipNames[key] ?? "音\(index + 1)").prefix(10))
    }
    let titles = WindowTitles(owner: request.video.ownerName ?? "わたし", names: shown,
      seconds: request.arrangement.totalSamples / 48_000)
    try renderer.draw(frame: frame, arrangement: request.arrangement, titles: titles, cards: cards, into: buffer)
    try drawCaptions(request.video.captions.filter { sample >= $0.destinationStartSample && sample < $0.destinationStartSample + $0.durationSamples }, into: buffer, width: width, height: height)
  }

  fileprivate func drawCollectFrame(_ frame: Int, request: VideoRenderRequestPayload,
    providers: [String: SourceProvider], cache: CollectStillCache,
    into buffer: CVPixelBuffer, width: Int, height: Int) async throws {
    typealias R = CollectFrameRenderer
    let sample = frame * 1600
    let arrangement = request.arrangement
    let (buildSample, songSample) = R.phases(arrangement)
    let entries = R.entries(arrangement, buildSample: buildSample)
    let order = entries.map(\.assetId)
    let w = CGFloat(width), h = CGFloat(height)
    let video = arrangement.videoEvents

    func still(_ eventIndex: Int, at s: Int) async throws -> CGImage? {
      guard eventIndex < video.count, let provider = providers[video[eventIndex].assetId] else { return nil }
      let event = video[eventIndex]
      let local = event.destinationStartSample + min(max(0, s - event.destinationStartSample), max(0, event.durationSamples - 1))
      return try await provider.image(at: VideoRenderer.sourceTime(assetId: event.assetId, sample: local,
        events: [event], duration: provider.duration))
    }
    func face(_ assetId: String) async throws -> CGImage? {
      if let cached = cache.faces[assetId] { return cached }
      guard let entry = entries.first(where: { $0.assetId == assetId }) else { return nil }
      let image = try await still(entry.eventIndex, at: entry.start + 2400)
      cache.faces[assetId] = image
      return image
    }
    func hitStill(_ index: Int) async throws -> CGImage? {
      if let cached = cache.hits[index] { return cached }
      let image = try await still(index, at: video[index].destinationStartSample)
      if cache.hits.count < 160 { cache.hits[index] = image }
      return image
    }
    let names = request.video.clipNames
    func name(_ assetId: String, _ k: Int) -> String { String((names[assetId] ?? "音 \(k + 1)").prefix(10)) }

    // gather every picture first; drawing is synchronous on the locked buffer
    var current: CGImage?
    var faces: [String: CGImage] = [:]
    for id in order { faces[id] = try await face(id) }
    var hits: [(index: Int, image: CGImage?)] = []
    let k = entries.lastIndex { $0.start <= sample } ?? 0
    let collecting = sample < buildSample && !entries.isEmpty
    let singer = arrangement.events.first { $0.role == "melody" }?.assetId ?? order.first
    let playhead = w * 0.8, speed = w * 0.39 // per second
    if collecting {
      current = try await still(entries[k].eventIndex, at: sample)
    } else {
      var lastHit: [String: Int] = [:]
      for (index, event) in arrangement.events.enumerated() {
        guard event.destinationStartSample >= buildSample, event.destinationStartSample <= sample,
          order.contains(event.assetId) else { continue }
        if event.assetId == singer && sample >= songSample && event.role == "melody" { continue }
        if let last = lastHit[event.assetId], event.destinationStartSample - last < 4800 { continue }
        lastHit[event.assetId] = event.destinationStartSample
        let x = playhead - CGFloat(sample - event.destinationStartSample) / R.sampleRate * speed
        if x < w * 0.14 { continue }
        let image = try await hitStill(index)
        hits.append((index: index, image: image))
      }
    }

    CVPixelBufferLockBaseAddress(buffer, [])
    defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
    guard let base = CVPixelBufferGetBaseAddress(buffer), let g = CGContext(data: base,
      width: width, height: height, bitsPerComponent: 8, bytesPerRow: CVPixelBufferGetBytesPerRow(buffer),
      space: CGColorSpaceCreateDeviceRGB(),
      bitmapInfo: CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue)
    else { throw VideoRenderError.writerFailed }
    let white = CGColor(gray: 1, alpha: 1)
    let edge = w * 0.022

    // the tray of collected sounds along the top
    func tray(alpha: CGFloat) {
      let n = max(1, entries.count)
      let size = n <= 4 ? w * 0.13 : w * 0.105
      let gap = w * 0.03
      let x0 = (w - (CGFloat(n) * size + CGFloat(n - 1) * gap)) / 2 + size / 2
      for (j, entry) in entries.enumerated() {
        let slot = CGPoint(x: x0 + CGFloat(j) * (size + gap), y: h * 0.9)
        g.setStrokeColor(CGColor(gray: 1, alpha: 0.9 * alpha)); g.setLineWidth(w * 0.008)
        g.setFillColor(CGColor(gray: 1, alpha: 0.35 * alpha))
        let ringRect = CGRect(x: slot.x - size / 2, y: slot.y - size / 2, width: size, height: size)
        g.fillEllipse(in: ringRect); g.strokeEllipse(in: ringRect)
        let fly = entry.end - 13_440 // 0.28 s
        guard sample >= fly else { continue }
        let u = CGFloat(sample - fly) / 13_440
        var center = slot, diameter = size
        if u < 1 {
          let v = u * u * (3 - 2 * u)
          let from = CGPoint(x: w / 2, y: h * 0.42)
          center = CGPoint(x: from.x + (slot.x - from.x) * v, y: from.y + (slot.y - from.y) * v)
          diameter = size * (2.2 - 1.2 * v)
        } else {
          diameter = size * (1 + 0.15 * max(0, 1 - (u - 1) * 4))
        }
        g.saveGState(); g.setAlpha(alpha)
        R.disc(g, faces[entry.assetId], center: center, diameter: diameter, ring: white, fallback: R.pastel(j, mix: 0.3))
        g.restoreGState()
      }
    }

    if collecting {
      let entry = entries[k]
      g.setFillColor(R.pastel(k)); g.fill(CGRect(x: 0, y: 0, width: w, height: h))
      let age = CGFloat(sample - entry.start) / R.sampleRate
      let scale = R.overshoot(age / 0.3)
      let boxH = h * 0.44 * scale, boxW = min(w * 0.7, boxH * 0.78)
      let rect = CGRect(x: w / 2 - boxW / 2, y: h * 0.42 - boxH / 2, width: boxW, height: boxH)
      g.saveGState()
      g.translateBy(x: rect.midX, y: rect.midY)
      g.rotate(by: -0.06 + 0.04 * sin(age * 7))
      g.translateBy(x: -rect.midX, y: -rect.midY)
      R.sticker(g, current, rect, radius: w * 0.05, edge: edge, fallback: R.pastel(k, mix: 0.3))
      g.restoreGState()
      let pop = min(1, max(0, (age - 0.05) / 0.25))
      if pop > 0 {
        g.saveGState(); g.setAlpha(pop)
        R.text(g, name(entry.assetId, k), size: w * 0.075, color: R.darker(k, by: 0.45),
          centerX: w / 2, y: h * 0.7)
        g.restoreGState()
      }
      tray(alpha: 1)
      return
    }

    // lanes: the collected sounds become a beat that draws itself
    g.setFillColor(CGColor(red: 0.976, green: 0.976, blue: 0.976, alpha: 1))
    g.fill(CGRect(x: 0, y: 0, width: w, height: h))
    let grow: CGFloat = sample >= songSample
      ? min(1, CGFloat(sample - songSample) / (R.sampleRate * 0.4)) : 0
    let weights = order.map { $0 == singer ? 1 + 1.6 * grow : 1 }
    let top = h * 0.84, bottom = h * 0.1
    let slide = min(1, CGFloat(sample - buildSample) / (R.sampleRate * 0.35))
    let offset = (1 - slide) * h * 0.4
    var y = top - offset
    let total = weights.reduce(0, +)
    for (lane, assetId) in order.enumerated() {
      let laneH = (top - bottom) * weights[lane] / total
      let band = CGRect(x: w * 0.03, y: y - laneH + 4, width: w * 0.94, height: laneH - 8)
      g.addPath(CGPath(roundedRect: band, cornerWidth: w * 0.04, cornerHeight: w * 0.04, transform: nil))
      g.setFillColor(R.pastel(lane, mix: 0.62)); g.fillPath()
      let mid = y - laneH / 2
      // the tune, as notes on the singer's lane
      if assetId == singer && sample >= songSample {
        let notes = arrangement.events.filter {
          $0.assetId == assetId && $0.role == "melody" && $0.destinationStartSample >= songSample
            && $0.destinationStartSample <= sample && $0.targetMidiNote != nil
        }
        let pitches = notes.compactMap(\.targetMidiNote)
        let centre = pitches.isEmpty ? 60 : pitches.reduce(0, +) / Double(pitches.count)
        for note in notes {
          let on = CGFloat(note.destinationStartSample), off = on + CGFloat(note.durationSamples)
          let x0 = playhead - (CGFloat(sample) - on) / R.sampleRate * speed
          let x1 = min(playhead, playhead - (CGFloat(sample) - off) / R.sampleRate * speed)
          if x1 < w * 0.14 { continue }
          let cy = mid - CGFloat((note.targetMidiNote! - centre) / 12) * laneH * 0.3
          let playing = CGFloat(sample) >= on && CGFloat(sample) < off
          let barH = laneH * (playing ? 0.11 : 0.085)
          let rect = CGRect(x: max(w * 0.14, x0), y: cy - barH / 2,
            width: max(barH, x1 - max(w * 0.14, x0)), height: barH)
          g.addPath(CGPath(roundedRect: rect, cornerWidth: barH / 2, cornerHeight: barH / 2, transform: nil))
          g.setFillColor(playing ? white : R.darker(lane, by: 0.75)); g.fillPath()
        }
      }
      // every hit leaves a photo at the playhead that drifts left
      var level: CGFloat = 0
      for hit in hits where video[hit.index].assetId == assetId {
        let event = arrangement.events[hit.index]
        let x = playhead - CGFloat(sample - event.destinationStartSample) / R.sampleRate * speed
        let age = CGFloat(sample - event.destinationStartSample) / R.sampleRate
        let pop = R.overshoot(age / 0.18)
        if sample < event.destinationStartSample + event.durationSamples { level = 1 }
        let size = min(laneH * 0.7, assetId == singer ? w * 0.13 : w * 0.085) * pop
        var cy = mid
        if assetId == singer, let note = event.targetMidiNote { cy -= CGFloat((note - 60) / 12) * laneH * 0.2 }
        R.sticker(g, hit.image, CGRect(x: x - size / 2, y: cy - size / 2, width: size, height: size),
          radius: size * 0.18, edge: max(2, size * 0.06), fallback: R.pastel(lane, mix: 0.3))
      }
      // the lane's head: its face, swelling while it plays
      let diameter = min(laneH * 0.62, w * 0.11) * (1 + 0.16 * level)
      R.disc(g, faces[assetId], center: CGPoint(x: w * 0.085, y: mid), diameter: diameter,
        ring: white, fallback: R.pastel(lane, mix: 0.3))
      y -= laneH
    }
    g.setStrokeColor(CGColor(red: 0.2, green: 0.2, blue: 0.2, alpha: 0.35)); g.setLineWidth(w * 0.004)
    g.move(to: CGPoint(x: playhead, y: top - offset)); g.addLine(to: CGPoint(x: playhead, y: bottom - offset))
    g.strokePath()
    if slide < 1 { tray(alpha: 1 - slide) }
  }
}
