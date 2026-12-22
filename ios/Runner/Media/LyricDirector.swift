import CoreImage
import CoreText
import Flutter
import Foundation

/// 文字MV: the words, the recording and whoever stands in it share one screen,
/// and each new character shoves the others aside. Nothing here knows a word,
/// a song or a face. Everything is a function of the same 48 kHz clock as the
/// sound; layout lives in 1080 x 1920 points with the origin at the top left.
final class LyricDirector {
  /// How the characters and the picture share the screen for one line.
  enum Move: String, CaseIterable {
    case open, squeeze, grid, ride, peek, rows, window, raw
  }

  typealias Picture = (MadVideoEvent, Int) async throws -> CIImage
  typealias Masker = (CIImage) -> MadMask?
  typealias Cell = (x: Double, y: Double, w: Double, h: Double)

  struct Tint {
    let r: Double, g: Double, b: Double
    init(_ hex: Int) {
      r = Double((hex >> 16) & 255) / 255
      g = Double((hex >> 8) & 255) / 255
      b = Double(hex & 255) / 255
    }
    /// In the page's own space: `CGColor(red:green:blue:alpha:)` is Generic RGB
    /// and would shift every band away from the ground drawn by Core Image.
    var cg: CGColor {
      CGColor(colorSpace: CGColorSpaceCreateDeviceRGB(), components: [r, g, b, 1].map { CGFloat($0) })
        ?? CGColor(red: r, green: g, blue: b, alpha: 1)
    }
    var vector: CIVector { CIVector(x: r, y: g, z: b) }
  }

  /// Characters said by one recording in one go.
  struct Unit {
    let clip: String
    let chars: [Character]
    /// When each character starts, in seconds.
    let on: [Double]
    /// Characters that open a new word.
    let breaks: [Int]
    let notes: [Double]?
    let end: Double
    let events: [MadVideoEvent]
    let spoken: Bool

    var start: Double { on[0] }
    func until(_ i: Int) -> Double { i + 1 < on.count ? on[i + 1] : end }
  }

  /// One picture setting; repeats of a word pile up inside a single scene.
  struct Scene {
    var units: [Unit]
    var end = 0.0
    var seed = 0
    var hue = 0
    var move = Move.raw

    var clip: String { units[0].clip }
    var start: Double { units[0].start }
  }

  /// Where to look in a recording, in points of a frame 1920 high.
  struct Look {
    let width: Double
    /// Whatever stands in front; nil when the recording is only a view.
    let box: CGRect?
    /// The subject runs off the bottom edge, like a face on a phone.
    let seated: Bool
    let focus: CGPoint
    let plate: CIImage
    let light: Double
  }

  private struct Glyph {
    let path: CGPath
    /// Share of the em the outline fills; ー is not stretched into a wall.
    let width: Double
    let height: Double
  }

  /// Everything one frame draws with. Letters sit between the two pictures.
  private struct Frame {
    let t: Double
    let scene: Scene
    let unit: Unit
    let look: Look
    let picture: CIImage
    let mask: MadMask?
    let g: CGContext
    let ground: Tint
    let ink: Tint
    var pop: Double
    var back: CIImage
    var front: CIImage?
  }

  static let width = 1080.0
  static let height = 1920.0
  private static let margin = 30.0
  private static let spacing = 20.0
  /// The space inside the margins.
  private static let inside = (w: 1_020.0, h: 1_860.0)
  /// The picture moves this long before the sound: an eye needs the lead.
  static let lead = 0.024
  private static let small = Set<Character>("っゃゅょぁぃぅぇぉッャュョァィゥェォ、。・")
  private static let leaning = Set<Character>("っゃゅょぁぃぅぇぉッャュョァィゥェォんンー")
  private static let videoSpace = CGColorSpace(name: CGColorSpace.itur_709)!
  static let palette: [(ground: Tint, ink: Tint)] = [
    (ground: Tint(0xffd60a), ink: Tint(0x111111)),
    (ground: Tint(0xff3b2e), ink: Tint(0xffffff)),
    (ground: Tint(0x19cfae), ink: Tint(0x111111)),
    (ground: Tint(0x7436ff), ink: Tint(0xffffff)),
    (ground: Tint(0xff8fc0), ink: Tint(0x111111)),
    (ground: Tint(0x1c5cff), ink: Tint(0xffffff)),
    (ground: Tint(0xff8a00), ink: Tint(0x111111)),
  ]

  private(set) var scenes: [Scene] = []
  private(set) var looks: [String: Look] = [:]
  private let assetIds: [String]
  private let beat: Double
  private let renderContext: VideoRenderContext
  private let masker: Masker
  private var glyphs: [Character: Glyph] = [:]
  private var captionGlyphs: [Character: (path: CGPath, advance: Double)] = [:]
  private var masks: [String: MadMask] = [:]
  private var maskOrder: [String] = []
  private var lastMask: [String: MadMask] = [:]
  private var pages: [CVPixelBuffer] = []
  private var turn = 0

  init(
    _ request: VideoRenderRequestPayload, peaks: [[Float]] = [],
    context: VideoRenderContext = VideoRenderContext(), masker: Masker? = nil
  ) throws {
    let song = request.arrangement
    renderContext = context
    self.masker = masker ?? { picture in
      MadDirector.foregroundMask(picture, renderContext: context)
    }
    assetIds = song.sourceAssetIds
    beat = (song.playsChosenSong ? 22_500.0 : 18_000.0) / 48_000
    let units = try Self.readCues(request, peaks: peaks)
    var made = Self.gather(units, beat: beat, total: Double(song.totalSamples) / 48_000,
      seed: song.seed)
    for i in made.indices {
      made[i].units = made[i].units.map { drawable($0) }
    }
    scenes = made
  }

  // MARK: reading the song

  private static func readCues(
    _ request: VideoRenderRequestPayload, peaks: [[Float]]
  ) throws -> [Unit] {
    let song = request.arrangement
    let cues = request.video.lyrics
    let indices = cues.map(\.eventIndex)
    let known = indices.allSatisfy { song.events.indices.contains($0) }
    let ordered = zip(indices, indices.dropFirst()).allSatisfy { $0.0 < $0.1 }
    guard !cues.isEmpty, known, ordered else { throw VideoRenderError.unsupportedContract }
    var events: [MadVideoEvent] = []
    for (index, e) in song.events.enumerated() {
      let heard = index < peaks.count ? peaks[index] : []
      events.append(MadVideoEvent(index: index, assetId: e.assetId,
        clip: song.sourceAssetIds.firstIndex(of: e.assetId) ?? 0,
        start: e.destinationStartSample, end: e.destinationStartSample + e.durationSamples,
        role: e.role ?? "phrase", pitched: e.targetMidiNote != nil,
        sourceStart: e.sourceStartSample, sourceSpan: e.effectiveSourceDurationSamples,
        reverse: e.isReversed, rate: e.rate, glide: e.glide, scratch: e.scratch,
        scratchPeriod: e.scratchPeriod, peaks: heard, peakMax: heard.max() ?? 0,
        stretch: e.stretch))
    }
    let drums: Set<String> = ["kick", "snare"]
    let voices: Set<String> = ["melody", "phrase", "chop", "echo", "fx"]
    var units: [Unit] = []
    for (i, cue) in cues.enumerated() {
      let first = events[cue.eventIndex]
      let until = i + 1 < cues.count ? events[indices[i + 1]].start : song.totalSamples
      let chars = cue.text.unicodeScalars.map { Character($0) }
      let breaks = cue.breaks ?? []
      let last = cue.offsets.last ?? 0
      guard (1...20).contains(chars.count), cue.offsets.count == chars.count,
        cue.offsets.first == 0, cue.offsets == cue.offsets.sorted(),
        first.start + last < song.totalSamples, breaks == Array(Set(breaks)).sorted(),
        breaks.allSatisfy({ $0 > 0 && $0 < chars.count })
      else { throw VideoRenderError.unsupportedContract }
      // two voices on the same instant: the later line is the one to read
      if until - first.start < 960 { continue }
      let roles = drums.contains(first.role) ? drums : voices
      let mine = events.filter { e in
        if e.index == first.index { return true }
        return e.index > first.index && e.assetId == first.assetId && roles.contains(e.role)
          && e.start >= first.start && e.start < until
      }
      let starts = cue.offsets.map { min(first.start + $0, until - 1) }
      var notes: [Double] = []
      for at in starts {
        guard let e = mine.last(where: { $0.start <= at + 960 }) else { continue }
        let sound = song.events[e.index]
        let steps = sound.pitchSteps ?? []
        let step = steps.last(where: { $0.offsetSamples <= at - e.start + 960 })
        if let note = step?.midiNote ?? sound.targetMidiNote { notes.append(note) }
      }
      let silent = mine.map(\.end).max() ?? first.end
      let end = max(min(silent, until), (starts.last ?? 0) + 2_400)
      units.append(Unit(clip: first.assetId, chars: chars,
        on: starts.map { Double($0) / 48_000 }, breaks: breaks,
        notes: notes.count == starts.count ? notes : nil, end: Double(end) / 48_000,
        events: mine, spoken: cue.spoken ?? false))
    }
    guard !units.isEmpty else { throw VideoRenderError.unsupportedContract }
    return units
  }

