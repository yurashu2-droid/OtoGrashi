import AVFoundation
import Speech

/// Only the selected range enters Speech. Never fall back to a network task.
enum LocalLyrics {
  enum Failure: Error { case unavailable }

  static func recognize(url: URL, start: Int, count: Int) async throws -> [[String: Any]] {
    guard let recognizer = SFSpeechRecognizer(locale: Locale(identifier: "ja-JP")),
          recognizer.supportsOnDeviceRecognition else { throw Failure.unavailable }
    var status = SFSpeechRecognizer.authorizationStatus()
    if status == .notDetermined {
      status = await withCheckedContinuation { continuation in
        SFSpeechRecognizer.requestAuthorization { continuation.resume(returning: $0) }
      }
    }
    guard status == .authorized else { throw Failure.unavailable }
    let samples = try NativePCMReader().readTimeline(
      url: url, startSample: start, durationSamples: count).samples
    let lead = 7_200
    let size = AVAudioFrameCount(lead + samples.count + 14_400)
    guard let format = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1),
          let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: size),
          let channel = buffer.floatChannelData?[0] else { throw Failure.unavailable }
    buffer.frameLength = size
    channel.update(repeating: 0, count: Int(size))
    samples.withUnsafeBufferPointer { src in
      if let base = src.baseAddress { channel.advanced(by: lead).update(from: base, count: src.count) }
    }
    let segments = await Session().run(recognizer, buffer)
    return segments.prefix(128).compactMap { segment -> [String: Any]? in
      guard segment.timestamp.isFinite, segment.duration.isFinite else { return nil }
      let a = Int((min(16, max(0, segment.timestamp)) * 48_000).rounded()) - lead
      let b = a + Int((min(16, max(0, segment.duration)) * 48_000).rounded())
      let lo = max(0, a), hi = min(count, b)
      guard lo < hi else { return nil }
      return ["start": start + lo, "duration": hi - lo, "text": segment.substring]
    }
  }

  /// Serialize final result, failure and timeout so only one resumes the caller.
  @MainActor private final class Session {
    private var task: SFSpeechRecognitionTask?
    private var continuation: CheckedContinuation<[SFTranscriptionSegment], Never>?
    private var recognizer: SFSpeechRecognizer?

    func run(_ recognizer: SFSpeechRecognizer, _ buffer: AVAudioPCMBuffer) async -> [SFTranscriptionSegment] {
      self.recognizer = recognizer
      let request = SFSpeechAudioBufferRecognitionRequest()
      request.requiresOnDeviceRecognition = true
      request.shouldReportPartialResults = false
      request.taskHint = .dictation
      return await withCheckedContinuation { continuation in
        self.continuation = continuation
        task = recognizer.recognitionTask(with: request) { result, error in
          guard result?.isFinal == true || error != nil else { return }
          DispatchQueue.main.async { self.finish(result?.bestTranscription.segments ?? []) }
        }
        request.append(buffer)
        request.endAudio()
        DispatchQueue.main.asyncAfter(deadline: .now() + 10) { [weak self] in self?.finish([]) }
      }
    }

    private func finish(_ words: [SFTranscriptionSegment]) {
      guard let pending = continuation else { return }
      continuation = nil
      task?.cancel()
      task = nil
      recognizer = nil
      pending.resume(returning: words)
    }
  }
}
