import AVFoundation
import CoreImage
import CoreText
import UIKit
import XCTest
@testable import Runner

final class VideoRendererTests: XCTestCase {
  func testBackgroundAttemptCancellationDoesNotCancelTheWholeExport() {
    let export = CancellationToken(operationId: "export")
    let expiredAttempt = CancellationToken(operationId: "export", parent: export)
    let context = VideoRenderContext(cancellation: expiredAttempt)
    XCTAssertFalse(context.wasInterrupted)
    context.cancelInterruptedAttempt()
    XCTAssertTrue(context.wasInterrupted)
    XCTAssertTrue(expiredAttempt.isCancelled)
    XCTAssertFalse(export.isCancelled)
    let retry = CancellationToken(operationId: "export", parent: export)
    XCTAssertFalse(retry.isCancelled)
    export.cancel()
    XCTAssertTrue(retry.isCancelled)
    XCTAssertTrue(CancellationToken(operationId: "export", parent: export).isCancelled)
  }

  @MainActor
  func testBackgroundExpirationEndsLeaseOnceAndCancelsOnlyTheAttempt() {
    let export = CancellationToken(operationId: "export")
    let attempt = CancellationToken(operationId: "export", parent: export)
    let center = NotificationCenter()
    let context = VideoRenderContext()
    var expiration: (@MainActor @Sendable () -> Void)?
    var ends: [UIBackgroundTaskIdentifier] = []
    let id = UIBackgroundTaskIdentifier(rawValue: 42)
    let activity = BackgroundRenderActivity(
      operationId: "export", cancellation: attempt, context: context, center: center,
      initiallyBackgrounded: false,
      beginTask: { _, handler in expiration = handler; return id },
      endTask: { ends.append($0) }
    )
    center.post(name: UIApplication.willResignActiveNotification, object: nil)
    XCTAssertTrue(context.usesSoftwareRenderer)
    center.post(name: UIApplication.didBecomeActiveNotification, object: nil)
    XCTAssertFalse(context.usesSoftwareRenderer)
    center.post(name: UIApplication.didEnterBackgroundNotification, object: nil)
    XCTAssertTrue(context.usesSoftwareRenderer)
    XCTAssertFalse(attempt.isCancelled)
    expiration?()
    activity.end()
    expiration?()
    XCTAssertEqual(ends, [id])
    XCTAssertTrue(activity.wasInterrupted)
    XCTAssertTrue(attempt.isCancelled)
    XCTAssertFalse(export.isCancelled)
    // End removes lifecycle observers, so a finished attempt cannot affect a retry.
    center.post(name: UIApplication.didBecomeActiveNotification, object: nil)
    XCTAssertTrue(context.usesSoftwareRenderer)
  }

  @MainActor
  func testBackgroundLeaseDenialDefersOnlyWhenTheAppLeavesForeground() {
    for initiallyBackgrounded in [false, true] {
      let token = CancellationToken(operationId: "denied")
      let center = NotificationCenter()
      let activity = BackgroundRenderActivity(
        operationId: "denied", cancellation: token, context: VideoRenderContext(),
        center: center, initiallyBackgrounded: initiallyBackgrounded,
        beginTask: { _, _ in .invalid }, endTask: { _ in XCTFail("Invalid lease must not be ended") }
      )
      XCTAssertEqual(token.isCancelled, initiallyBackgrounded)
      if !initiallyBackgrounded {
        center.post(name: UIApplication.didEnterBackgroundNotification, object: nil)
      }
      XCTAssertTrue(token.isCancelled)
      XCTAssertTrue(activity.wasInterrupted)
      activity.end()
    }
  }

  @MainActor
  func testReturningFromBackgroundDoesNotRetryAnOrdinaryRenderFailure() {
    let token = CancellationToken(operationId: "ordinary-failure")
    let center = NotificationCenter()
    let activity = BackgroundRenderActivity(
      operationId: token.operationId, cancellation: token, context: VideoRenderContext(),
      center: center, initiallyBackgrounded: false,
      beginTask: { _, _ in UIBackgroundTaskIdentifier(rawValue: 44) }, endTask: { _ in }
    )
    center.post(name: UIApplication.didEnterBackgroundNotification, object: nil)
    center.post(name: UIApplication.didBecomeActiveNotification, object: nil)
    // A writer failure cancels the attempt too; cancellation alone is not an OS interruption.
    token.cancel()
    XCTAssertFalse(activity.wasInterrupted)
    activity.end()
  }

  @MainActor
  func testCompletedBackgroundLeaseIsReleasedWithoutCancellingTheExport() {
    let token = CancellationToken(operationId: "completed")
    var expiration: (@MainActor @Sendable () -> Void)?
    var ended = 0
    let activity = BackgroundRenderActivity(
      operationId: "completed", cancellation: token, context: VideoRenderContext(),
      center: NotificationCenter(), initiallyBackgrounded: false,
      beginTask: { _, handler in expiration = handler; return UIBackgroundTaskIdentifier(rawValue: 43) },
      endTask: { _ in ended += 1 }
    )
    activity.end()
    activity.end()
    expiration?()
    XCTAssertEqual(ended, 1)
    XCTAssertFalse(token.isCancelled)
    XCTAssertFalse(activity.wasInterrupted)
  }

  func testBackgroundSoftwareContextRendersTheSameMADImage() throws {
    let context = VideoRenderContext()
    let bounds = CGRect(x: 0, y: 0, width: 8, height: 8)
    let colorSpace = try XCTUnwrap(CGColorSpace(name: CGColorSpace.itur_709))
    let source = CIImage(color: CIColor(red: 0.45, green: 0.2, blue: 0.1, alpha: 1))
      .cropped(to: bounds)
    let image = MadDirector.encodedBrightness(source, factor: 0.7, whiteMix: 0.1)
    func pixel(backgrounded: Bool) throws -> [UInt8] {
      var buffer: CVPixelBuffer?
      XCTAssertEqual(CVPixelBufferCreate(nil, 8, 8, kCVPixelFormatType_32BGRA,
        [kCVPixelBufferIOSurfacePropertiesKey as String: [:]] as CFDictionary, &buffer), kCVReturnSuccess)
      let output = try XCTUnwrap(buffer)
      context.setBackgrounded(backgrounded)
      context.render(image, to: output, bounds: bounds, colorSpace: colorSpace)
      CVPixelBufferLockBaseAddress(output, .readOnly)
      defer { CVPixelBufferUnlockBaseAddress(output, .readOnly) }
      let bytes = try XCTUnwrap(CVPixelBufferGetBaseAddress(output)).assumingMemoryBound(to: UInt8.self)
      return Array(UnsafeBufferPointer(start: bytes, count: 4))
    }
    let hardware = try pixel(backgrounded: false)
    let software = try pixel(backgrounded: true)
    XCTAssertEqual(software[3], 255)
    for channel in 0..<3 {
      XCTAssertGreaterThan(software[channel], 0)
      XCTAssertLessThanOrEqual(abs(Int(hardware[channel]) - Int(software[channel])), 2)
    }
  }

  func testBackgroundSoftwareRendererWritesAValidatedMovie() async throws {
    let request = try decodeRequest(quality: "preview", layout: "buildUp")
    let output = temporaryURL("background-software.mp4")
    defer { try? FileManager.default.removeItem(at: output) }
    let context = VideoRenderContext()
    context.setBackgrounded(true)
    let report = try await VideoRenderer(
      audioRenderer: AudioRenderer(accompanimentGain: 0), context: context
    ).render(
      request: request,
      assets: ["tap": fixtureURL("synthetic-tap.mp4"), "sustain": fixtureURL("synthetic-sustain.mp4"),
        "texture": fixtureURL("synthetic-texture.mp4")],
      outputURL: output, cancellation: CancellationToken(operationId: request.operationId)
    )
    XCTAssertEqual(report.frameCount, 450)
    let validation = try await MediaValidator().validate(
      url: output, expectedWidth: 360, expectedHeight: 640, expectedOnsetSample: nil
    )
    XCTAssertEqual(validation.durationUs, 15_000_000)
    XCTAssertEqual(validation.audioTrackCount, 1)
  }