  /// 痛い痛い痛い is one word said three times.
  private static func repeats(_ u: Unit) -> [Unit] {
    let cuts = [0] + u.breaks + [u.chars.count]
    var words: [[Character]] = []
    for i in 1..<cuts.count { words.append(Array(u.chars[cuts[i - 1]..<cuts[i]])) }
    guard !u.spoken, (2...4).contains(words.count), words.allSatisfy({ $0 == words[0] })
    else { return [u] }
    let n = words[0].count
    var said: [Unit] = []
    for k in words.indices {
      let from = k * n, to = k * n + n
      var notes: [Double]?
      if let all = u.notes { notes = Array(all[from..<to]) }
      said.append(Unit(clip: u.clip, chars: words[k], on: Array(u.on[from..<to]), breaks: [],
        notes: notes, end: to < u.on.count ? u.on[to] : u.end, events: u.events, spoken: false))
    }
    return said
  }

  private static func gather(_ units: [Unit], beat: Double, total: Double, seed: Int) -> [Scene] {
    var scenes: [Scene] = []
    for unit in units {
      let said = repeats(unit)
      if let scene = scenes.last, let before = scene.units.last, !unit.spoken,
        !scene.units[0].spoken, scene.units.count + said.count <= 4 {
        let same = scene.clip == unit.clip && scene.units[0].chars == said[0].chars
        let again = same && unit.start - before.end < 0.75 * beat
        // hits too quick to be cut between pile up on one picture
        let brief = said[0].chars.count <= 4 || unit.start - scene.start < 0.25
        let rapid = unit.start - before.start < 0.3 && brief
        if again || rapid {
          scenes[scenes.count - 1].units += said
          continue
        }
      }
      scenes.append(Scene(units: said))
    }
    for i in scenes.indices {
      scenes[i].end = i + 1 < scenes.count ? scenes[i + 1].start : total
      scenes[i].seed = Int(random(Double(i + 1 + abs(seed) % 997)) * 10_000)
    }
    return scenes
  }

  /// Leaves out what the typeface cannot draw, such as emoji in a name.
  private func drawable(_ u: Unit) -> Unit {
    let kept = u.chars.indices.filter { glyph(u.chars[$0]) != nil }
    if kept.count == u.chars.count { return u }
    if kept.isEmpty {
      return Unit(clip: u.clip, chars: ["ラ"], on: [u.on[0]], breaks: [], notes: nil,
        end: u.end, events: u.events, spoken: u.spoken)
    }
    var breaks = Set<Int>()
    for b in u.breaks {
      if let at = kept.firstIndex(where: { $0 >= b }), at > 0 { breaks.insert(at) }
    }
    var notes: [Double]?
    if let all = u.notes { notes = kept.map { all[$0] } }
    return Unit(clip: u.clip, chars: kept.map { u.chars[$0] }, on: kept.map { u.on[$0] },
      breaks: breaks.sorted(), notes: notes, end: u.end, events: u.events, spoken: u.spoken)
  }

  // MARK: the plan

  /// Looks at each recording once, then chooses a move for every line.
  func prepare(_ image: Picture) async throws {
    for clip in assetIds where looks[clip] == nil {
      var seen = Set<Int>()
      var events: [MadVideoEvent] = []
      for unit in scenes.flatMap(\.units) where unit.clip == clip {
        for e in unit.events where events.count < 3 {
          if seen.insert(e.sourceStart / 4_800).inserted { events.append(e) }
        }
      }
      if events.isEmpty { continue }
      var shown: CIImage?
      var found: [MadMask] = []
      for e in events {
        let picture = Self.framed(try await image(e, e.start))
        if shown == nil { shown = picture }
        guard let m = masker(picture), m.coverage > 0.05, m.coverage < 0.9, m.rowsFilled > 0.6
        else { continue }
        if found.isEmpty { shown = picture }
        found.append(m)
      }
      guard let picture = shown else { continue }
      if found.count * 2 < events.count { found = [] }
      if let mask = found.first { lastMask[clip] = mask }
      looks[clip] = look(picture, found)
    }
    direct()
  }

  private func look(_ picture: CIImage, _ masks: [MadMask]) -> Look {
    let wide = Double(picture.extent.width)
    let (plate, light) = background(picture, masks.first)
    guard !masks.isEmpty else {
      return Look(width: wide, box: nil, seated: false,
        focus: CGPoint(x: wide / 2, y: Self.height / 2), plate: plate, light: light)
    }
    func middle(_ values: [CGFloat]) -> Double { Double(values.sorted()[values.count / 2]) }
    let left = middle(masks.map { $0.box.minX }), right = middle(masks.map { $0.box.maxX })
    let top = Self.height - middle(masks.map { $0.box.maxY })
    let foot = Self.height - middle(masks.map { $0.box.minY })
    let seated = foot >= Self.height - 40
    let share = seated ? 0.47 : 0.5
    let box = CGRect(x: left, y: top, width: max(40, right - left), height: max(40, foot - top))
    return Look(width: wide, box: box, seated: seated,
      focus: CGPoint(x: (left + right) / 2, y: top + (foot - top) * share),
      plate: plate, light: light)
  }

  /// Same song, same recordings, same cut, every time.
  private func direct() {
    var history: [Move] = []
    var used: [Move: Int] = [:]
    var quiet = -9.0
    for k in scenes.indices {
      let s = scenes[k]
      var scores = options(s, fresh: s.start - quiet > 1.2 * beat)
      for i in scores.indices {
        let move = scores[i].move
        var score = scores[i].score
        if history.last == move { score -= 6 }
        if history.dropLast().last == move { score -= 3 }
        if history.dropLast(2).last == move { score -= 1.5 }
        score -= 0.7 * Double(used[move] ?? 0)
        score += 0.3 * Self.random(Double(s.seed + move.rawValue.count * 7))
        scores[i].score = score
      }
      var best = scores[0]
      for option in scores.dropFirst() {
        if option.score > best.score { best = option }
      }
      scenes[k].move = best.move
      history.append(best.move)
      used[best.move, default: 0] += 1
      quiet = s.units[s.units.count - 1].end
      // each voice keeps a colour; a voice that goes on changes it every line
      let own = assetIds.firstIndex(of: s.clip) ?? 0
      if k == 0 {
        scenes[k].hue = own
      } else if scenes[k - 1].clip == s.clip {
        scenes[k].hue = scenes[k - 1].hue + 1
      } else {
        let taken = (scenes[k - 1].hue - own) % Self.palette.count == 0
        scenes[k].hue = own + (taken ? 1 : 0)
      }
    }
  }

