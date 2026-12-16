import AVFoundation
import CoreImage
import CoreText

/// All animation is a function of the same 48 kHz clock as the sound.
/// Layout lives in 720 x 1280 points, with the origin at the top left.
final class LyricDirector {
  enum Style { case poster, slant, stack, orbit, window, ink, echo, end }
  struct Shot {
    let event: MadVideoEvent
    let until: Int
    let letters: [Character]
    let offsets: [Int]
    let style: Style
    let rows: [Int]
  }

  private let shots: [Shot]
  private let paper = CGColor(red: 0.977, green: 0.965, blue: 0.902, alpha: 1)
  private let red = CGColor(red: 1, green: 0.225, blue: 0.115, alpha: 1)
  private let font = CTFontCreateWithName("HiraMinProN-W6" as CFString, 100, nil)
  private var glyphs: [Character: CGPath] = [:]

  init(_ request: VideoRenderRequestPayload) throws {
    let song = request.arrangement
    let cues = request.video.lyrics
    let leads = song.events.indices.filter {
      song.events[$0].role == "melody" || song.events[$0].role == "phrase"
    }
    guard !cues.isEmpty, cues.map(\.eventIndex) == leads else {
      throw VideoRenderError.unsupportedContract
    }
    var visits: [String: Int] = [:]
    var result: [Shot] = []
    for (i, cue) in cues.enumerated() {
      let e = song.events[cue.eventIndex]
      let start = e.destinationStartSample
      let until = i + 1 < cues.count ? song.events[cues[i + 1].eventIndex].destinationStartSample : song.totalSamples
      guard until > start, (1...20).contains(cue.offsets.count),
            cue.offsets.count == cue.text.unicodeScalars.count, cue.offsets.first == 0,
            cue.offsets == cue.offsets.sorted(), cue.offsets.allSatisfy({ $0 < e.durationSamples })
      else { throw VideoRenderError.unsupportedContract }
      let event = MadVideoEvent(index: cue.eventIndex, assetId: e.assetId,
        clip: song.sourceAssetIds.firstIndex(of: e.assetId) ?? 0,
        start: start, end: start + e.durationSamples, role: e.role ?? "phrase",
        pitched: e.targetMidiNote != nil, sourceStart: e.sourceStartSample,
        sourceSpan: e.effectiveSourceDurationSamples, reverse: false, rate: nil,
        glide: nil, scratch: nil, scratchPeriod: nil, peaks: [], peakMax: 0, stretch: e.stretch)
      let name = request.video.clipNames[e.assetId]
      let letters = Array((name ?? cue.text).prefix(20))
      let count = letters.count
      guard count > 0 else { throw VideoRenderError.unsupportedContract }
      let offsets = name == nil ? cue.offsets : (0..<count).map { $0 * e.durationSamples * 3 / (4 * count) }
      let visit = visits[e.assetId, default: 0]
      visits[e.assetId] = visit + 1
      let style: Style
      var rows: [Int] = []
      // Repeated phrases build in rows. Only rapid retriggers get an echo.
      let repeatSize = (1...4).first { n in
        count >= n * 2 && count <= n * 4 && count % n == 0 &&
          letters.indices.allSatisfy { letters[$0] == letters[$0 % n] }
      }
      if i == cues.count - 1 {
        style = .end
      } else if until - start <= 11_000 && count <= 2 {
        style = .echo
      } else if let n = repeatSize {
        style = .stack
        rows = Array(repeating: n, count: count / n)
      } else if count <= 4 {
        let variants: [Style] = [.orbit, .window, .ink]
        style = variants[visit % variants.count]
      } else {
        style = (i + (song.seed & 1)).isMultiple(of: 2) ? .poster : .slant
      }
      if rows.isEmpty {
        let lines = (count + 4) / 5
        for j in 0..<lines { rows.append(count / lines + (j < count % lines ? 1 : 0)) }
      }
      result.append(Shot(event: event, until: until, letters: letters, offsets: offsets,
                         style: style, rows: rows))
    }
    shots = result
  }

