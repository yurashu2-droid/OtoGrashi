import AVFoundation
import Foundation

struct MediaValidationReport: Codable, Equatable {
  let durationUs: Int64
  let decodedFrameCount: Int
  let width: Int
  let height: Int
  let audioTrackCount: Int
  let audioDurationUs: Int64
  let frameTimestampsValid: Bool
  let colorPrimaries: String?
  let transferFunction: String?
  let yCbCrMatrix: String?
  let firstAudibleSample: Int
  let videoCueFrame: Int?
  let videoCueTimeUs: Int64?
  let audioVideoDeltaUs: Int64?
}

enum MediaValidationError: Error {
  case metricsOutsideTolerance(MediaValidationReport)
}

struct MediaValidator {
  func validate(
    url: URL,
    expectedWidth: Int,
    expectedHeight: Int,
    expectedOnsetSample: Int?,
    expectedVideoCueFrame: Int? = nil,
    expectedTotalSamples: Int = 720_000,
    expectedFPS: Int = 30,
    cancellation: CancellationToken? = nil
  ) async throws -> MediaValidationReport {
    guard [30, 60].contains(expectedFPS), [720_000, 1_440_000, 1_872_000].contains(expectedTotalSamples) else {
      throw VideoRenderError.unsupportedContract
    }
    try checkCancellation(cancellation)
    let asset = AVURLAsset(url: url)
    let duration = try await asset.load(.duration)
    let durationUs = CMTimeConvertScale(
      duration,
      timescale: 1_000_000,
      method: .roundHalfAwayFromZero
    ).value
    let videoTracks = try await asset.loadTracks(withMediaType: .video)
    let audioTracks = try await asset.loadTracks(withMediaType: .audio)
    guard videoTracks.count == 1, audioTracks.count == 1 else {
      throw VideoRenderError.sourceReadFailed
    }
    let naturalSize = try await videoTracks[0].load(.naturalSize)
    let transform = try await videoTracks[0].load(.preferredTransform)
    let formatDescriptions = try await videoTracks[0].load(.formatDescriptions)
    let colorPrimaries = colorProperty(
      kCMFormatDescriptionExtension_ColorPrimaries,
      from: formatDescriptions
    )
    let transferFunction = colorProperty(
      kCMFormatDescriptionExtension_TransferFunction,
      from: formatDescriptions
    )
    let yCbCrMatrix = colorProperty(
      kCMFormatDescriptionExtension_YCbCrMatrix,
      from: formatDescriptions
    )
    let audioTimeRange = try await audioTracks[0].load(.timeRange)
    let audioDurationUs = CMTimeConvertScale(
      audioTimeRange.duration,
      timescale: 1_000_000,
      method: .roundHalfAwayFromZero
    ).value
    let transformed = naturalSize.applying(transform)
    let width = Int(abs(transformed.width).rounded())
    let height = Int(abs(transformed.height).rounded())
    let reader = try AVAssetReader(asset: asset)
    let needsPixelDecode = expectedVideoCueFrame != nil
    let output = AVAssetReaderTrackOutput(
      track: videoTracks[0],
      outputSettings: needsPixelDecode
        ? [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA]
        : nil
    )
    output.alwaysCopiesSampleData = false
    guard reader.canAdd(output) else { throw VideoRenderError.sourceReadFailed }
    reader.add(output)
    guard reader.startReading() else { throw VideoRenderError.sourceReadFailed }
    var frames = 0
    var frameTimestampsValid = true
    var compressedTimestamps: [CMTime] = []
    if !needsPixelDecode {
      compressedTimestamps.reserveCapacity(expectedTotalSamples / (48_000 / expectedFPS))
    }
    var cueScores: [(frame: Int, timeUs: Int64, score: Int)] = []
    while let sample = output.copyNextSampleBuffer() {
      try checkCancellation(cancellation)
      guard CMSampleBufferGetNumSamples(sample) > 0 else { continue }
      let pts = CMSampleBufferGetPresentationTimeStamp(sample)
      if needsPixelDecode {
        if CMTimeCompare(pts, CMTime(value: CMTimeValue(frames), timescale: CMTimeScale(expectedFPS))) != 0 {
          frameTimestampsValid = false
        }
        if frames < expectedFPS, let pixelBuffer = CMSampleBufferGetImageBuffer(sample) {
          cueScores.append((
            frame: frames,
            timeUs: CMTimeConvertScale(
              pts,
              timescale: 1_000_000,
              method: .roundHalfAwayFromZero
            ).value,
            score: brightPixelScore(pixelBuffer)
          ))
        }
      } else {
        compressedTimestamps.append(pts)
      }
      frames += 1
    }
    guard reader.status == .completed else { throw VideoRenderError.sourceReadFailed }
    if !needsPixelDecode {
      // Compressed H.264 packets may arrive in decode order (B-frames) and carry a constant
      // edit-list/CTTS start offset (e.g. +1..2 frames) that a decoder normally strips.
      // Sort by PTS and verify strict frame spacing relative to the first presentation timestamp.
      compressedTimestamps.sort { CMTimeCompare($0, $1) < 0 }
      if let origin = compressedTimestamps.first {
        let maxEditListOffset = CMTime(value: 4, timescale: CMTimeScale(expectedFPS))
        if CMTimeCompare(origin, .zero) < 0 || CMTimeCompare(origin, maxEditListOffset) > 0 {
          frameTimestampsValid = false
        } else {
          for (index, pts) in compressedTimestamps.enumerated() {
            let expected = CMTimeAdd(origin, CMTime(value: CMTimeValue(index), timescale: CMTimeScale(expectedFPS)))
            if CMTimeCompare(pts, expected) != 0 {
              frameTimestampsValid = false
              break
            }
          }
        }
      }
    }

    try checkCancellation(cancellation)
    let pcmReader = NativePCMReader()
    let range = try pcmReader.trackRange(url: url)
    guard let firstAudible = try pcmReader.firstAudibleSample(
      url: url,
      startSample: range.startSample,
      durationSamples: min(expectedTotalSamples, range.endSample - range.startSample),
      cancellation: cancellation
    ) else {
      throw VideoRenderError.sourceReadFailed
    }
    let cue = cueScores.max { left, right in left.score < right.score }
    let onsetTimeUs = Int64(firstAudible) * 1_000_000 / 48_000
    let syncDelta = cue.map { abs($0.timeUs - onsetTimeUs) }
    let report = MediaValidationReport(
      durationUs: durationUs,
      decodedFrameCount: frames,
      width: width,
      height: height,
      audioTrackCount: audioTracks.count,
      audioDurationUs: audioDurationUs,
      frameTimestampsValid: frameTimestampsValid,
      colorPrimaries: colorPrimaries,
      transferFunction: transferFunction,
      yCbCrMatrix: yCbCrMatrix,
      firstAudibleSample: firstAudible,
      videoCueFrame: cue?.frame,
      videoCueTimeUs: cue?.timeUs,
      audioVideoDeltaUs: syncDelta
    )
    guard durationUs == Int64(expectedTotalSamples) * 1_000_000 / 48_000,
      frames == expectedTotalSamples / (48_000 / expectedFPS),
      width == expectedWidth,
      height == expectedHeight,
      audioDurationUs == Int64(expectedTotalSamples) * 1_000_000 / 48_000,
      frameTimestampsValid,
      colorPrimaries == "ITU_R_709_2",
      transferFunction == "ITU_R_709_2",
      yCbCrMatrix == "ITU_R_709_2",
      expectedOnsetSample.map({ abs(firstAudible - $0) <= 1_600 }) ?? true,
      expectedVideoCueFrame.map({ cue?.frame == $0 }) ?? true,
      syncDelta.map({ $0 <= 33_334 }) ?? true
    else { throw MediaValidationError.metricsOutsideTolerance(report) }
    return report
  }