  private func options(_ s: Scene, fresh: Bool) -> [(move: Move, score: Double)] {
    if s.units.count > 1 { return [(move: .rows, score: 99)] }
    let u = s.units[0]
    if u.spoken { return [(move: .raw, score: 99)] }
    let n = u.on.count
    var opening = 3.0
    if fresh { opening += 3 }
    if n > 1, n <= 11 { opening += 1 }
    let closing = n >= 3 ? 4.0 : 2.0
    let tiled = n >= 4 ? 4.5 : n > 1 ? 3.0 : 2.0
    var made: [(move: Move, score: Double)] = [
      (move: .open, score: opening), (move: .squeeze, score: closing), (move: .grid, score: tiled),
    ]
    if looks[s.clip]?.box == nil {
      made.append((move: .window, score: n > 7 ? 3 : 5))
      return made
    }
    let notes = u.notes ?? [0]
    let range = (notes.max() ?? 0) - (notes.min() ?? 0)
    let slope = (notes.last ?? 0) - (notes.first ?? 0)
    var riding = 3 + min(3, range / 2)
    if slope < 0 { riding += 1 }
    if n > 7 { riding -= 2 }
    var peeking = 3.0
    if slope > 0 { peeking += 1.5 }
    if (u.end - u.on[n - 1]) / beat > 1.6 { peeking += 1.5 }
    if n <= 3 { peeking += 0.5 }
    if n > 6 { peeking -= 2 }
    made.append((move: .ride, score: riding))
    made.append((move: .peek, score: peeking))
    return made
  }

  func scene(at sample: Int) -> Scene {
    let t = Double(sample) / 48_000
    return scenes.last(where: { t >= $0.start - Self.lead }) ?? scenes[0]
  }

  // MARK: one frame

  func draw(_ sample: Int, into buffer: CVPixelBuffer, image: Picture) async throws {
    let t = Double(sample) / 48_000
    let scene = self.scene(at: sample)
    let unit = scene.units.last(where: { t >= $0.start - Self.lead }) ?? scene.units[0]
    guard let look = looks[unit.clip] else { throw VideoRenderError.missingAsset }
    // the mouth says what the voice sings, and holds still when it stops
    let ahead = sample + Int(Self.lead * 48_000)
    let event = unit.events.last(where: { $0.start <= ahead }) ?? unit.events[0]
    let at = min(max(sample, event.start), max(event.start, event.end - 1))
    let picture = Self.framed(try await image(event, at))
    let cuts = scene.move == .open || scene.move == .ride || scene.move == .peek
    let mask = cuts && look.box != nil ? self.mask(event, at, picture) : nil

    let width = CVPixelBufferGetWidth(buffer), height = CVPixelBufferGetHeight(buffer)
    let k = Double(width) / Self.width
    let camera = self.camera(t, scene)
    let colors = Self.palette[scene.hue % Self.palette.count]
    let page = try nextPage(width, height)
    let pictures = try letters(on: page, k, camera) { g -> (back: CIImage, front: CIImage?) in
      var f = Frame(t: t, scene: scene, unit: unit, look: look, picture: picture, mask: mask,
        g: g, ground: colors.ground, ink: colors.ink, pop: 0, back: CIImage.empty(), front: nil)
      if scene.move != .raw {
        for on in scene.units.flatMap(\.on) {
          f.pop = max(f.pop, 0.07 * Self.kick(t, on - Self.lead, 0.09))
        }
      }
      switch scene.move {
      case .open: drawOpen(&f)
      case .squeeze: drawSqueeze(&f)
      case .grid: drawGrid(&f)
      case .ride: drawRide(&f)
      case .peek: drawPeek(&f)
      case .rows: drawRows(&f)
      case .window: drawWindow(&f)
      case .raw: drawRaw(&f, k)
      }
      return (back: f.back, front: f.front)
    }

    let bounds = CGRect(x: 0, y: 0, width: width, height: height)
    let words = CIImage(cvPixelBuffer: page, options: [.colorSpace: Self.videoSpace])
    let toScreen = Self.up(camera).concatenating(CGAffineTransform(scaleX: k, y: k))
    let ground = Self.solid(colors.ground).cropped(to: bounds)
    var out: CIImage
    if scene.move == .window, let view = pictures.front {
      // the letters are the only windows onto the view
      out = view.transformed(by: toScreen).applyingFilter("CISourceInCompositing",
        parameters: [kCIInputBackgroundImageKey: words]).composited(over: ground)
    } else {
      out = words.composited(over: pictures.back.transformed(by: toScreen)
        .composited(over: ground))
      if let front = pictures.front {
        out = front.transformed(by: toScreen).composited(over: out)
      }
    }
    renderContext.render(out.cropped(to: bounds), to: buffer, bounds: bounds,
      colorSpace: Self.videoSpace)
  }

  /// Opens a page for drawing in layout points, moved by the camera.
  private func letters<Value>(
    on page: CVPixelBuffer, _ k: Double, _ camera: CGAffineTransform, _ work: (CGContext) -> Value
  ) throws -> Value {
    let width = CVPixelBufferGetWidth(page), height = CVPixelBufferGetHeight(page)
    CVPixelBufferLockBaseAddress(page, [])
    defer { CVPixelBufferUnlockBaseAddress(page, []) }
    let info = CGBitmapInfo.byteOrder32Little.rawValue
      | CGImageAlphaInfo.premultipliedFirst.rawValue
    guard let base = CVPixelBufferGetBaseAddress(page),
      let g = CGContext(data: base, width: width, height: height, bitsPerComponent: 8,
        bytesPerRow: CVPixelBufferGetBytesPerRow(page), space: CGColorSpaceCreateDeviceRGB(),
        bitmapInfo: info)
    else { throw VideoRenderError.writerFailed }
    g.clear(CGRect(x: 0, y: 0, width: width, height: height))
    g.translateBy(x: 0, y: CGFloat(height))
    g.scaleBy(x: CGFloat(k), y: CGFloat(-k))
    g.concatenate(camera)
    let value = work(g)
    g.flush()
    return value
  }

  /// The whole stage jumps with every syllable and settles before the cut.
  private func camera(_ t: Double, _ s: Scene) -> CGAffineTransform {
    if s.move == .raw { return .identity }
    var zoom = 1.0
    for on in s.units.flatMap(\.on) { zoom += 0.03 * Self.kick(t, on - Self.lead, 0.07) }
    let left = (s.end - Self.lead - t) / 0.055
    if left < 1 { zoom -= 0.012 * (1 - Self.clamp(left)) }
    zoom = max(1, zoom)
    let jolt = 12 * Self.kick(t, s.start, 0.045) * cos((t - s.start) * 80)
    return Self.move(-Self.width / 2, -Self.height / 2 + jolt)
      .concatenating(Self.scale(zoom, zoom))
      .concatenating(Self.move(Self.width / 2, Self.height / 2))
  }

  // MARK: the moves