  func testMadBrightnessMatchesEncodedRGBAndPreservesAlpha() throws {
    let rect = CGRect(x: 0, y: 0, width: 1, height: 1)
    let bt709 = try XCTUnwrap(CGColorSpace(name: CGColorSpace.itur_709))
    let linear = try XCTUnwrap(CGColorSpace(name: CGColorSpace.extendedLinearSRGB))
    let context = CIContext(options: [.workingColorSpace: linear])
    func pixel(_ image: CIImage) -> [UInt8] {
      var bytes = [UInt8](repeating: 0, count: 4)
      bytes.withUnsafeMutableBytes { storage in
        context.render(image, toBitmap: storage.baseAddress!, rowBytes: 4,
          bounds: rect, format: .RGBA8, colorSpace: bt709)
      }
      return bytes
    }
    for value in [CGFloat(0.04), 0.45, 0.82] {
      let source = CIImage(color: CIColor(red: value, green: value, blue: value, alpha: 1))
        .cropped(to: rect)
      let original = pixel(source)
      for factor in [CGFloat(0.45), 0.7, 0.75, 0.85, 1.18] {
        let changed = pixel(MadDirector.encodedBrightness(source, factor: factor))
        for channel in 0..<3 {
          XCTAssertLessThanOrEqual(abs(Int(changed[channel]) -
            min(255, Int((Double(original[channel]) * Double(factor)).rounded()))), 2)
        }
        XCTAssertEqual(changed[3], original[3])
      }
      let flashed = pixel(MadDirector.encodedBrightness(source, factor: 1, whiteMix: 0.6))
      XCTAssertLessThanOrEqual(abs(Int(flashed[0]) -
        Int((Double(original[0]) * 0.4 + 255 * 0.6).rounded())), 2)
    }
    let translucent = CIImage(color: CIColor(red: 0.45, green: 0.2, blue: 0.1, alpha: 0.5))
      .cropped(to: rect)
    let original = pixel(translucent)
    let changed = pixel(MadDirector.encodedBrightness(translucent, factor: 0.45))
    XCTAssertEqual(changed[3], original[3])
    XCTAssertTrue(changed[0] < original[0])
  }

  /// Every mode, the 1080p movie and the rotated/HDR sources are rendered on
  /// main, pull requests and manual runs (OTO_FULL_CHECKS=1). Ordinary pushes
  /// render a representative subset so a check stays within a few minutes.
  private var fullChecks: Bool {
    ProcessInfo.processInfo.environment["OTO_FULL_CHECKS"] == "1"
  }

  func testVideoUsesTheSameLoopAndReverseSourceClockAsAudio() throws {
    for reverse in [false, true] {
      let event = VideoEventPayload(assetId: "voice", destinationStartSample: 12_000,
        durationSamples: 96_000,
        sourceVideoStartTime: RationalTimePayload(numerator: 24_000, denominator: 48_000),
        crop: NormalizedCropPayload(x: 0, y: 0, width: 1, height: 1), loopMode: .loop,
        sourceDurationSamples: 9_600, reverse: reverse, mirror: true)
      for offset in [0, 1_600, 9_599, 9_600, 38_000, 95_999] {
        let actual = VideoRenderer.sourceTime(assetId: "voice", sample: 12_000 + offset,
          events: [event], duration: CMTime(seconds: 6, preferredTimescale: 48_000))
        let mapped = 24_000 + EverydayAudioDSP.sourceOffset(outputOffset: offset,
          sourceCount: 9_600, reverse: reverse)
        XCTAssertEqual(CMTimeGetSeconds(actual), Double(mapped) / 48_000, accuracy: 1e-8)
      }
      let range = try XCTUnwrap(VideoRenderer.sourceRangesByAsset(videoEvents: [event])["voice"]?.first)
      XCTAssertEqual(CMTimeGetSeconds(range.duration), 0.2, accuracy: 1e-8)
    }
  }

  func testSixAudibleVideosHaveSixInBoundsPanels() {
    for layout in [VideoLayoutPayload.buildUp, .stacked, .sequentialFocus, .photoDump] {
      let panels = VideoRenderer.targetRects(count: 6, layout: layout, width: 360, height: 640)
      XCTAssertEqual(panels.count, 6)
      XCTAssertTrue(panels.allSatisfy { CGRect(x: 0, y: 0, width: 360, height: 640).contains($0) })
    }
  }

  func testRealDartEverydayTimelineRendersAsSynchronizedMADVideo() async throws {
    let directory = try evidenceDirectory()
    let requestURL = directory.appendingPathComponent("everyday-mad-request.json")
    guard FileManager.default.fileExists(atPath: requestURL.path) else {
      throw XCTSkip("Run flutter test test/domain/everyday_native_fixture_test.dart before native tests.")
    }
    let request = try JSONDecoder().decode(VideoRenderRequestPayload.self, from: Data(contentsOf: requestURL))
    let output = temporaryURL("everyday-mad.mp4")
    defer { try? FileManager.default.removeItem(at: output) }
    let report = try await VideoRenderer(audioRenderer: AudioRenderer(accompanimentGain: 0)).render(
      request: request,
      assets: ["tap": fixtureURL("synthetic-tap.mp4"), "sustain": fixtureURL("synthetic-sustain.mp4"),
        "texture": fixtureURL("synthetic-texture.mp4")], outputURL: output,
      cancellation: CancellationToken(operationId: "everyday-mad"))
    XCTAssertEqual(report.frameCount, 450)
    let asset = AVURLAsset(url: output)
    let duration = try await asset.load(.duration)
    let tracks = try await asset.loadTracks(withMediaType: .audio)
    XCTAssertEqual(CMTimeGetSeconds(duration), 15, accuracy: 0.034)
    XCTAssertEqual(tracks.count, 1)
    try preserveMovie(output, name: "everyday-mad")
  }

  func testMadBackingBarsAlwaysShowOneFullFramePicture() {
    for seed in 0..<24 {
      for (total, bars) in [(1_440_000, [5, 7, 9, 11]), (720_000, [3, 5])] {
        let plan = MadDirector.planShots(total: total, seed: seed, sections: [], soloBars: Set(bars))
        for bar in bars {
          let shot = plan.first { $0.start <= bar * 90_000 && bar * 90_000 < $0.end }?.shot
          XCTAssertTrue(shot.map { MadDirector.solo.contains($0) } ?? false, "seed \(seed) bar \(bar) \(String(describing: shot))")
        }
      }
    }
  }

  func testPerformancePanelsStayOnCanvas() {
    for mode in ["mosaic", "vinyl", "sampler", "voiceLead", "neonTune", "loopStation"] {
      for count in 1...18 {
        let panels = VideoRenderer.performanceRects(count: count, mode: mode, width: 360, height: 640)
        XCTAssertEqual(panels.count, count)
        XCTAssertTrue(panels.allSatisfy { $0.width > 0 && $0.height > 0 &&
          CGRect(x: 0, y: 0, width: 360, height: 640).contains($0) }, "\(mode) \(count)")
      }
    }
  }

  func testPerformanceModesRenderWithProductionValidation() async throws {
    let focused = ProcessInfo.processInfo.environment["OTO_PERFORMANCE_RENDER"] == "1"
    let directory = try evidenceDirectory()
    let modes = focused ? ["sampler", "voiceLead", "neonTune", "loopStation"] : fullChecks
      ? ["mad", "lyricMad", "lyricSix", "collect", "mosaic", "vinyl", "sampler", "voiceLead", "neonTune", "loopStation"]
      : ["mad", "lyricMad", "collect", "mosaic"]
    print("MAD_CHECK full=\(fullChecks) modes=\(modes)")
    for mode in modes {
      let requestURL = directory.appendingPathComponent("native-\(mode).json")
      // Missing fixtures are a failure, not a silently skipped feature test.
      let request = try JSONDecoder().decode(VideoRenderRequestPayload.self, from: Data(contentsOf: requestURL))
      let output = temporaryURL("performance-\(mode).mp4")
      defer { try? FileManager.default.removeItem(at: output) }
      let report = try await VideoRenderer(audioRenderer: AudioRenderer(accompanimentGain: 0)).render(
        request: request,
        assets: ["tap": fixtureURL("synthetic-tap.mp4"), "sustain": fixtureURL("synthetic-sustain.mp4"),
          "texture": fixtureURL("synthetic-texture.mp4")], outputURL: output,
        cancellation: CancellationToken(operationId: request.operationId))
      XCTAssertEqual(report.frameCount, request.arrangement.totalSamples / 1600)
      let validation = try await MediaValidator().validate(url: output, expectedWidth: 360,
        expectedHeight: 640, expectedOnsetSample: nil, expectedTotalSamples: request.arrangement.totalSamples)
      XCTAssertEqual(validation.durationUs, Int64(request.arrangement.totalSamples) * 1_000_000 / 48_000)
      try preserveMovie(output, name: "performance-\(mode)")
      try preserveReport(validation, name: "performance-\(mode)")
    }
  }