  func shot(at sample: Int) -> Shot {
    shots.last(where: { $0.event.start <= sample }) ?? shots[0]
  }

  func draw(_ shot: Shot, sample: Int, image: CIImage, into buffer: CVPixelBuffer,
            context: VideoRenderContext) throws {
    let width = CVPixelBufferGetWidth(buffer), height = CVPixelBufferGetHeight(buffer)
    let bounds = CGRect(x: 0, y: 0, width: width, height: height)
    let age = max(0, sample - shot.event.start)
    let t = CGFloat(age) / CGFloat(shot.until - shot.event.start)
    let hit = max(0, 1 - CGFloat(age) / 4_800)
    let zoom = 1.02 + 0.055 * hit * hit + 0.04 * t
    let scale = max(bounds.width / image.extent.width, bounds.height / image.extent.height) * zoom
    let scaled = image.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
    let aligned = scaled.transformed(by: CGAffineTransform(
      translationX: bounds.midX - scaled.extent.midX, y: bounds.midY - scaled.extent.midY))
    let photo = aligned.cropped(to: bounds)
      .applyingFilter("CIColorControls", parameters: [
        kCIInputSaturationKey: 0.46, kCIInputContrastKey: 1.12,
      ]).applyingFilter("CIColorMatrix", parameters: [
        "inputRVector": CIVector(x: 0.51, y: 0, z: 0, w: 0),
        "inputGVector": CIVector(x: 0, y: 0.55, z: 0, w: 0),
        "inputBVector": CIVector(x: 0, y: 0, z: 0.54, w: 0),
        "inputBiasVector": CIVector(x: 0.005, y: 0.019, z: 0.033, w: 0),
      ])
    var canvas = photo
    if shot.style == .echo && hit > 0.4 {
      for j in 0..<3 {
        let strip = CGRect(x: 0, y: bounds.height * (0.31 + CGFloat(j) * 0.16),
                           width: bounds.width, height: bounds.height * 0.025)
        let dx = bounds.width * hit * (j == 1 ? -0.065 : 0.04)
        canvas = photo.transformed(by: CGAffineTransform(translationX: dx, y: 0))
          .cropped(to: strip).composited(over: canvas)
      }
    }
    context.render(canvas, to: buffer, bounds: bounds, colorSpace: CGColorSpace(name: CGColorSpace.itur_709))
    CVPixelBufferLockBaseAddress(buffer, [])
    defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
    guard let base = CVPixelBufferGetBaseAddress(buffer),
      let g = CGContext(data: base, width: width, height: height, bitsPerComponent: 8,
        bytesPerRow: CVPixelBufferGetBytesPerRow(buffer), space: CGColorSpaceCreateDeviceRGB(),
        bitmapInfo: CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue)
    else { throw VideoRenderError.writerFailed }
    g.translateBy(x: 0, y: CGFloat(height))
    g.scaleBy(x: CGFloat(width) / 720, y: -CGFloat(height) / 1280)
    g.setLineJoin(.round)
    switch shot.style {
    case .orbit, .window, .ink:
      orbit(g, shot, age, t)
    case .echo:
      echo(g, shot, t, hit)
    case .poster, .stack, .slant, .end:
      poster(g, shot, age, t)
    }
  }

  // Cache the outlines so the same type can be filled, stroked or punched
  // through paper without rasterizing a mask at every scale.
  private func outline(_ c: Character) -> CGPath {
    if let path = glyphs[c] { return path }
    let text = String(c)
    let units = Array(text.utf16)
    let type = CTFontCreateForString(font, text as CFString, CFRange(location: 0, length: units.count))
    var ids = [CGGlyph](repeating: 0, count: units.count)
    CTFontGetGlyphsForCharacters(type, units, &ids, units.count)
    let path = CTFontCreatePathForGlyph(type, ids[0], nil) ?? CGMutablePath()
    glyphs[c] = path
    return path
  }