  /// The word shuts the lens, and its second half shoves it open again.
  private func drawOpen(_ f: inout Frame) {
    stage(&f)
    let H = Self.height, M = Self.margin
    let u = f.unit, t = f.t, n = u.on.count
    let near = u.breaks.first(where: {
      Double($0) >= Double(n) * 0.25 && Double($0) <= Double(n) * 0.75
    })
    let m = min(n - 1, near ?? (n + 1) / 2)
    let y = f.look.seated ? min(1_060, max(760, Double(f.look.focus.y))) : H / 2
    let later = Array(u.on.dropFirst(m + 1))
    func reach(_ k: Int) -> Double {
      270 + 100 * (later.isEmpty ? 1 : Double(k) / Double(later.count))
    }
    var upper = 0.0, lower = H
    if n < 2 {
      upper = Self.follow(t, H + M, [((u.start + u.end) / 2, y - 330)])
    } else {
      var above: [(Double, Double)] = [(u.on[m], y - reach(0))]
      var below: [(Double, Double)] = [(u.on[m], y + reach(0) + 60)]
      for (k, on) in later.enumerated() {
        above.append((on, y - reach(k + 1)))
        below.append((on, y + reach(k + 1) + 60))
      }
      upper = Self.follow(t, H - M + Self.spacing / 2, above)
      lower = Self.follow(t, H + Self.spacing, below)
    }
    let split = max(1, m)
    let head = Array(0..<split), tail = Array(split..<max(split, n))
    press(f.g, t, u, wrap(u, head, Self.inside.w, y - 300), M, M, Self.inside.w,
      upper - M - Self.spacing / 2, f.ink)
    if !tail.isEmpty, H - M - lower > 4 {
      press(f.g, t, u, wrap(u, tail, Self.inside.w, H - y - 400), M, lower + Self.spacing / 2,
        Self.inside.w, H - M - lower - Self.spacing / 2, f.ink)
    }
  }

  /// Columns of letters close in on the picture from both sides.
  private func drawSqueeze(_ f: inout Frame) {
    let W = Self.width, H = Self.height, M = Self.margin
    let u = f.unit, t = f.t, n = u.on.count
    let half = Double(n) / 2
    let central = u.breaks.filter {
      Double($0) >= Double(n) / 3 && Double($0) <= Double(n) * 0.67
    }
    let near = central.min(by: { abs(Double($0) - half) < abs(Double($1) - half) })
    let m = near ?? (n + 1) / 2
    let first = Array(0..<m), second = Array(m..<n)
    func side(_ list: [Int]) -> Double {
      var shown = 0.0, grown = 0.0
      for i in list {
        let w = weight(t, u, i)
        shown += min(1, w)
        grown += w
      }
      return min(330, 200 * min(1, shown) + 34 * grown)
    }
    let l = side(first), r = side(second)
    let x0 = l > 2 ? M + l + Self.spacing : 0
    let x1 = r > 2 ? W - M - r - Self.spacing : W
    let q = knock(t, u, 14)
    f.back = clip(f, x0 - q * 0.4, 0, x1 - x0 + q * 0.8, H, zoom: 1.02)
      .composited(over: room(f))
    press(f.g, t, u, first.map { [$0] }, M, M, l, Self.inside.h, f.ink)
    if !second.isEmpty {
      press(f.g, t, u, second.map { [$0] }, W - M - r, M, r, Self.inside.h, f.ink)
    }
  }

  /// The picture is one more letter, and gets shoved about like the rest.
  private func drawGrid(_ f: inout Frame) {
    let W = Self.width, H = Self.height, M = Self.margin
    let u = f.unit, t = f.t, n = u.on.count, seed = f.scene.seed
    let all = Array(0..<n)
    var table = n < 3 ? all.map { [$0] } : wrap(u, all, W, H * 0.72)
    let short = table.map(\.count).min() ?? 1
    if n > 2, short < 3 {
      let early = table.firstIndex(where: { $0.count == short }) ?? 0
      let late = table.lastIndex(where: { $0.count == short }) ?? 0
      let row = seed % 2 == 1 ? early : late
      table[row].insert(-1, at: seed % 4 < 2 ? 0 : table[row].count)
    } else {
      table.insert([-1], at: seed % (table.count + 1))
    }
    var share = 1.75 + 5 * (1 - Self.spring(t - u.on[0] + Self.lead, 16, 26))
    if n > 1 { share += 2.2 * (1 - Self.spring(t - u.on[1] + Self.lead, 16, 26)) }
    f.back = room(f)
    let cell = press(f.g, t, u, table, M, M, Self.inside.w, Self.inside.h, f.ink, picture: share)
    if let cell {
      f.back = clip(f, cell.x, cell.y, cell.w, cell.h).composited(over: f.back)
    }
  }

  /// Letters sit on the subject: a lower note presses it down, a higher one
  /// lifts it.
  private func drawRide(_ f: inout Frame) {
    guard let box = f.look.box else {
      drawGrid(&f)
      return
    }
    let W = Self.width, H = Self.height, M = Self.margin
    let u = f.unit, t = f.t, n = u.on.count
    let notes = u.notes ?? []
    let low = notes.min() ?? 0, high = notes.max() ?? 0
    var stops: [(Double, Double)] = []
    for i in 0..<n {
      if high - low < 2 {
        stops.append((u.on[i], Self.mix(560, 900, n < 2 ? 1 : Double(i) / Double(n - 1))))
      } else {
        stops.append((u.on[i], Self.mix(960, 500, (notes[i] - low) / (high - low))))
      }
    }
    let y = Self.follow(t, 330, stops, 17, 27)
    let all = Array(0..<n)
    f.back = room(f)
    if f.look.seated {
      press(f.g, t, u, wrap(u, all, Self.inside.w, 760), M, M, Self.inside.w, y + 26 - M, f.ink)
      f.front = subject(f, x: W / 2, y: y - 6, tinted: true)
    } else {
      let z = min(960 / Double(box.width), 1_150 / Double(box.height))
      let tall = Double(box.height) * z, base = H - 120
      let sy = 1.18 - 0.42 * Self.clamp((y - 330) / 600)
      press(f.g, t, u, wrap(u, all, Self.inside.w, base - tall - M), M, M, Self.inside.w,
        base - tall * sy + 30 - M, f.ink)
      f.front = subject(f, x: W / 2, y: base, foot: true, scale: z, sx: 1 / sy.squareRoot(),
        sy: sy)
    }
  }

  /// The word stands behind; the subject comes up in front of it, one step
  /// per syllable.
  private func drawPeek(_ f: inout Frame) {
    guard let box = f.look.box else {
      drawGrid(&f)
      return
    }
    let W = Self.width, H = Self.height, M = Self.margin
    let u = f.unit, t = f.t, n = u.on.count, last = u.on[n - 1]
    var hold = 0.0
    if (u.end - last) / beat > 1.6 { hold = Self.smooth((t - last - 0.3 * beat) / (u.end - last)) }
    let notes = u.notes ?? []
    let low = notes.min() ?? 0, high = notes.max() ?? 0
    var stops: [(Double, Double)] = []
    for i in 0..<n {
      var to = Self.mix(1_240, 800, n < 2 ? 1 : Double(i) / Double(n - 1))
      if high - low > 1 { to += 90 * (0.5 - (notes[i] - low) / (high - low)) }
      stops.append((u.on[i], to))
    }
    // a held word swells from the top edge, so it never leaves the screen
    let swell = Self.move(-W / 2, -M).concatenating(Self.scale(1 + 0.045 * hold, 1 + 0.07 * hold))
      .concatenating(Self.move(W / 2, M))
    let all = Array(0..<n)
    f.back = room(f)
    f.g.saveGState()
    f.g.concatenate(swell)
    if f.look.seated {
      let y = Self.follow(t, H + 60, stops, 17, 27) - 60 * hold
      press(f.g, t, u, wrap(u, all, Self.inside.w, 1_000), M, M, Self.inside.w,
        min(Self.inside.h, y + 300 - M), f.ink)
      f.front = subject(f, x: W / 2, y: y, tinted: true)
    } else {
      let z = min(960 / Double(box.width), 1_000 / Double(box.height))
      let tall = Double(box.height) * z, q = knock(t, u, 1)
      let rise = Self.follow(t, 900, [(u.on[0], 0)], 15, 24)
      press(f.g, t, u, wrap(u, all, Self.inside.w, H - tall - 60), M, M, Self.inside.w,
        H - tall * 0.72 - 90 - M, f.ink)
      f.front = subject(f, x: W / 2, y: H - 70 + rise, foot: true, scale: z * (1 + 0.05 * hold),
        sx: 1 + 0.06 * q, sy: 1 - 0.1 * q)
    }
    f.g.restoreGState()
    f.front = f.front?.transformed(by: Self.up(swell))
  }