  private func checkCancellation(_ cancellation: CancellationToken?) throws {
    if Task.isCancelled || cancellation?.isCancelled == true {
      throw VideoRenderError.cancelled
    }
  }

  private func colorProperty(
    _ key: CFString,
    from formatDescriptions: [CMFormatDescription]
  ) -> String? {
    guard let description = formatDescriptions.first,
      let rawExtensions = CMFormatDescriptionGetExtensions(description)
    else { return nil }
    let extensions = rawExtensions as NSDictionary
    return extensions.object(forKey: key) as? String
  }

  private func brightPixelScore(_ buffer: CVPixelBuffer) -> Int {
    CVPixelBufferLockBaseAddress(buffer, .readOnly)
    defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
    guard let base = CVPixelBufferGetBaseAddress(buffer) else { return 0 }
    let width = CVPixelBufferGetWidth(buffer)
    let height = CVPixelBufferGetHeight(buffer)
    let rowBytes = CVPixelBufferGetBytesPerRow(buffer)
    let bytes = base.assumingMemoryBound(to: UInt8.self)
    var score = 0
    for y in stride(from: 0, to: height, by: 8) {
      for x in stride(from: 0, to: width, by: 8) {
        let offset = y * rowBytes + x * 4
        if bytes[offset] > 220, bytes[offset + 1] > 220, bytes[offset + 2] > 220 {
          score += 1
        }
      }
    }
    return score
  }
}