  /// Every move of 文字MV, with a face held close, a thing on a table and a
  /// view with nobody in it, drawn from the requests Dart really writes.
  func testEveryLyricMoveDrawsLettersAroundThePicture() async throws {
    XCTAssertEqual(CTFontCopyPostScriptName(LyricDirector.displayFont) as String,
      "DelaGothicOne-Regular", "the bundled typeface must be found")
    let directory = try evidenceDirectory()
    let context = VideoRenderContext()
    let figures: [(name: String, box: CGRect?)] = [
      ("face", CGRect(x: 190, y: 0, width: 700, height: 1_920)),
      ("thing", CGRect(x: 240, y: 560, width: 600, height: 420)), ("view", nil),
    ]
    var moves = Set<LyricDirector.Move>()
    var sheet: [CGImage] = []
    for name in ["lyricMad", "lyricSix"] {
      let url = directory.appendingPathComponent("native-\(name).json")
      let request = try JSONDecoder().decode(VideoRenderRequestPayload.self, from: Data(contentsOf: url))
      for figure in figures {
        let director = try LyricDirector(request, context: context, masker: { _ in
          figure.box.map { Self.oval($0) }
        })
        let picture: LyricDirector.Picture = { event, _ in Self.portrait(event.clip, figure.box) }
        try await director.prepare(picture)
        XCTAssertEqual(director.scenes.map(\.start), director.scenes.map(\.start).sorted())
        for scene in director.scenes {
          let unit = try XCTUnwrap(scene.units.last)
          let final = try XCTUnwrap(unit.on.last)
          let settled = min(final + 0.2, scene.end - 0.04)
          var made: CVPixelBuffer?
          CVPixelBufferCreate(nil, 360, 640, kCVPixelFormatType_32BGRA,
            [kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any]()] as CFDictionary, &made)
          let buffer = try XCTUnwrap(made)
          let sample = Int(settled * 48_000)
          XCTAssertEqual(director.scene(at: sample).start, scene.start, accuracy: 1e-9)
          try await director.draw(sample, into: buffer, image: picture)
          let label = "\(name) \(figure.name) \(scene.move) \(String(unit.chars)) at \(settled)"
          let colors = LyricDirector.palette[scene.hue % LyricDirector.palette.count]
          let ink = Self.share(of: scene.move == .raw ? LyricDirector.Tint(0xffffff) : colors.ink, in: buffer)
          let ground = Self.share(of: colors.ground, in: buffer)
          switch scene.move {
          case .raw: XCTAssertGreaterThan(ink, 0.001, label)
          case .window: XCTAssertTrue((0.05...0.95).contains(ground), "\(label) ground \(ground)")
          case .rows:
            // voices sharing the screen bring their own colours
            let bands = LyricDirector.palette.map { Self.share(of: $0.ground, in: buffer) }
            XCTAssertGreaterThan(bands.reduce(0, +), 0.1, label)
          default: XCTAssertTrue((0.03...0.85).contains(ink), "\(label) ink \(ink)")
          }
          if moves.insert(scene.move).inserted || sheet.count < 60 {
            let image = CIImage(cvPixelBuffer: buffer)
            if let drawn = CIContext().createCGImage(image, from: image.extent) { sheet.append(drawn) }
          }
        }
      }
    }
    XCTAssertEqual(moves, Set(LyricDirector.Move.allCases))
    let rows = (sheet.count + 11) / 12
    let page = UIGraphicsImageRenderer(size: CGSize(width: 12 * 150, height: rows * 267)).image { _ in
      for (i, image) in sheet.enumerated() {
        UIImage(cgImage: image).draw(in: CGRect(x: i % 12 * 150, y: i / 12 * 267, width: 148, height: 265))
      }
    }
    try page.jpegData(compressionQuality: 0.85)?.write(to: directory.appendingPathComponent("lyric-moves.jpg"))
  }

  func testThePlaceBehindACutOutKeepsItsOwnColours() throws {
    let url = try evidenceDirectory().appendingPathComponent("native-lyricMad.json")
    let request = try JSONDecoder().decode(VideoRenderRequestPayload.self, from: Data(contentsOf: url))
    let director = try LyricDirector(request)
    let full = CGRect(x: 0, y: 0, width: 1_080, height: 1_920)
    let sky = CIImage(color: CIColor(red: 0.9, green: 0.1, blue: 0.1))
      .cropped(to: CGRect(x: 0, y: 960, width: 1_080, height: 960))
    let someone = CIImage(color: CIColor(red: 0.1, green: 0.9, blue: 0.1))
      .cropped(to: CGRect(x: 340, y: 400, width: 400, height: 1_100))
    let picture = someone.composited(over: sky.composited(over:
      CIImage(color: CIColor(red: 0.1, green: 0.1, blue: 0.9)))).cropped(to: full)
    let mask = MadMask(image: CIImage(color: .white).cropped(to: someone.extent), box: someone.extent,
      rowsFilled: 1, coverage: 0.2)
    let plate = director.background(picture, mask).plate
    XCTAssertEqual(plate.extent, full)
    for (y, channel) in [(1_300, 0), (600, 2)] {
      var pixel = [UInt8](repeating: 0, count: 4)
      CIContext().render(plate, toBitmap: &pixel, rowBytes: 4,
        bounds: CGRect(x: 540, y: y, width: 1, height: 1), format: .RGBA8,
        colorSpace: CGColorSpaceCreateDeviceRGB())
      XCTAssertGreaterThan(pixel[channel], 150, "height \(y): \(pixel)")
      XCTAssertLessThan(pixel[1], 90, "nobody is left at height \(y): \(pixel)")
    }
  }

  private static func oval(_ box: CGRect) -> MadMask {
    let round = CIFilter(name: "CIRadialGradient", parameters: [
      "inputCenter": CIVector(x: 0, y: 0), "inputRadius0": 98, "inputRadius1": 100,
      "inputColor0": CIColor.white, "inputColor1": CIColor.black,
    ])!.outputImage!.transformed(by: CGAffineTransform(scaleX: box.width / 200, y: box.height / 200)
      .concatenating(CGAffineTransform(translationX: box.midX, y: box.midY)))
    return MadMask(image: round.cropped(to: box), box: box, rowsFilled: 1, coverage: 0.4)
  }

  /// A mild room with a skin-coloured oval in it: enough to see what goes where.
  private static func portrait(_ clip: Int, _ box: CGRect?) -> CIImage {
    let full = CGRect(x: 0, y: 0, width: 1_080, height: 1_920)
    let room = CIFilter(name: "CICheckerboardGenerator", parameters: [
      "inputCenter": CIVector(x: 0, y: 0), "inputWidth": 240, "inputSharpness": 1,
      "inputColor0": CIColor(red: 0.45, green: 0.5, blue: 0.4 + 0.15 * CGFloat(clip % 3)),
      "inputColor1": CIColor(red: 0.62, green: 0.6, blue: 0.5),
    ])!.outputImage!.cropped(to: full)
    guard let box else { return room }
    return CIImage(color: CIColor(red: 0.85, green: 0.62, blue: 0.5)).cropped(to: box)
      .applyingFilter("CIBlendWithMask", parameters: [
        kCIInputBackgroundImageKey: room, kCIInputMaskImageKey: oval(box).image,
      ]).cropped(to: full)
  }

  private static func share(of tint: LyricDirector.Tint, in buffer: CVPixelBuffer) -> Double {
    CVPixelBufferLockBaseAddress(buffer, .readOnly)
    defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
    let width = CVPixelBufferGetWidth(buffer), height = CVPixelBufferGetHeight(buffer)
    let base = CVPixelBufferGetBaseAddress(buffer)!.assumingMemoryBound(to: UInt8.self)
    let row = CVPixelBufferGetBytesPerRow(buffer)
    let want = [tint.b, tint.g, tint.r].map { Int(($0 * 255).rounded()) }
    var count = 0
    for y in stride(from: 0, to: height, by: 2) {
      for x in stride(from: 0, to: width, by: 2) {
        let p = base + y * row + x * 4
        if abs(Int(p[0]) - want[0]) <= 12, abs(Int(p[1]) - want[1]) <= 12,
          abs(Int(p[2]) - want[2]) <= 12 { count += 1 }
      }
    }
    return Double(count * 4) / Double(width * height)
  }

  private enum ProducerFailure: Error, Equatable { case audio }

  func testProducerErrorPrecedencePreservesFailuresButNotCancellationArtifacts() {
    let primary = VideoRenderError.cancelled

    XCTAssertEqual(
      VideoRenderer.preferredProducerError(primary: primary, audio: ProducerFailure.audio)
        as? ProducerFailure,
      .audio
    )
    XCTAssertEqual(
      VideoRenderer.preferredProducerError(primary: primary, audio: VideoRenderError.cancelled)
        as? VideoRenderError,
      .cancelled
    )
    XCTAssertEqual(
      VideoRenderer.preferredProducerError(primary: primary, audio: CancellationError())
        as? VideoRenderError,
      .cancelled
    )
  }

  func testWriterProgressWatchdogTracksEitherProducerAndDetectsAFullStall() {
    var now: UInt64 = 0
    let progress = VideoWriterProgress(now: { now })
    var stalled = false
    let watchdog = VideoWriterWatchdog(progress: progress) { stalled = true }

    XCTAssertFalse(watchdog.check())
    now = VideoWriterProgress.watchdogNanoseconds
    XCTAssertTrue(watchdog.check())
    XCTAssertTrue(stalled)

    // A successful append from either producer resets the aggregate watchdog.
    now = 0
    let activeProgress = VideoWriterProgress(now: { now })
    var activeStalled = false
    let activeWatchdog = VideoWriterWatchdog(progress: activeProgress) {
      activeStalled = true
    }
    now = VideoWriterProgress.watchdogNanoseconds - 1
    activeProgress.markProgress()
    now += VideoWriterProgress.watchdogNanoseconds - 1
    XCTAssertFalse(activeWatchdog.check())
    now += 2
    XCTAssertTrue(activeWatchdog.check())
    XCTAssertTrue(activeStalled)

    // A frozen writer fires once, so cancellation/drain can be coordinated once.
    XCTAssertTrue(activeWatchdog.check())
    XCTAssertTrue(activeStalled)

    now = 0
    progress.markProgress()
    XCTAssertTrue(watchdog.check())
  }

  func testSourceTimestampIgnoresZeroSampleMarkerButRejectsInvalidMediaPTS() throws {
    var marker: CMSampleBuffer?
    XCTAssertEqual(
      CMSampleBufferCreateReady(
        allocator: kCFAllocatorDefault,
        dataBuffer: nil,
        formatDescription: nil,
        sampleCount: 0,
        sampleTimingEntryCount: 0,
        sampleTimingArray: nil,
        sampleSizeEntryCount: 0,
        sampleSizeArray: nil,
        sampleBufferOut: &marker
      ),
      noErr
    )
    XCTAssertNil(try VideoRenderer.sourceTimestamp(from: try XCTUnwrap(marker)))

    XCTAssertThrowsError(
      try VideoRenderer.sourceTimestamp(
        sampleCount: 1,
        presentationTimestamp: .invalid
      )
    )
  }

  func testSourceTimestampScanAcceptsAllThreeVideoFixtures() async throws {
    let fixtures = [
      fixtureURL("synthetic-tap.mp4"),
      nativeFixtureURL("rotated-vfr-tap.mp4"),
      nativeFixtureURL("hdr10-tap.mp4"),
    ]
    let renderer = VideoRenderer()
    for url in fixtures {
      let asset = AVURLAsset(url: url)
      let tracks = try await asset.loadTracks(withMediaType: .video)
      let track = try XCTUnwrap(tracks.first)
      let timestamps = try renderer.sourceTimestamps(asset: asset, track: track)
      XCTAssertFalse(timestamps.isEmpty)
      XCTAssertTrue(timestamps.allSatisfy(\.isNumeric))
    }
  }

  func testLongOriginalShortSelectionUsesBoundedTimestampScan() async throws {
    let source = nativeFixtureURL("long-original-tap.mp4")
    let asset = AVURLAsset(url: source)
    let tracks = try await asset.loadTracks(withMediaType: .video)
    let track = try XCTUnwrap(tracks.first)
    let renderer = VideoRenderer()

    XCTAssertThrowsError(
      try renderer.sourceTimestamps(asset: asset, track: track)
    )

    let selected = CMTimeRange(
      start: CMTime(seconds: 45, preferredTimescale: 48_000),
      duration: CMTime(seconds: 6, preferredTimescale: 48_000)
    )
    let timestamps = try renderer.sourceTimestamps(
      asset: asset,
      track: track,
      timeRanges: [selected]
    )
    XCTAssertGreaterThan(timestamps.count, 150)
    XCTAssertLessThan(timestamps.count, 220)
    XCTAssertGreaterThanOrEqual(
      CMTimeGetSeconds(timestamps.first!),
      44.9
    )
    XCTAssertLessThanOrEqual(
      CMTimeGetSeconds(timestamps.last!),
      51.1
    )
  }

  func testManagedStoreRejectsMissingAndDuplicateOriginalMatches() throws {
    let root = FileManager.default.temporaryDirectory
      .appendingPathComponent(UUID().uuidString, isDirectory: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let store = ManagedMediaStore(rootOverride: root)
    _ = try store.prepareRoot()
    let id = UUID().uuidString.lowercased()

    XCTAssertThrowsError(try store.resolveOriginals(assetIds: [id]))
    let originals = root.appendingPathComponent("originals", isDirectory: true)
    try Data([0]).write(to: originals.appendingPathComponent("\(id).mp4"))
    try Data([1]).write(to: originals.appendingPathComponent("\(id).mov"))
    XCTAssertThrowsError(try store.resolveOriginals(assetIds: [id]))
  }

  func testManagedStoreRejectsTraversalAndOriginalSymlink() throws {
    let root = FileManager.default.temporaryDirectory
      .appendingPathComponent(UUID().uuidString, isDirectory: true)
    let outside = FileManager.default.temporaryDirectory
      .appendingPathComponent("\(UUID().uuidString).mp4")
    defer {
      try? FileManager.default.removeItem(at: root)
      try? FileManager.default.removeItem(at: outside)
    }
    let store = ManagedMediaStore(rootOverride: root)
    _ = try store.prepareRoot()
    try Data([0]).write(to: outside)
    let link = root.appendingPathComponent("originals/link.mp4")
    try FileManager.default.createSymbolicLink(at: link, withDestinationURL: outside)

    XCTAssertThrowsError(try store.resolve(relativePath: "originals/../projects.sqlite3"))
    XCTAssertThrowsError(try store.resolve(relativePath: "originals/link.mp4"))
  }

  func testJobRegistrySerializesExportOwnership() async throws {
    let registry = JobRegistry()
    _ = try await registry.startExclusiveExport(operationId: "first")
    do {
      _ = try await registry.startExclusiveExport(operationId: "second")
      XCTFail("Expected exclusive export rejection")
    } catch {
      XCTAssertEqual(error as? AudioRenderError, .duplicateOperationId)
    }
    await registry.finish(operationId: "first")
    _ = try await registry.startExclusiveExport(operationId: "second")
  }

  func testCancelAndWaitDoesNotReleaseOwnershipBeforeFinish() async throws {
    let registry = JobRegistry()
    let token = try await registry.startExclusiveExport(operationId: "active")
    let cancelled = expectation(description: "cancel returned after finish")
    let task = Task {
      await registry.cancelAndWait(operationId: "active")
      cancelled.fulfill()
    }
    while !token.isCancelled {
      await Task.yield()
    }
    XCTAssertTrue(token.isCancelled)
    do {
      _ = try await registry.startExclusiveExport(operationId: "replacement")
      XCTFail("Expected ownership to remain active")
    } catch {
      XCTAssertEqual(error as? AudioRenderError, .duplicateOperationId)
    }
    await registry.finish(operationId: "active")
    await fulfillment(of: [cancelled], timeout: 1)
    _ = await task.result
    _ = try await registry.startExclusiveExport(operationId: "replacement")
  }

  func testCancellationArrivingBeforeStartPreventsThatJobFromStarting() async throws {
    let registry = JobRegistry()
    await registry.cancelAndWait(operationId: "future")
    do {
      _ = try await registry.startExclusiveExport(operationId: "future")
      XCTFail("Expected pre-start cancellation")
    } catch {
      XCTAssertEqual(error as? AudioRenderError, .cancelled)
    }
  }

  func testCancelledJobCannotWinAtomicPublication() async throws {
    let registry = JobRegistry()
    _ = try await registry.startExclusiveExport(operationId: "cancelled")
    await registry.cancel(operationId: "cancelled")

    let published = await registry.finishForPublication(operationId: "cancelled")

    XCTAssertFalse(published)
    _ = try await registry.startExclusiveExport(operationId: "replacement")
  }

  func testValidatorStopsBeforeReadingAnAlreadyCancelledExport() async throws {
    let token = CancellationToken(operationId: "validation")
    token.cancel()
    do {
      _ = try await MediaValidator().validate(
        url: fixtureURL("synthetic-tap.mp4"),
        expectedWidth: 160,
        expectedHeight: 90,
        expectedOnsetSample: nil,
        cancellation: token
      )
      XCTFail("Expected validation cancellation")
    } catch {
      XCTAssertEqual(error as? VideoRenderError, .cancelled)
    }
  }

  func testNearestFrameUsesHalfUpSampleRoundingWithoutChangingSampleTime() {
    XCTAssertEqual(VideoRenderer.nearestFrame(forSample: 799), 0)
    XCTAssertEqual(VideoRenderer.nearestFrame(forSample: 800), 1)
    XCTAssertEqual(VideoRenderer.nearestFrame(forSample: 12_000), 8)
  }

  func testTrimmedSourceWindowsBoundReaderRangesAndLoopTime() throws {
    let first = VideoEventPayload(
      assetId: "long",
      destinationStartSample: 0,
      durationSamples: 288_000,
      sourceVideoStartTime: RationalTimePayload(numerator: 9_600_000, denominator: 48_000),
      crop: NormalizedCropPayload(x: 0, y: 0, width: 1, height: 1),
      loopMode: .hold
    )
    let repeated = VideoEventPayload(
      assetId: "long",
      destinationStartSample: 288_000,
      durationSamples: 288_000,
      sourceVideoStartTime: RationalTimePayload(numerator: 9_600_000, denominator: 48_000),
      crop: NormalizedCropPayload(x: 0, y: 0, width: 1, height: 1),
      loopMode: .loop
    )

    let ranges = VideoRenderer.sourceRangesByAsset(videoEvents: [first, repeated])
    let range = try XCTUnwrap(ranges["long"]?.first)
    XCTAssertEqual(CMTimeCompare(range.start, CMTime(seconds: 200, preferredTimescale: 48_000)), 0)
    XCTAssertEqual(CMTimeGetSeconds(range.duration), 6, accuracy: 0.0001)

    let duration = CMTime(seconds: 600, preferredTimescale: 48_000)
    let held = VideoRenderer.sourceTime(
      assetId: "long",
      sample: 287_999,
      events: [first],
      duration: duration
    )
    XCTAssertEqual(CMTimeGetSeconds(held), 205.999979, accuracy: 0.001)

    let looped = VideoRenderer.sourceTime(
      assetId: "long",
      sample: 288_000 + 168_000,
      events: [repeated],
      duration: duration
    )
    XCTAssertEqual(CMTimeGetSeconds(looped), 203.5, accuracy: 0.001)
  }

  func testStackedAndPhotoDumpKeepFirstRecipeAssetAtTheVisualTop() {
    for layout in [VideoLayoutPayload.stacked, .photoDump] {
      let rects = VideoRenderer.targetRects(
        count: 3,
        layout: layout,
        width: 360,
        height: 640
      )
      XCTAssertGreaterThan(rects[0].midY, rects[1].midY)
      XCTAssertGreaterThan(rects[1].midY, rects[2].midY)
    }
  }

  func testBuildUpGrowsFromFullFrameToBassLaneAndTwoUpperClips() {
    let solo = VideoRenderer.targetRects(count: 1, layout: .buildUp, width: 360, height: 640)
    let duo = VideoRenderer.targetRects(count: 2, layout: .buildUp, width: 360, height: 640)
    let trio = VideoRenderer.targetRects(count: 3, layout: .buildUp, width: 360, height: 640)
    XCTAssertEqual(solo.count, 1)
    XCTAssertEqual(solo[0].height, 640)
    XCTAssertEqual(duo.count, 2)
    XCTAssertLessThan(duo[0].midY, duo[1].midY)
    XCTAssertEqual(trio.count, 3)
    XCTAssertEqual(trio[0].width, 360)
    XCTAssertEqual(trio[1].width, 180)
    XCTAssertEqual(trio[2].width, 180)
    let cues = (0..<4).map { index in
      SoundEventPayload(
        assetId: "typing",
        sourceStartSample: 0,
        destinationStartSample: 312_000 + index * 3_000,
        durationSamples: 12_000,
        gain: 0.6,
        fades: EventFadesPayload(fadeInSamples: 0, fadeOutSamples: 120),
        pitchSemitones: nil
      )
    }
    XCTAssertEqual(VideoRenderer.buildUpTileCount(assetId: "typing", sample: 312_000, events: cues), 1)
    XCTAssertEqual(VideoRenderer.buildUpTileCount(assetId: "typing", sample: 315_000, events: cues), 2)
    XCTAssertEqual(VideoRenderer.buildUpTileCount(assetId: "typing", sample: 321_000, events: cues), 4)
    XCTAssertEqual(VideoRenderer.buildUpTileCount(assetId: "typing", sample: 333_000, events: cues), 1)
    XCTAssertEqual(VideoRenderer.tileRects(in: duo[1], count: 4).count, 4)
  }

  func testCaptionAnchorStaysInsideTheVerticalVideo() {
    for x in [0.0, 0.5, 1.0] {
      for y in [0.0, 0.22, 1.0] {
        let caption = VideoCaptionPayload(
          text: "わっ！", x: x, y: y,
          destinationStartSample: 0, durationSamples: 72_000
        )
        let rect = VideoRenderer.captionRect(for: caption, width: 360, height: 640)
        XCTAssertGreaterThanOrEqual(rect.minX, 28)
        XCTAssertLessThanOrEqual(rect.maxX, 332)
        XCTAssertGreaterThanOrEqual(rect.minY, 50)
        XCTAssertLessThanOrEqual(rect.maxY, 590)
      }
    }
  }

  func testNamedSoundAppearsOnlyWhileItsVisibleEventIsAudible() {
    let event = SoundEventPayload(
      assetId: "reaction", sourceStartSample: 0,
      destinationStartSample: 12_000, durationSamples: 9_000,
      gain: 0.8, fades: EventFadesPayload(fadeInSamples: 0, fadeOutSamples: 0),
      pitchSemitones: nil
    )
    let names = ["reaction": "友達のわっ！", "silent": "表示しない"]
    XCTAssertEqual(VideoRenderer.namedActiveAssetIds(
      names: names, events: [event], sample: 12_000,
      visibleAssetIds: ["reaction", "silent"]
    ), ["reaction"])
    XCTAssertTrue(VideoRenderer.namedActiveAssetIds(
      names: names, events: [event], sample: 21_000,
      visibleAssetIds: ["reaction", "silent"]
    ).isEmpty)
    XCTAssertTrue(VideoRenderer.namedActiveAssetIds(
      names: names, events: [event], sample: 12_000,
      visibleAssetIds: ["silent"]
    ).isEmpty)
  }

  func testVideoUsesTheCurrentlySoundingSourceEvent() {
    let firstEvent = VideoEventPayload(
      assetId: "bass",
      destinationStartSample: 0,
      durationSamples: 12_000,
      sourceVideoStartTime: RationalTimePayload(numerator: 48_000, denominator: 48_000),
      crop: NormalizedCropPayload(x: 0, y: 0, width: 1, height: 1),
      loopMode: .hold
    )
    let nextEvent = VideoEventPayload(
      assetId: "bass",
      destinationStartSample: 270_000,
      durationSamples: 12_000,
      sourceVideoStartTime: RationalTimePayload(numerator: 96_000, denominator: 48_000),
      crop: NormalizedCropPayload(x: 0, y: 0, width: 1, height: 1),
      loopMode: .hold
    )
    let duration = CMTime(seconds: 3, preferredTimescale: 48_000)
    let time = VideoRenderer.sourceTime(
      assetId: "bass", sample: 270_000 + 3_000,
      events: [firstEvent, nextEvent], duration: duration
    )
    XCTAssertEqual(CMTimeGetSeconds(time), 2.0625, accuracy: 0.001)
  }

  func testLoopingVideoHoldsTheLastFrameWhenSoundStops() {
    let event = VideoEventPayload(
      assetId: "reaction",
      destinationStartSample: 0,
      durationSamples: 9_000,
      sourceVideoStartTime: RationalTimePayload(numerator: 48_000, denominator: 48_000),
      crop: NormalizedCropPayload(x: 0, y: 0, width: 1, height: 1),
      loopMode: .loop
    )
    let time = VideoRenderer.sourceTime(
      assetId: "reaction", sample: 45_000,
      events: [event], duration: CMTime(seconds: 3, preferredTimescale: 48_000)
    )
    XCTAssertEqual(CMTimeGetSeconds(time), 1.18748, accuracy: 0.001)
  }

  func testSequentialFocusUsesPrimaryAssetWhenSceneContainsMultipleSources() {
    let scene = VideoSceneEventPayload(
      destinationStartSample: 0,
      durationSamples: 720_000,
      assetIds: ["tap", "sustain", "texture"],
      primaryAssetId: "sustain"
    )

    XCTAssertEqual(
      VideoRenderer.visibleAssetIds(scene: scene, layout: .sequentialFocus),
      ["sustain"]
    )
    XCTAssertEqual(
      VideoRenderer.visibleAssetIds(
        scene: VideoSceneEventPayload(
          destinationStartSample: 0,
          durationSamples: 720_000,
          assetIds: ["tap", "sustain", "texture"],
          primaryAssetId: nil
        ),
        layout: .sequentialFocus
      ),
      ["tap"]
    )
    XCTAssertEqual(
      VideoRenderer.visibleAssetIds(scene: scene, layout: .stacked),
      ["tap", "sustain", "texture"]
    )
  }

  func testAllLayoutsDecodeWithBarBoundaryScenesAndEverySource() throws {
    for layout in ["buildUp", "stacked", "sequentialFocus", "photoDump"] {
      let request = try decodeRequest(quality: "preview", layout: layout)
      XCTAssertTrue(
        request.video.events.allSatisfy {
          $0.destinationStartSample % 90_000 == 0
        }
      )
      XCTAssertEqual(
        Set(request.video.events.flatMap(\.assetIds)),
        Set(["tap", "sustain", "texture"])
      )
      XCTAssertEqual(request.video.events.last?.destinationEndSample, 720_000)
    }
  }

  func testPreviewAndFullWriteDecoded450Frame15SecondMovies() async throws {
    let sourceURL = fixtureURL("synthetic-tap.mp4")
    XCTAssertTrue(FileManager.default.fileExists(atPath: sourceURL.path))
    let assets = [
      "tap": sourceURL,
      "sustain": fixtureURL("synthetic-sustain.mp4"),
      "texture": fixtureURL("synthetic-texture.mp4"),
    ]
    let renderer = VideoRenderer(
      audioRenderer: AudioRenderer(accompanimentGain: 0)
    )
    var outputs: [URL] = []
    defer {
      outputs.forEach {
        if FileManager.default.fileExists(atPath: $0.path) {
          try? FileManager.default.removeItem(at: $0)
        }
      }
    }

    for quality in fullChecks ? ["preview", "full"] : ["preview"] {
      print("VIDEO_RENDER_START quality=\(quality) time=\(Date().timeIntervalSince1970)")
      let request = try decodeRequest(
        quality: quality,
        layout: quality == "preview" ? "buildUp" : "stacked",
        captionText: quality == "preview" ? "わっ！" : nil
      )
      let output = temporaryURL("\(quality).mp4")
      outputs.append(output)
      let report: VideoRenderReport
      do {
        report = try await renderer.render(
          request: request,
          assets: assets,
          outputURL: output,
          cancellation: CancellationToken(operationId: quality)
        )
      } catch {
        let nsError = error as NSError
        print("VIDEO_RENDER_ERROR reflected=\(String(reflecting: error))")
        print(
          "VIDEO_RENDER_NSERROR domain=\(nsError.domain) code=\(nsError.code) description=\(nsError.localizedDescription)"
        )
        XCTFail("render failed: \(String(reflecting: error))")
        return
      }
      try preserveMovie(output, name: quality)
      print("VIDEO_RENDER_END quality=\(quality) frames=\(report.frameCount) time=\(Date().timeIntervalSince1970)")
      let validation = try await validateAndPersist(
        output,
        name: quality,
        expectedWidth: quality == "full" ? 1080 : 360,
        expectedHeight: quality == "full" ? 1920 : 640
      )

      XCTAssertEqual(report.frameCount, 450)
      XCTAssertEqual(validation.decodedFrameCount, 450)
      XCTAssertEqual(validation.durationUs, 15_000_000)
      XCTAssertEqual(validation.audioTrackCount, 1)
      XCTAssertEqual(validation.audioDurationUs, 15_000_000)
      XCTAssertLessThanOrEqual(abs(validation.firstAudibleSample - 12_000), 1_600)
      XCTAssertEqual(validation.videoCueFrame, 8)
      XCTAssertLessThanOrEqual(try XCTUnwrap(validation.audioVideoDeltaUs), 33_334)
    }
  }

  func testRotatedVFRAndHDRSourcesNormalizeToSDR30fps() async throws {
    guard fullChecks else { throw XCTSkip("Rendered in full checks only.") }
    let renderer = VideoRenderer(audioRenderer: AudioRenderer(accompanimentGain: 0))
    var outputs: [URL] = []
    defer {
      outputs.forEach {
        if FileManager.default.fileExists(atPath: $0.path) {
          try? FileManager.default.removeItem(at: $0)
        }
      }
    }
    for fixture in ["rotated-vfr-tap.mp4", "hdr10-tap.mp4"] {
      let source = nativeFixtureURL(fixture)
      XCTAssertTrue(FileManager.default.fileExists(atPath: source.path))
      let output = temporaryURL("\(fixture).normalized.mp4")
      outputs.append(output)
      print("VIDEO_VARIANT_START fixture=\(fixture) time=\(Date().timeIntervalSince1970)")
      do {
        _ = try await renderer.render(
          request: try decodeRequest(quality: "preview", layout: "sequentialFocus"),
          assets: ["tap": source, "sustain": source, "texture": source],
          outputURL: output,
          cancellation: CancellationToken(operationId: fixture)
        )
      } catch {
        let nsError = error as NSError
        print("VIDEO_VARIANT_ERROR reflected=\(String(reflecting: error))")
        print(
          "VIDEO_VARIANT_NSERROR domain=\(nsError.domain) code=\(nsError.code) description=\(nsError.localizedDescription)"
        )
        #if targetEnvironment(simulator)
        if fixture == "hdr10-tap.mp4" &&
          nsError.domain == AVFoundationErrorDomain && nsError.code == -11821 {
          throw XCTSkip("This iOS Simulator cannot decode the HEVC Main 10 HDR fixture; verify on a physical iPhone.")
        }
        #endif
        XCTFail("variant render failed: \(String(reflecting: error))")
        return
      }
      let name = fixture.replacingOccurrences(of: ".mp4", with: "")
      try preserveMovie(output, name: name)
      _ = try await validateAndPersist(
        output,
        name: name,
        expectedWidth: 360,
        expectedHeight: 640
      )
      print("VIDEO_VARIANT_END fixture=\(fixture) time=\(Date().timeIntervalSince1970)")
    }
  }

  private func decodeRequest(quality: String, layout: String, captionText: String? = nil) throws
    -> VideoRenderRequestPayload
  {
    let ids = ["tap", "sustain", "texture"]
    let event: [String: Any] = [
      "assetId": "tap",
      "sourceStartSample": 0,
      "destinationStartSample": 0,
      "durationSamples": 720_000,
      "gain": 1.0,
      "fades": ["fadeInSamples": 0, "fadeOutSamples": 120],
    ]
    let videoEvent: [String: Any] = [
      "assetId": "tap",
      "destinationStartSample": 0,
      "durationSamples": 720_000,
      "sourceVideoStartTime": ["numerator": 0, "denominator": 48_000],
      "crop": ["x": 0.0, "y": 0.0, "width": 1.0, "height": 1.0],
      "loopMode": "loop",
    ]
    let rhythmCues: [(assetId: String, start: Int)] = layout == "buildUp"
      ? [("sustain", 312_000), ("sustain", 324_000),
        ("sustain", 336_000), ("sustain", 348_000),
        ("texture", 600_000)] : []
    let soundEvents = [event] + rhythmCues.map { cue -> [String: Any] in
      [
        "assetId": cue.assetId,
        "sourceStartSample": 0,
        "destinationStartSample": cue.start,
        "durationSamples": 12_000,
        "gain": 0.6,
        "fades": ["fadeInSamples": 0, "fadeOutSamples": 120],
      ]
    }
    let videoEvents = [videoEvent] + rhythmCues.map { cue -> [String: Any] in
      [
        "assetId": cue.assetId,
        "destinationStartSample": cue.start,
        "durationSamples": 12_000,
        "sourceVideoStartTime": ["numerator": 0, "denominator": 48_000],
        "crop": ["x": 0.0, "y": 0.0, "width": 1.0, "height": 1.0],
        "loopMode": "once",
      ]
    }
    let arrangement: [String: Any] = [
      "schemaVersion": 1,
      "sampleRate": 48_000,
      "totalSamples": 720_000,
      "templateId": "video-fixture",
      "templateVersion": 1,
      "analysisVersion": 1,
      "rendererVersion": 1,
      "seed": 1,
      "style": "sparse",
      "sourceAssetIds": ids,
      "unusableAssetIds": [],
      "events": soundEvents,
      "videoEvents": videoEvents,
    ]
    let scene: [String: Any] = [
      "destinationStartSample": 0,
      "durationSamples": 720_000,
      "assetIds": ids,
      "primaryAssetId": NSNull(),
    ]
    let buildUpGroups = [
      [ids[0]], [ids[1]], [ids[2]], [ids[0], ids[1]],
      [ids[0], ids[2]], ids, ids, ids,
    ]
    let scenes: [[String: Any]] = layout == "buildUp"
      ? buildUpGroups.enumerated().map { bar, group in
          [
            "destinationStartSample": bar * 90_000,
            "durationSamples": 90_000,
            "assetIds": group,
            "primaryAssetId": group[0],
          ]
        }
      : [scene]
    let captions: [[String: Any]] = captionText.map { text in
      [[
        "text": text,
        "x": 0.5,
        "y": 0.22,
        "destinationStartSample": 0,
        "durationSamples": 72_000,
      ]]
    } ?? []
    let video: [String: Any] = [
      "schemaVersion": 1,
      "layout": layout,
      "clipCrops": ids.map {
        [
          "assetId": $0,
          "crop": ["x": 0.0, "y": 0.0, "width": 1.0, "height": 1.0],
        ]
      },
      "captions": captions,
      "events": scenes,
      "effects": ["enabled": []],
    ]
    let json: [String: Any] = [
      "schemaVersion": 1,
      "operationId": "render-\(quality)",
      "projectId": "project",
      "revision": 4,
      "arrangement": arrangement,
      "video": video,
      "quality": quality,
    ]
    return try JSONDecoder().decode(
      VideoRenderRequestPayload.self,
      from: JSONSerialization.data(withJSONObject: json, options: [.sortedKeys])
    )
  }

  private func fixtureURL(_ name: String) -> URL {
    URL(fileURLWithPath: #filePath)
      .deletingLastPathComponent()
      .deletingLastPathComponent()
      .deletingLastPathComponent()
      .appendingPathComponent("assets/demo/source/\(name)")
  }

  private func nativeFixtureURL(_ name: String) -> URL {
    URL(fileURLWithPath: #filePath)
      .deletingLastPathComponent()
      .deletingLastPathComponent()
      .deletingLastPathComponent()
      .appendingPathComponent("test/fixtures/native/\(name)")
  }

  private func temporaryURL(_ name: String) -> URL {
    FileManager.default.temporaryDirectory
      .appendingPathComponent("\(UUID().uuidString)-\(name)")
  }

  private func evidenceDirectory() throws -> URL {
    let root = URL(fileURLWithPath: #filePath)
      .deletingLastPathComponent()
      .deletingLastPathComponent()
      .deletingLastPathComponent()
    let directory = root.appendingPathComponent("ci-artifacts", isDirectory: true)
    try FileManager.default.createDirectory(
      at: directory,
      withIntermediateDirectories: true
    )
    return directory
  }

  private func preserveMovie(_ output: URL, name: String) throws {
    let movie = try evidenceDirectory().appendingPathComponent("video-render-\(name).mp4")
    try? FileManager.default.removeItem(at: movie)
    try FileManager.default.copyItem(at: output, to: movie)
    attach(movie)
  }

  private func validateAndPersist(
    _ output: URL,
    name: String,
    expectedWidth: Int,
    expectedHeight: Int
  ) async throws
    -> MediaValidationReport
  {
    do {
      let validation = try await MediaValidator().validate(
        url: output,
        expectedWidth: expectedWidth,
        expectedHeight: expectedHeight,
        expectedOnsetSample: 12_000,
        expectedVideoCueFrame: 8
      )
      try preserveReport(validation, name: name)
      return validation
    } catch MediaValidationError.metricsOutsideTolerance(let validation) {
      try preserveReport(validation, name: name)
      throw MediaValidationError.metricsOutsideTolerance(validation)
    }
  }

  private func preserveReport(_ validation: MediaValidationReport, name: String) throws {
    let report = try evidenceDirectory().appendingPathComponent("video-render-\(name).json")
    let data = try JSONEncoder().encode(validation)
    try data.write(to: report, options: .atomic)
    print("VIDEO_VALIDATION name=\(name) json=\(String(decoding: data, as: UTF8.self))")
    attach(report)
  }

  private func attach(_ url: URL) {
    let attachment = XCTAttachment(contentsOfFile: url)
    attachment.name = url.lastPathComponent
    attachment.lifetime = .keepAlways
    add(attachment)
  }

  // MARK: とびだす

  func testWindowHeightMapsRaiseTheNearSubjectAndKeepEdgesFlat() {
    let width = 120, height = 160
    var values = [Float](repeating: 0.1, count: width * height)
    for y in 0..<height {
      for x in 0..<width {
        let dx = Float(x - width / 2) / 30, dy = Float(y - height / 2) / 36
        values[y * width + x] += max(0, 1 - dx * dx - dy * dy)
      }
    }
    let grid = WindowHeightMaps.shape(values, width: width, height: height)
    let columns = WindowHeightMaps.columns, rows = WindowHeightMaps.rows
    XCTAssertEqual(grid.count, columns * rows)
    XCTAssertGreaterThan(grid[rows / 2 * columns + columns / 2], 0.4)
    XCTAssertLessThan(grid[2 * columns + 2], 0.02)
  }

  func testWindowHeightMapsRaiseEverySubjectNotOnlyTheNearest() {
    // two subjects side by side; the right one is further away
    let width = 160, height = 160
    var values = [Float](repeating: 0.1, count: width * height)
    for y in 0..<height {
      for x in 0..<width {
        for (cx, peak) in [(40, Float(1.0)), (120, Float(0.6))] {
          let dx = Float(x - cx) / 26, dy = Float(y - height / 2) / 40
          values[y * width + x] += max(0, 1 - dx * dx - dy * dy) * peak
        }
      }
    }
    let grid = WindowHeightMaps.shape(values, width: width, height: height)
    let columns = WindowHeightMaps.columns, rows = WindowHeightMaps.rows
    let left = grid[rows / 2 * columns + columns / 4]
    let right = grid[rows / 2 * columns + columns * 3 / 4]
    XCTAssertGreaterThan(left, 0.3)
    XCTAssertGreaterThan(right, 0.3, "the further subject stands out too")
  }

  func testWindowTitlesAreLaidOverTheFrame() throws {
    guard let renderer = WindowFrameRenderer(width: 360, height: 640, ground: CGColor(gray: 0.95, alpha: 1)) else {
      throw XCTSkip("Metal is not available")
    }
    let space = CGColorSpaceCreateDeviceRGB()
    guard let context = CGContext(data: nil, width: 90, height: 120, bitsPerComponent: 8, bytesPerRow: 0, space: space,
      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return XCTFail("no context") }
    context.setFillColor(CGColor(red: 0.9, green: 0.1, blue: 0.1, alpha: 1))
    context.fill(CGRect(x: 0, y: 0, width: 90, height: 120))
    guard let image = context.makeImage() else { return XCTFail("no image") }
    let titles = WindowTitles(owner: "ゆい", names: ["a": "コップ", "b": "ドア"], seconds: 15)
    // the same frame with and without its words: only the words may differ
    func changed(frame: Int, in area: CGRect) throws -> Int {
      var pictures: [[UInt8]] = []
      for words in [nil, titles] as [WindowTitles?] {
        var made: CVPixelBuffer?
        CVPixelBufferCreate(nil, 360, 640, kCVPixelFormatType_32BGRA,
          [kCVPixelBufferIOSurfacePropertiesKey as String: [:]] as CFDictionary, &made)
        guard let buffer = made else { XCTFail("no buffer"); return 0 }
        try renderer.draw(frame: frame, titles: words, cards: [
          (key: "a", image: image, frameKey: "a@1", playing: true, age: 2_000, punch: 0.6),
          (key: "b", image: image, frameKey: "b@1", playing: false, age: 48_000, punch: 0),
        ], into: buffer)
        CVPixelBufferLockBaseAddress(buffer, .readOnly)
        let base = CVPixelBufferGetBaseAddress(buffer)!.assumingMemoryBound(to: UInt8.self)
        let row = CVPixelBufferGetBytesPerRow(buffer)
        var pixels: [UInt8] = []
        for y in Int(area.minY)..<Int(area.maxY) {
          for x in Int(area.minX)..<Int(area.maxX) {
            let p = base + y * row + x * 4
            pixels += [p[0], p[1], p[2]]
          }
        }
        CVPixelBufferUnlockBaseAddress(buffer, .readOnly)
        pictures.append(pixels)
      }
      var count = 0
      for i in stride(from: 0, to: pictures[0].count, by: 3) {
        let far = (0..<3).contains { abs(Int(pictures[0][i + $0]) - Int(pictures[1][i + $0])) > 24 }
        if far { count += 1 }
      }
      return count
    }
    let cover = try changed(frame: 0, in: CGRect(x: 20, y: 80, width: 300, height: 105))
    let tag = try changed(frame: 12, in: CGRect(x: 20, y: 462, width: 120, height: 48))
    let elsewhere = try changed(frame: 12, in: CGRect(x: 200, y: 40, width: 140, height: 120))
    let ending = try changed(frame: 449, in: CGRect(x: 30, y: 432, width: 300, height: 84))
    print("WINDOW_TEST titles cover=\(cover) tag=\(tag) elsewhere=\(elsewhere) ending=\(ending) problem=\(renderer.lastProblem ?? "none")")
    XCTAssertGreaterThan(cover, 1_500, "the cover is on the first frame")
    XCTAssertGreaterThan(tag, 300, "a sound is named as it is introduced")
    XCTAssertLessThan(elsewhere, 200, "the name tag stays in its corner")
    XCTAssertGreaterThan(ending, 3_000, "the closing title is on the last frames")
  }

  func testWindowCardsRenderIntoTheFrame() throws {
    guard let renderer = WindowFrameRenderer(width: 360, height: 640, ground: CGColor(gray: 0.95, alpha: 1)) else {
      throw XCTSkip("Metal is not available")
    }
    let space = CGColorSpaceCreateDeviceRGB()
    guard let context = CGContext(data: nil, width: 90, height: 120, bitsPerComponent: 8, bytesPerRow: 0, space: space,
      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return XCTFail("no context") }
    context.setFillColor(CGColor(red: 0.9, green: 0.1, blue: 0.1, alpha: 1))
    context.fill(CGRect(x: 0, y: 0, width: 90, height: 120))
    guard let image = context.makeImage() else { return XCTFail("no image") }
    var made: CVPixelBuffer?
    CVPixelBufferCreate(nil, 360, 640, kCVPixelFormatType_32BGRA,
      [kCVPixelBufferIOSurfacePropertiesKey as String: [:]] as CFDictionary, &made)
    guard let buffer = made else { return XCTFail("no buffer") }
    try renderer.draw(frame: 12, cards: [
      (key: "a", image: image, frameKey: "a@1", playing: true, age: 2_000, punch: 0.6),
      (key: "b", image: image, frameKey: "b@1", playing: false, age: 48_000, punch: 0),
    ], into: buffer)
    CVPixelBufferLockBaseAddress(buffer, .readOnly)
    defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
    let base = CVPixelBufferGetBaseAddress(buffer)!.assumingMemoryBound(to: UInt8.self)
    let row = CVPixelBufferGetBytesPerRow(buffer)
    var red = 0, white = 0
    for y in stride(from: 0, to: 640, by: 4) {
      for x in stride(from: 0, to: 360, by: 4) {
        let p = base + y * row + x * 4
        if p[2] > 140 && p[1] < 110 { red += 1 }
        if p[0] > 235 && p[1] > 235 && p[2] > 235 { white += 1 }
      }
    }
    let centre = base + 320 * row + 180 * 4
    let note = "\(renderer.formats) problem=\(renderer.lastProblem ?? "none") centre=\(centre[2]),\(centre[1]),\(centre[0]),\(centre[3]) corner=\(base[2]),\(base[1]),\(base[0])"
    print("WINDOW_TEST \(note) red=\(red) white=\(white)")
    XCTAssertGreaterThan(red, 200, "\(note) (pictures)")
    XCTAssertGreaterThan(white, 20, "\(note) (frames)")
  }

  func testDownloadedFilesAreCheckedByTheirPublishedHashes() throws {
    let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try Data("hello".utf8).write(to: file)
    defer { try? FileManager.default.removeItem(at: file) }
    let sha = "2cf24dba5fb0a30e26e83b2ac5b9e29e1b161e5c1fa7425e73043362938b9824"
    XCTAssertTrue(try DepthModelStore.matches(file, .sha256(sha)))
    XCTAssertTrue(try DepthModelStore.matches(file, .gitBlob("b6fc4c620b67d95f953a5c1c1230aaab5db5a1b0")))
    XCTAssertFalse(try DepthModelStore.matches(file, .sha256(String(repeating: "0", count: 64))))
    XCTAssertFalse(try DepthModelStore.matches(file, .gitBlob(String(repeating: "0", count: 40))))
  }

  func testDepthModelStoreRemoveLeavesItAbsent() {
    // nothing is downloaded here, so there is no model to lose
    let status = DepthModelStore.shared.remove()
    XCTAssertEqual(status["state"] as? String, "absent")
    XCTAssertFalse(DepthModelStore.shared.isReady)
  }
}