  /// Said again: another band, and less room for the picture. Bands already
  /// said hold still.
  private func drawRows(_ f: inout Frame) {
    let W = Self.width, H = Self.height, M = Self.margin
    let units = f.scene.units, t = f.t, g = f.g, hue = f.scene.hue
    let tall = min(500, 1_380 / Double(units.count))
    let grown = units.map { Self.spring(t - $0.start + Self.lead, 19, 34) * tall }
    let split = f.scene.seed % 3 != 0
    let top = units.indices.filter { !split || $0 % 2 == 0 }
    let bottom = units.indices.filter { split && $0 % 2 == 1 }
    let y0 = top.reduce(0.0) { $0 + grown[$1] }
    let y1 = H - bottom.reduce(0.0) { $0 + grown[$1] }
    f.back = clip(f, 0, y0, W, y1 - y0, zoom: 1.02)
    let mixed = units.contains(where: { $0.clip != units[0].clip })
    func band(_ i: Int, _ y: Double) {
      let h = grown[i], v = units[i]
      if h <= tall * 0.02 { return }
      let own = mixed ? assetIds.firstIndex(of: v.clip) ?? 0 : hue + (i / 2 % 2) * 2
      let colors = Self.palette[own % Self.palette.count]
      g.setFillColor(colors.ground.cg)
      g.fill(CGRect(x: -60, y: y, width: W + 120, height: h + 1))
      press(g, min(t, v.end), v, wrap(v, Array(v.on.indices), Self.inside.w, tall - 2 * M),
        M, y + M * 0.8, Self.inside.w, h - 1.6 * M, colors.ink)
    }
    var y = 0.0
    for i in top {
      band(i, y)
      y += grown[i]
    }
    y = H
    for i in bottom {
      y -= grown[i]
      band(i, y)
    }
  }

  /// Nobody in the shot: the letters themselves are the windows onto it.
  private func drawWindow(_ f: inout Frame) {
    let W = Self.width, H = Self.height, M = Self.margin
    let u = f.unit, last = u.on[u.on.count - 1]
    let hold = Self.smooth((f.t - last) / max(0.2, u.end - last))
    press(f.g, f.t, u, wrap(u, Array(u.on.indices), Self.inside.w, Self.inside.h), M, M, Self.inside.w,
      Self.inside.h, Tint(0xffffff), gap: 14)
    let zoom = 1.05 + 0.16 * hold + 0.04 * max(0, f.t - f.scene.start)
    f.front = clip(f, 0, 0, W, H, zoom: zoom)
  }

  /// Plain speech stays plain: the shot, and small words as they are said.
  private func drawRaw(_ f: inout Frame, _ k: Double) {
    let zoom = 1 + 0.1 * Self.spring(f.t - f.scene.start + Self.lead, 14, 20)
    f.back = clip(f, 0, 0, Self.width, Self.height, zoom: zoom)
    let u = f.unit, t = f.t, n = u.chars.count, g = f.g
    // whole words, seven characters at most
    var cuts = [0], word = 0
    for i in 1...n where i == n || u.breaks.contains(i) {
      if i - cuts[cuts.count - 1] > 7, word > cuts[cuts.count - 1] { cuts.append(word) }
      while i - cuts[cuts.count - 1] > 7 { cuts.append(cuts[cuts.count - 1] + 7) }
      word = i
    }
    let part = cuts.lastIndex(where: { t >= u.on[$0] - 0.03 }) ?? 0
    let shown = Array(cuts[part]..<(part + 1 < cuts.count ? cuts[part + 1] : n))
    let outlines = shown.map { captionGlyph(u.chars[$0]) }
    var long = 0.0
    for outline in outlines { long += outline.advance + 6 }
    for blur in [10.0, 44.0] {
      g.saveGState()
      g.setShadow(offset: CGSize(width: 0, height: -8 * k), blur: CGFloat(blur * k),
        color: CGColor(red: 0, green: 0, blue: 0, alpha: 0.85))
      g.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
      var x = (Self.width - long) / 2
      for (j, i) in shown.enumerated() {
        let age = t - u.on[i] + 0.02
        let alpha = Self.clamp(age / 0.04)
        if alpha > 0 {
          let y = 1_560 - 14 * sin(Double.pi * Self.clamp(age / 0.14))
          var place = CGAffineTransform(a: 1, b: 0, c: 0, d: -1, tx: CGFloat(x), ty: CGFloat(y))
          g.setAlpha(CGFloat(alpha))
          if let path = outlines[j].path.copy(using: &place) {
            g.addPath(path)
            g.fillPath()
          }
        }
        x += outlines[j].advance + 6
      }
      g.restoreGState()
    }
  }

  // MARK: letters

  /// How much room a character asks for: nothing before it is sung, more while
  /// it sounds, ever more while it is held.
  private func weight(_ t: Double, _ u: Unit, _ i: Int) -> Double {
    let on = u.on[i], next = u.until(i)
    let grown = Self.spring(t - on + Self.lead)
    if grown <= 0 { return 0 }
    var hot = grown
    if i < u.on.count - 1 { hot -= Self.spring(t - next + Self.lead) }
    var more = 1 + 0.42 * hot
    if (next - on) / beat > 1.6 {
      let from = on + 0.5 * beat
      more += 0.9 * Self.smooth((t - from) / (next - from))
    }
    return max(0, grown * more)
  }

  /// Rows of character indices for a box; the word breaks win when they fit.
  private func wrap(_ u: Unit, _ index: [Int], _ w: Double, _ h: Double) -> [[Int]] {
    let n = index.count
    if n < 2 { return [index] }
    let tall = max(1, h)
    func cost(_ rows: [[Int]]) -> Double {
      let count = Double(rows.count)
      var sum = 0.0
      for (i, row) in rows.enumerated() {
        let cw = w / Double(row.count), ch = tall / count
        sum += abs(log(cw / ch / 0.95)) / count
        if i > 0, Self.leaning.contains(u.chars[row[0]]) { sum += 1.2 }
      }
      return sum
    }
    var words: [[Int]] = []
    for i in index {
      if words.isEmpty || u.breaks.contains(i) { words.append([]) }
      words[words.count - 1].append(i)
    }
    var best = words, least = cost(words)
    for k in 1...n {
      var rows: [[Int]] = [], from = 0
      for j in 0..<k {
        let left = k - j
        let count = (n - from + left - 1) / left
        rows.append(Array(index[from..<(from + count)]))
        from += count
      }
      let price = cost(rows) + 0.3
      if price < least {
        best = rows
        least = price
      }
    }
    return best
  }