  private func letter(_ c: Character, x: CGFloat, y: CGFloat, size: CGFloat,
                      angle: CGFloat = 0, squash: CGFloat = 1) -> CGPath {
    let p = outline(c)
    let box = p.boundingBoxOfPath
    if box.isNull || box.isEmpty { return p }
    let factor: CGFloat = "っぁぃぅぇぉゃゅょッァィゥェォャュョ".contains(c) ? 0.67 : 1
    let k = size / 100 * factor
    var transform = CGAffineTransform(translationX: x, y: y + (1 - factor) * size * 0.25)
      .rotated(by: angle).scaledBy(x: k / squash, y: -k * squash)
      .translatedBy(x: -box.midX, y: -box.midY)
    return p.copy(using: &transform) ?? p
  }

  private func paint(_ g: CGContext, _ path: CGPath, _ color: CGColor, weight: CGFloat = 0) {
    g.addPath(path)
    g.setFillColor(color)
    g.setStrokeColor(color)
    g.setLineWidth(weight)
    g.drawPath(using: weight > 0 ? .fillStroke : .fill)
  }

  private func dot(_ g: CGContext, _ x: CGFloat, _ y: CGFloat, _ radius: CGFloat) {
    g.setFillColor(red)
    g.fillEllipse(in: CGRect(x: x - radius, y: y - radius, width: radius * 2, height: radius * 2))
  }

  private func oval(_ g: CGContext, box: CGRect, angle: CGFloat, cutout: Bool = false) {
    g.saveGState()
    g.translateBy(x: box.midX, y: box.midY)
    g.rotate(by: angle)
    let rect = CGRect(x: -box.width / 2, y: -box.height / 2, width: box.width, height: box.height)
    if cutout {
      g.addRect(CGRect(x: -1600, y: -1600, width: 3200, height: 3200))
      g.addEllipse(in: rect)
      g.setFillColor(paper)
      g.fillPath(using: .evenOdd)
    }
    g.setStrokeColor(red)
    g.setLineWidth(4)
    let d: CGFloat = cutout ? -28 : 0
    g.strokeEllipse(in: rect.insetBy(dx: d, dy: d))
    g.restoreGState()
  }

  private func orbit(_ g: CGContext, _ shot: Shot, _ age: Int, _ t: CGFloat) {
    let window = shot.style == .window
    let ink = shot.style == .ink
    let sign: CGFloat = window ? -1 : 1
    let tilt = sign * (-0.42 + 0.12 * t)
    let leave = max(0, (t - 0.76) / 0.24)
    let enter = max(0, 1 - CGFloat(age) / 5_000)
    let drift = 42 * (t - 0.5) + 680 * leave * leave - 120 * enter * enter
    let scale = 0.94 + 0.16 * t + 0.65 * leave * leave - 0.34 * enter * enter
    let count = shot.letters.count
    let size = min(370, 657 / CGFloat(count)) * scale
    let word = CGMutablePath()
    for (i, c) in shot.letters.enumerated() {
      let onset = min(shot.offsets[i], (shot.until - shot.event.start) * 3 / 5)
      if age < onset { continue }
      let u = CGFloat(i) - CGFloat(count - 1) / 2
      let dx = u * size * 0.97 + drift
      let x = 360 + dx * cos(tilt)
      let y = 640 + dx * sin(tilt) + sign * 0.00032 * dx * dx
      let pulse = max(0, 1 - CGFloat(age - onset) / 3400)
      word.addPath(letter(c, x: x, y: y, size: size, angle: tilt + 0.00042 * dx,
                          squash: 1 + 0.18 * pulse * pulse))
    }
    if ink {
      g.addRect(CGRect(x: 0, y: 0, width: 720, height: 1280))
      g.addPath(word)
      g.setFillColor(paper)
      g.fillPath(using: .evenOdd)
      g.setStrokeColor(red)
      g.setLineWidth(7)
      g.move(to: CGPoint(x: 0, y: 860))
      g.addLine(to: CGPoint(x: 720, y: 678))
      g.strokePath()
    } else {
      oval(g, box: CGRect(x: -360, y: 290 - 20 * t, width: 1440, height: 700 + 40 * t),
           angle: tilt * 1.22, cutout: window)
      paint(g, word, paper, weight: size * 0.009)
      dot(g, 360 + size * CGFloat(count) * 0.42 + drift, 646, 10)
    }
  }