  /// Boxes that push each other: every edge is where the weights say, so a new
  /// character shoves all the others. -1 is the picture's cell.
  @discardableResult
  private func press(
    _ g: CGContext, _ t: Double, _ u: Unit, _ rows: [[Int]], _ left: Double, _ top: Double,
    _ wide: Double, _ tall: Double, _ ink: Tint, gap: Double = 20, picture: Double = 0
  ) -> Cell? {
    var x = left, y = top, w = wide, h = tall
    if t < u.on[0] + 0.35 {
      // it lands flat first, then springs to its full height
      let q = t - u.on[0] + Self.lead
      let kx = 0.8 + 0.2 * Self.spring(q, 24, 38), ky = 0.52 + 0.48 * Self.spring(q, 19, 32)
      x += w * (1 - kx) / 2
      w *= kx
      y += h * (1 - ky) / 2
      h *= ky
    }
    let weights: [[Double]] = rows.map { row in
      row.map { i in i < 0 ? picture : weight(t, u, i) }
    }
    let heavy: [Double] = weights.map { $0.max() ?? 0 }
    func shares(_ list: [Double]) -> [Double] { list.map { min(1, $0 * 3) } }
    func total(_ list: [Double]) -> Double { list.reduce(0, +) }
    let rowGaps = shares(heavy), rowSum = max(1e-6, total(heavy))
    let inner = h - max(0, total(rowGaps) - 1) * gap
    let level = loudness(t, u)
    var cell: Cell?
    for (j, row) in rows.enumerated() {
      let rh = inner * heavy[j] / rowSum
      let gaps = shares(weights[j]), sum = max(1e-6, total(weights[j]))
      let line = w - max(0, total(gaps) - 1) * gap
      var cx = x
      for (k, i) in row.enumerated() {
        let cw = line * weights[j][k] / sum
        if i < 0 {
          cell = (x: cx, y: y, w: cw, h: rh)
        } else {
          var shake = 0.0, stretch = 1.0
          if t >= u.on[i] - Self.lead, t < u.until(i) {
            shake = 7 * level * sin(2 * Double.pi * 31 * t)
            stretch += 0.03 * level * sin(2 * Double.pi * 23 * t + 1)
          }
          letter(g, u.chars[i], cx, y, cw, rh, ink, dx: shake, sy: stretch)
        }
        cx += cw + gap * gaps[k]
      }
      y += rh + gap * rowGaps[j]
    }
    return cell
  }

  private func letter(
    _ g: CGContext, _ c: Character, _ left: Double, _ top: Double, _ wide: Double, _ tall: Double,
    _ ink: Tint, dx: Double, sy: Double
  ) {
    guard wide >= 3, tall >= 3, let shape = glyph(c) else { return }
    var x = left, y = top, w = wide, h = tall
    if Self.small.contains(c) {
      y += h * 0.38
      h *= 0.62
      let fit = min(w, h * 1.5)
      x += (w - fit) / 2
      w = fit
    } else if shape.height < 0.3, h > w {
      y += (h - w * 0.5) / 2
      h = w * 0.5
    } else if shape.width < 0.3, w > h {
      x += (w - h * 0.5) / 2
      w = h * 0.5
    }
    g.saveGState()
    g.concatenate(Self.scale(w, h * sy).concatenating(Self.move(x + dx, y + h * (1 - sy))))
    g.addPath(shape.path)
    g.setFillColor(ink.cg)
    g.fillPath()
    g.restoreGState()
  }

  /// The heavy display face that ships with the app; its outlines are what the
  /// boxes stretch. Without it, the heaviest system face stands in.
  static let displayFont: CTFont = {
    let key = FlutterDartProject.lookupKey(forAsset: "assets/fonts/DelaGothicOne-Regular.ttf")
    if let url = Bundle.main.url(forResource: key, withExtension: nil),
      let data = CGDataProvider(url: url as CFURL), let font = CGFont(data) {
      return CTFontCreateWithGraphicsFont(font, 1_000, nil, nil)
    }
    return CTFontCreateWithName("HiraginoSans-W8" as CFString, 1_000, nil)
  }()
  private static let captionFont = CTFontCreateWithName("HiraginoSans-W7" as CFString, 104, nil)

  private static func outline(_ c: Character, _ font: CTFont) -> (path: CGPath, advance: Double)? {
    let text = String(c)
    let units = Array(text.utf16)
    let type = CTFontCreateForString(font, text as CFString,
      CFRange(location: 0, length: units.count))
    var ids = [CGGlyph](repeating: 0, count: units.count)
    CTFontGetGlyphsForCharacters(type, units, &ids, units.count)
    guard ids[0] != 0, let path = CTFontCreatePathForGlyph(type, ids[0], nil) else { return nil }
    var advance = CGSize.zero
    CTFontGetAdvancesForGlyphs(type, .horizontal, ids, &advance, 1)
    return (path: path, advance: Double(advance.width))
  }

  /// A character as an outline filling the unit square, top edge first.
  private func glyph(_ c: Character) -> Glyph? {
    if let known = glyphs[c] { return known }
    guard let drawn = Self.outline(c, Self.displayFont) else { return nil }
    let box = drawn.path.boundingBoxOfPath
    guard !box.isNull, box.width > 1, box.height > 1 else { return nil }
    var unit = CGAffineTransform(a: 1 / box.width, b: 0, c: 0, d: -1 / box.height,
      tx: -box.minX / box.width, ty: box.maxY / box.height)
    guard let square = drawn.path.copy(using: &unit) else { return nil }
    let made = Glyph(path: square, width: Double(box.width) / 1_000,
      height: Double(box.height) / 1_000)
    glyphs[c] = made
    return made
  }

  private func captionGlyph(_ c: Character) -> (path: CGPath, advance: Double) {
    if let known = captionGlyphs[c] { return known }
    let blank: CGPath = CGMutablePath()
    let made = Self.outline(c, Self.captionFont) ?? (path: blank, advance: 104)
    captionGlyphs[c] = made
    return made
  }

  /// Loudness of the line alone, so only a sounding character shivers.
  private func loudness(_ t: Double, _ u: Unit) -> Double {
    let sample = Int(t * 48_000)
    var most = 0.0
    for e in u.events where e.active(sample) {
      let share = Double((sample - e.start) % 1_600) / 1_600
      let level = Self.mix(Double(e.level(sample)), Double(e.level(sample + 1_600)), share)
      most = max(most, level)
    }
    return most
  }

  private func knock(_ t: Double, _ u: Unit, _ amount: Double) -> Double {
    var sum = 0.0
    for on in u.on where t > on && t < on + 0.4 {
      let age = t - on
      sum += amount * exp(-age / 0.07) * sin(2 * Double.pi * age / 0.22)
    }
    return sum
  }

  // MARK: pictures

  /// Fills 1080 x 1920 whatever the shape of the recording; wider ones keep
  /// their width so the subject can be centred.
  static func framed(_ picture: CIImage) -> CIImage {
    let e = picture.extent
    let scale = max(width / Double(e.width), height / Double(e.height))
    let wide = max(width, (Double(e.width) * scale).rounded()), tall = Double(e.height) * scale
    let place = move(-Double(e.minX), -Double(e.minY)).concatenating(Self.scale(scale, scale))
      .concatenating(move(0, (height - tall) / 2))
    return picture.clampedToExtent().transformed(by: place)
      .cropped(to: CGRect(x: 0, y: 0, width: wide, height: height))
  }

  static func move(_ x: Double, _ y: Double) -> CGAffineTransform {
    CGAffineTransform(translationX: CGFloat(x), y: CGFloat(y))
  }

  static func scale(_ x: Double, _ y: Double) -> CGAffineTransform {
    CGAffineTransform(scaleX: CGFloat(x), y: CGFloat(y))
  }

  /// Top-left layout to Core Image's bottom-left, and back.
  static func up(_ t: CGAffineTransform) -> CGAffineTransform {
    let flip = scale(1, -1).concatenating(move(0, height))
    return flip.concatenating(t).concatenating(flip)
  }

  /// The recording itself in a box, always filling it, always looking at the
  /// subject.
  private func clip(
    _ f: Frame, _ x: Double, _ y: Double, _ w: Double, _ h: Double, zoom: Double = 1
  ) -> CIImage {
    if w < 2 || h < 2 { return CIImage.empty() }
    let look = f.look
    var z = max(w / Self.width, h / Self.height)
    if let box = look.box, !look.seated {
      z = max(z, min(w / Double(box.width), h / Double(box.height)) * 0.92)
    }
    z *= zoom * (1 + f.pop)
    let sw = w / z, sh = h / z
    let sx = min(max(0, Double(look.focus.x) - sw / 2), max(0, look.width - sw))
    let sy = min(max(0, Double(look.focus.y) - sh / 2), max(0, Self.height - sh))
    let place = Self.move(-sx, -sy).concatenating(Self.scale(z, z)).concatenating(Self.move(x, y))
    return Self.grade(f.picture).transformed(by: Self.up(place))
      .cropped(to: CGRect(x: x, y: Self.height - y - h, width: w, height: h))
  }

  /// How far a wide recording is shifted so the subject stands in the middle.
  private func shift(_ look: Look) -> Double {
    min(max(0, Double(look.focus.x) - Self.width / 2), look.width - Self.width)
  }

  /// The place, dyed one colour; an even brightness keeps any ink readable.
  private func room(_ f: Frame, live: Bool = false) -> CIImage {
    let look = f.look
    let contrast = look.box == nil ? 0.34 : 0.6
    let gain = 0.88 / max(0.2, 0.5 + (look.light - 0.5) * contrast)
    let dyed = Self.encoded(live ? f.picture : look.plate, Self.dye,
      [f.ground.vector, contrast, gain])
    let place = Self.move(-shift(look) - Self.width / 2, -Self.height / 2)
      .concatenating(Self.scale(1.07, 1.07))
      .concatenating(Self.move(Self.width / 2, Self.height / 2))
    return dyed.transformed(by: place)
  }

  /// The subject in its dyed place, as filmed; a view stays itself.
  private func stage(_ f: inout Frame) {
    guard let box = f.look.box else {
      let zoom = 1.06 + 0.05 * max(0, f.t - f.scene.start)
      f.back = clip(f, 0, 0, Self.width, Self.height, zoom: zoom)
      return
    }
    f.back = room(f, live: f.look.seated)
    var figure: CIImage?
    if f.look.seated {
      figure = subject(f, x: Double(f.look.focus.x) - shift(f.look), y: Double(box.minY),
        crown: false)
    } else {
      let z = min(940 / Double(box.width), 1_300 / Double(box.height)), q = knock(f.t, f.unit, 1)
      figure = subject(f, x: Self.width / 2, y: Self.height / 2 + Double(box.height) * z / 2,
        foot: true, scale: z * 1.04, sx: 1 + 0.05 * q, sy: 1 - 0.07 * q)
    }
    if let figure { f.back = figure.composited(over: f.back) }
  }

  /// The subject, cut out: the middle of its top (or foot) is put at (x, y).
  private func subject(
    _ f: Frame, x: Double, y: Double, foot: Bool = false, scale: Double = 1, sx: Double = 1,
    sy: Double = 1, tinted: Bool = false, crown: Bool = true
  ) -> CIImage? {
    guard let box = f.look.box, let mask = f.mask else { return nil }
    let middle = Double(box.midX), top = Double(box.minY), base = Double(box.maxY)
    var figure = Self.grade(f.picture, tinted ? f.ground : nil)
      .applyingFilter("CIBlendWithMask", parameters: [
        kCIInputBackgroundImageKey: CIImage.empty(), kCIInputMaskImageKey: mask.image,
      ]).cropped(to: f.picture.extent)
    if crown, f.look.seated, top < 24 {
      // a head cropped by the frame gets a round crown
      let round = Self.scale(max(1, Double(box.width) / Self.width), 1)
        .concatenating(Self.move(middle, 0))
      figure = figure.applyingFilter("CISourceInCompositing", parameters: [
        kCIInputBackgroundImageKey: Self.crown.transformed(by: round),
      ])
    }
    if !f.look.seated, let soft = Self.shadow {
      let under = Self.scale(Double(box.width) * 0.0046, 0.44)
        .concatenating(Self.move(middle, Self.height - base + 26))
      figure = figure.composited(over: soft.transformed(by: under))
    }
    let place = Self.move(-middle, foot ? -base : -top)
      .concatenating(Self.scale(scale * sx, scale * sy)).concatenating(Self.move(x, y))
    return figure.transformed(by: Self.up(place))
  }

  private func mask(_ e: MadVideoEvent, _ sample: Int, _ picture: CIImage) -> MadMask? {
    let key = "\(e.assetId)#\(e.sourceSample(sample) / 1_600)"
    if let known = masks[key] { return known }
    guard let made = masker(picture), made.coverage > 0.03 else { return lastMask[e.assetId] }
    if maskOrder.count >= 90 { masks.removeValue(forKey: maskOrder.removeFirst()) }
    masks[key] = made
    maskOrder.append(key)
    lastMask[e.assetId] = made
    return made
  }

  /// The recording with whoever stands in it painted out by the colours around
  /// them, and how bright it is. Dyed, nobody can tell.
  func background(_ picture: CIImage, _ mask: MadMask?) -> (plate: CIImage, light: Double) {
    let wide = Double(picture.extent.width)
    let rows = 96, columns = max(8, Int(wide / 20)), count = rows * columns
    let shrink = Self.scale(Double(columns) / wide, Double(rows) / Self.height)
    var pixels = read(picture.clampedToExtent().transformed(by: shrink), columns, rows)
    var hidden = [Bool](repeating: false, count: count)
    if let mask {
      let cover = read(mask.image.transformed(by: shrink), columns, rows)
      for y in 0..<rows {
        for x in 0..<columns where cover[(y * columns + x) * 4] > 50 {
          for ny in max(0, y - 2)...min(rows - 1, y + 2) {
            for nx in max(0, x - 2)...min(columns - 1, x + 2) { hidden[ny * columns + nx] = true }
          }
        }
      }
    }
    let covered = hidden.contains(true) && hidden.contains(false)
    if covered { Self.paintOut(&pixels, hidden, columns, rows) }
    var sum = 0.0
    for i in 0..<count {
      let r = Double(pixels[i * 4]), g = Double(pixels[i * 4 + 1]), b = Double(pixels[i * 4 + 2])
      sum += 0.2126 * r + 0.7152 * g + 0.0722 * b
    }
    var plate = picture
    if covered {
      for i in 0..<count where !hidden[i] {
        for c in 0..<4 { pixels[i * 4 + c] = 0 }
      }
      let patch = CIImage(bitmapData: Data(pixels), bytesPerRow: columns * 4,
        size: CGSize(width: columns, height: rows), format: .RGBA8, colorSpace: Self.videoSpace)
      plate = patch.clampedToExtent().transformed(by: shrink.inverted())
        .cropped(to: picture.extent).composited(over: picture)
    }
    let baked = renderContext.withRenderer { renderer, _ in
      renderer.createCGImage(plate, from: picture.extent, format: .RGBA8,
        colorSpace: Self.videoSpace)
    }
    if let baked { plate = CIImage(cgImage: baked) }
    return (plate: plate, light: sum / 255 / Double(count))
  }

  private func read(_ image: CIImage, _ columns: Int, _ rows: Int) -> [UInt8] {
    var bytes = [UInt8](repeating: 0, count: rows * columns * 4)
    let area = CGRect(x: 0, y: 0, width: columns, height: rows)
    bytes.withUnsafeMutableBytes { raw in
      guard let base = raw.baseAddress else { return }
      renderContext.withRenderer { renderer, _ in
        renderer.render(image, toBitmap: base, rowBytes: columns * 4, bounds: area,
          format: .RGBA8, colorSpace: Self.videoSpace)
      }
    }
    return bytes
  }