  private func echo(_ g: CGContext, _ shot: Shot, _ t: CGFloat, _ hit: CGFloat) {
    let count = shot.letters.count
    let size = (count == 1 ? 259.0 : 192.0) * (0.92 + 0.25 * t)
    let word = CGMutablePath()
    for (i, c) in shot.letters.enumerated() {
      let u = CGFloat(i) - CGFloat(count - 1) / 2
      word.addPath(letter(c, x: 360 + u * size, y: 640 - u * size * 0.18,
                          size: size, angle: -0.21, squash: 1 + hit * 0.25))
    }
    for j in -3...3 where j != 0 {
      g.saveGState()
      g.translateBy(x: CGFloat(j) * 24, y: CGFloat(j) * (88 + 35 * t))
      g.addPath(word)
      g.setStrokeColor(paper)
      g.setLineWidth(2.6)
      g.strokePath()
      g.restoreGState()
    }
    if hit > 0.4 {
      g.saveGState()
      g.translateBy(x: -18 * hit, y: 0)
      paint(g, word, CGColor(red: 0, green: 0.81, blue: 0.85, alpha: 0.78))
      g.restoreGState()
    }
    paint(g, word, red, weight: 3)
  }

  private func poster(_ g: CGContext, _ shot: Shot, _ age: Int, _ t: CGFloat) {
    let end = shot.style == .end
    let stack = shot.style == .stack
    let slant = shot.style == .slant
    let rows = shot.rows.count
    let height = end ? CGFloat(103) : min(285, 900 / CGFloat(rows))
    let last = shot.letters.count - 1
    var index = 0
    var point = CGPoint(x: 610, y: 800)
    for (row, count) in shot.rows.enumerated() {
      let u = CGFloat(row) - CGFloat(rows - 1) / 2
      let y = 640 + u * height
      let x = 360 + (end ? 0 : u * (stack ? 54 : 34))
      let size = min(height * 0.98, (stack ? 542 : 583) / CGFloat(count))
      let tilt: CGFloat = end ? 0 : slant ? -0.29 : -0.13
      let first = index
      for column in 0..<count {
        let i = index
        index += 1
        let onset = min(shot.offsets[i], (shot.until - shot.event.start) * 4 / 5)
        if age < onset { continue }
        let p = min(1, CGFloat(age - onset) / 4900)
        let snap = (1 - p) * (1 - p)
        let spring = sin(p * 4.6) * (1 - p)
        let dx = (CGFloat(column) - CGFloat(count - 1) / 2) * size
        let px = x + dx * cos(tilt) + (slant ? -75 * snap : 0)
        let py = y + dx * sin(tilt) + size * (0.32 * snap - 0.09 * spring)
        let path = letter(shot.letters[i], x: px, y: py, size: size * (1 + 0.12 * spring),
                          angle: tilt, squash: 1 - 0.24 * snap + 0.18 * spring)
        let accent = (stack || slant) ? row == rows - 1 : i == last
        paint(g, path, accent && !end ? red : paper, weight: size * 0.01)
        if i == last { point = CGPoint(x: min(675, px + size * 0.52), y: py + size * 0.23) }
      }
      if shot.style == .poster && row == 0 && age >= shot.offsets[first] {
        let w = size * CGFloat(count) + 52
        oval(g, box: CGRect(x: x - w / 2, y: y - size * 0.55, width: w, height: size * 1.1),
             angle: -0.25)
      }
    }
    if age >= shot.offsets[last] {
      if end {
        for j in 0..<3 where t > 0.27 + CGFloat(j) * 0.13 {
          dot(g, point.x + CGFloat(j) * 13, point.y, 4)
        }
      } else {
        let sweep = shot.style == .poster ? max(0, (t - 0.9) * 10) : 0
        dot(g, point.x, point.y, 12 + 1420 * sweep * sweep * sweep)
      }
    }
  }
}