  /// Colours creep in from the edges until nothing is left, then settle.
  private static func paintOut(
    _ pixels: inout [UInt8], _ hidden: [Bool], _ columns: Int, _ rows: Int
  ) {
    var colors = pixels.map { Float($0) }
    var known = hidden.map { !$0 }
    func pass(_ wanted: [Bool]) {
      let from = colors, ready = known
      for y in 0..<rows {
        for x in 0..<columns where wanted[y * columns + x] {
          var r: Float = 0, g: Float = 0, b: Float = 0, count: Float = 0
          for ny in max(0, y - 1)...min(rows - 1, y + 1) {
            for nx in max(0, x - 1)...min(columns - 1, x + 1) where ready[ny * columns + nx] {
              let i = (ny * columns + nx) * 4
              r += from[i]
              g += from[i + 1]
              b += from[i + 2]
              count += 1
            }
          }
          if count == 0 { continue }
          let i = y * columns + x
          colors[i * 4] = r / count
          colors[i * 4 + 1] = g / count
          colors[i * 4 + 2] = b / count
          known[i] = true
        }
      }
    }
    for _ in 0..<(rows + columns) where known.contains(false) { pass(known.map { !$0 }) }
    for _ in 0..<24 { pass(hidden) }
    for i in hidden.indices where hidden[i] {
      for c in 0..<3 { pixels[i * 4 + c] = UInt8(min(255, max(0, colors[i * 4 + c]))) }
      pixels[i * 4 + 3] = 255
    }
  }

  private static let crown: CIImage = {
    // drawn at half size, then centred on x = 0 with its top edge at y = 1920
    let path = CGMutablePath()
    path.move(to: CGPoint(x: 0, y: 1_960))
    path.addLine(to: CGPoint(x: 0, y: 560))
    path.addCurve(to: CGPoint(x: 580, y: 0), control1: CGPoint(x: 80, y: 130),
      control2: CGPoint(x: 300, y: 0))
    path.addCurve(to: CGPoint(x: 1_160, y: 600), control1: CGPoint(x: 880, y: 0),
      control2: CGPoint(x: 1_100, y: 150))
    path.addLine(to: CGPoint(x: 1_160, y: 1_960))
    path.closeSubpath()
    guard let g = CGContext(data: nil, width: 580, height: 960, bitsPerComponent: 8,
      bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
    else { return CIImage(color: .white) }
    g.translateBy(x: 0, y: 960)
    g.scaleBy(x: 0.5, y: -0.5)
    g.addPath(path)
    g.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
    g.fillPath()
    guard let image = g.makeImage() else { return CIImage(color: .white) }
    return CIImage(cgImage: image).transformed(by: LyricDirector.scale(2, 2)
      .concatenating(LyricDirector.move(-580, 0)))
  }()

  /// A soft round shade about the origin.
  private static let shadow: CIImage? = CIFilter(name: "CIRadialGradient", parameters: [
    "inputCenter": CIVector(x: 0, y: 0), "inputRadius0": 40, "inputRadius1": 125,
    "inputColor0": CIColor(red: 0, green: 0, blue: 0, alpha: 0.38),
    "inputColor1": CIColor(red: 0, green: 0, blue: 0, alpha: 0),
  ])?.outputImage?.cropped(to: CGRect(x: -125, y: -125, width: 250, height: 250))

  private static func solid(_ c: Tint) -> CIImage {
    let exact = CIColor(red: CGFloat(c.r), green: CGFloat(c.g), blue: CGFloat(c.b), alpha: 1,
      colorSpace: videoSpace)
    return CIImage(color: exact ?? CIColor(cgColor: c.cg))
  }

  private static func grade(_ image: CIImage, _ tint: Tint? = nil) -> CIImage {
    let amount = tint == nil ? 0.0 : 0.16
    return encoded(image, lift, [(tint ?? Tint(0xffffff)).vector, amount])
  }

  /// Both looks are written for the numbers a viewer sees, not linear light.
  private static func encoded(_ image: CIImage, _ kernel: CIColorKernel, _ values: [Any]) -> CIImage {
    guard let seen = image.matchedFromWorkingSpace(to: videoSpace),
      let drawn = kernel.apply(extent: seen.extent, arguments: [seen] + values),
      let out = drawn.matchedToWorkingSpace(from: videoSpace)
    else { return image }
    return out
  }

  private static func colorKernel(_ source: String) -> CIColorKernel {
    guard let kernel = CIColorKernel(source: source) else {
      fatalError("文字MV colour kernel failed to compile")
    }
    return kernel
  }

  private static let lift = colorKernel("""
    kernel vec4 lyricLift(__sample pixel, vec3 tint, float amount) {
      vec4 straight = unpremultiply(pixel);
      vec3 c = clamp(straight.rgb, 0.0, 1.0);
      c = clamp((c - 0.5) * 1.08 + 0.5, 0.0, 1.0) * 1.1;
      float grey = dot(c, vec3(0.2126, 0.7152, 0.0722));
      c = clamp(mix(vec3(grey), c, 1.05), 0.0, 1.0);
      c = mix(c, c * tint, amount);
      return premultiply(vec4(c, straight.a));
    }
    """)

  private static let dye = colorKernel("""
    kernel vec4 lyricDye(__sample pixel, vec3 dyed, float contrast, float gain) {
      vec4 straight = unpremultiply(pixel);
      float grey = dot(clamp(straight.rgb, 0.0, 1.0), vec3(0.2126, 0.7152, 0.0722));
      float v = clamp(((grey - 0.5) * contrast + 0.5) * gain, 0.0, 1.0);
      return premultiply(vec4(dyed * v, straight.a));
    }
    """)

  /// Letters are drawn into a few pages in turn, so the page a frame is still
  /// being composed from is never the one being written.
  private func nextPage(_ width: Int, _ height: Int) throws -> CVPixelBuffer {
    if let first = pages.first, CVPixelBufferGetWidth(first) != width { pages = [] }
    if pages.count == 3 {
      turn = (turn + 1) % 3
      return pages[turn]
    }
    var made: CVPixelBuffer?
    let attributes: [String: Any] = [
      kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any](),
      kCVPixelBufferCGBitmapContextCompatibilityKey as String: true,
    ]
    let status = CVPixelBufferCreate(nil, width, height, kCVPixelFormatType_32BGRA,
      attributes as CFDictionary, &made)
    guard status == kCVReturnSuccess, let page = made else { throw VideoRenderError.writerFailed }
    pages.append(page)
    turn = pages.count - 1
    return page
  }

  // MARK: motion

  static func clamp(_ x: Double) -> Double { min(1, max(0, x)) }
  static func mix(_ a: Double, _ b: Double, _ k: Double) -> Double { a + (b - a) * k }
  static func smooth(_ x: Double) -> Double {
    let c = clamp(x)
    return c * c * (3 - 2 * c)
  }

  /// Quick, one overshoot, settled in a fifth of a second.
  static func spring(_ x: Double, _ z: Double = 21, _ w: Double = 40) -> Double {
    if x <= 0 { return 0 }
    let swing = cos(w * x) + z / w * sin(w * x)
    return 1 - exp(-z * x) * swing
  }

  private static func follow(
    _ t: Double, _ from: Double, _ stops: [(Double, Double)], _ z: Double = 21, _ w: Double = 40
  ) -> Double {
    var value = from, last = from
    for (at, to) in stops {
      value += (to - last) * spring(t - at + lead, z, w)
      last = to
    }
    return value
  }

  private static func kick(_ t: Double, _ at: Double, _ fade: Double) -> Double {
    t < at ? 0 : exp(-(t - at) / fade)
  }

  private static func random(_ n: Double) -> Double {
    let v = sin(n * 127.1 + 311.7) * 43_758.5453
    return v - v.rounded(.down)
  }
}
