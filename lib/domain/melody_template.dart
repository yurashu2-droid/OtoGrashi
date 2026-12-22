import 'midi_score_data.dart';
import 'public_domain_scores.dart';

/// Original song patterns made only from the recorded clips. Each melody slot
/// is half a bar at 128 BPM; null is a deliberate rest.
/// Casual speech and noisy recordings are musicalized at the target notes;
/// natural phrase spotlights preserve the recognizable original voices.
enum MelodyTemplate {
  none,
  hop,
  wink,
  answer,
  midiScore,
  // Public-domain songs, played from the bundled MIDI like midiScore.
  odeToJoy,
  twinkle,
  furElise,
  jingleBells,
  fate,
  canon,
  // A song the person brought in (a MIDI file, or one from the catalogue).
  // Its score travels with the project, not with the app; see [fitScore].
  imported,
  voicePop,
}

/// The order songs are offered in: tunes everyone knows first, then the
/// patterns made for this app.
const melodyChoices = <MelodyTemplate>[
  MelodyTemplate.odeToJoy,
  MelodyTemplate.twinkle,
  MelodyTemplate.canon,
  MelodyTemplate.jingleBells,
  MelodyTemplate.furElise,
  MelodyTemplate.fate,
  MelodyTemplate.voicePop,
  MelodyTemplate.hop,
  MelodyTemplate.wink,
  MelodyTemplate.answer,
  MelodyTemplate.midiScore,
  MelodyTemplate.none,
];

extension MelodyTemplateDetails on MelodyTemplate {
  /// 文字MV plays the chosen song, except where it has a piece of its own:
  /// ニゲロ！マッテ！ stands in for こえポップ, and its beat for リズムだけ.
  bool get singsAsLyrics =>
      this != MelodyTemplate.voicePop && this != MelodyTemplate.none;

  /// Songs driven by a bundled three-lane score (melody, bass, keys).
  bool get isMidiScore =>
      scoreId != null ||
      this == MelodyTemplate.voicePop ||
      this == MelodyTemplate.midiScore ||
      this == MelodyTemplate.imported;

  /// Key into [publicDomainScores], or null for the built-in patterns.
  String? get scoreId => switch (this) {
    MelodyTemplate.odeToJoy => 'ode_to_joy',
    MelodyTemplate.twinkle => 'twinkle_twinkle',
    MelodyTemplate.furElise => 'fur_elise',
    MelodyTemplate.jingleBells => 'jingle_bells',
    MelodyTemplate.fate => 'beethoven_fifth_motif',
    MelodyTemplate.canon => 'canon_in_d',
    _ => null,
  };

  /// [melody, bass, keys] notes as [start tick, duration tick, MIDI pitch].
  List<List<List<int>>> get scoreNotes => switch (this) {
    MelodyTemplate.voicePop => _voicePopScore,
    // an imported song whose own score has gone missing falls back to a tune
    // that is free to use, never to another person's work
    MelodyTemplate.imported => publicDomainScores['ode_to_joy']!,
    _ => publicDomainScores[scoreId] ?? midiScoreNotes,
  };

  String get label => switch (this) {
    MelodyTemplate.voicePop => 'こえポップ',
    MelodyTemplate.none => 'リズムだけ',
    MelodyTemplate.hop => 'はねる',
    MelodyTemplate.wink => 'スキップ',
    MelodyTemplate.answer => 'かけあい',
    MelodyTemplate.midiScore => '3パート楽譜',
    MelodyTemplate.odeToJoy => '歓喜の歌',
    MelodyTemplate.twinkle => 'きらきら星',
    MelodyTemplate.furElise => 'エリーゼのために',
    MelodyTemplate.jingleBells => 'ジングルベル',
    MelodyTemplate.fate => '運命',
    MelodyTemplate.canon => 'カノン',
    MelodyTemplate.imported => 'よみこんだ曲',
  };

  String get description => switch (this) {
    MelodyTemplate.voicePop => '声が歌になって、語尾がリズムで返ってくるオリジナル曲',
    MelodyTemplate.none => '撮った音からリズムをつくる',
    MelodyTemplate.hop => '声や生活音が、はねるメロディに変わる',
    MelodyTemplate.wink => '小刻みな音と反転カットで、MAD風に',
    MelodyTemplate.answer => '友だちの声を残して、音でかけあい',
    MelodyTemplate.midiScore => '旋律・低音・ピアノの3つのパートを、撮った音で演奏',
    MelodyTemplate.odeToJoy => 'ベートーヴェン。みんな知ってるあのメロディ',
    MelodyTemplate.twinkle => 'フランスの古いうた。やさしく、ゆっくり',
    MelodyTemplate.furElise => 'ベートーヴェン。ゆれる旋律をひとふし',
    MelodyTemplate.jingleBells => 'ピアポント。にぎやかに鈴を鳴らそう',
    MelodyTemplate.fate => 'ベートーヴェン「交響曲第5番」の動機',
    MelodyTemplate.canon => 'パッヘルベル。定番の低音進行で',
    MelodyTemplate.imported => 'MIDIから読み込んだ曲を、撮った音で演奏',
  };

  /// Sample offsets in one 90,000-sample bar. The third beat is used by the
  /// lively style; sparse and swaying keep the first two.
  List<int> get beatOffsets => switch (this) {
    MelodyTemplate.none => const [],
    MelodyTemplate.hop => const [0, 45000, 67500],
    MelodyTemplate.wink => const [0, 33750, 67500],
    MelodyTemplate.answer => const [0, 22500, 67500],
    _ => const [],
  };

  List<int> get bassOffsets => switch (this) {
    MelodyTemplate.none => const [],
    MelodyTemplate.hop => const [0, 45000],
    MelodyTemplate.wink => const [0, 56250],
    MelodyTemplate.answer => const [0, 45000],
    _ => const [],
  };

  List<int> get keysOffsets => switch (this) {
    MelodyTemplate.none => const [],
    MelodyTemplate.hop => const [22500, 67500],
    MelodyTemplate.wink => const [11250, 56250],
    MelodyTemplate.answer => const [33750, 78750],
    _ => const [],
  };

  List<MelodyNote> get notes => switch (this) {
    MelodyTemplate.none => const [],
    MelodyTemplate.hop => const [
      MelodyNote(0),
      MelodyNote(2),
      MelodyNote(3),
      MelodyNote(2),
      MelodyNote(0),
      MelodyNote(-2),
      MelodyNote(0),
      MelodyNote(3),
    ],
    MelodyTemplate.wink => const [
      MelodyNote(0),
      MelodyNote(null),
      MelodyNote(3, delayed: true),
      MelodyNote(0),
      MelodyNote(-3),
      MelodyNote(null),
      MelodyNote(2, delayed: true),
      MelodyNote(0),
    ],
    MelodyTemplate.answer => const [
      MelodyNote(-2),
      MelodyNote(-2, delayed: true),
      MelodyNote(2),
      MelodyNote(0),
      MelodyNote(-2),
      MelodyNote(3, delayed: true),
      MelodyNote(2),
      MelodyNote(0),
    ],
    // The dedicated MIDI branch uses all 148 notes in midi_score_data.dart.
    _ => const [],
  };
}

// The original one-voice demo. The three contours share the same rhythm.
// Keep a playable score even for non-speech clips and other performance modes.
final _voicePopScore = _makeVoicePopScore();

List<List<List<int>>> _makeVoicePopScore() {
  const a = [59, 62, 64, 64, 67, 64, 62, 64, 62, 59];
  const b = [60, 64, 67, 67, 64, 62, 60, 62, 60, 57];
  const end = [59, 62, 64, 64, 67, 64, 62, 59, 57, 55];
  const bars = [a, a, b, a, a, b, a, end];
  const ticks = [0, 140, 240, 390, 620, 840, 970, 1100, 1230, 1370, 1600];
  const roots = [40, 40, 36, 38, 40, 36, 38, 31];
  return [
    [
      for (final (bar, notes) in bars.indexed)
        for (final (i, pitch) in notes.indexed)
          [bar * 1920 + ticks[i], ticks[i + 1] - ticks[i], pitch],
    ],
    [
      for (final (bar, root) in roots.indexed)
        for (var beat = 0; beat < 4; beat++)
          [bar * 1920 + beat * 480 + 192, 264, beat == 3 ? root + 7 : root],
    ],
    [
      for (final (bar, root) in roots.indexed)
        for (final interval in [12, 19])
          [bar * 1920 + 240, 360, root + interval],
    ],
  ];
}

/// One 15-second song is eight 4/4 bars: 32 beats at 480 ticks.
const scoreTicks = 15360;

/// Makes a score from outside the app safe for the arrangers, whoever made
/// it: exactly three lanes (melody, bass, chords); notes inside the eight
/// bars and the MIDI range, at least [_minNoteTicks] long, in time order;
/// the melody and the bass one note at a time (of notes that start together
/// the melody keeps the highest and the bass the lowest, and a note stops
/// where the next one starts); at most four chord notes per moment; each
/// lane within five octaves; and few enough notes that a song stays within
/// its event budget. A score that already keeps these rules, like the
/// bundled ones, comes back unchanged.
List<List<List<int>>> fitScore(List<List<List<int>>> score) {
  // a 30-second song plays the eight bars twice and must stay under
  // Arrangement.maxEvents in every form; the bundled songs use up to 76, 32
  // and 52 notes
  const limits = [96, 48, 80];
  final fitted = <List<List<int>>>[];
  for (var lane = 0; lane < 3; lane++) {
    final source = lane < score.length ? score[lane] : const <List<int>>[];
    final order = [
      for (var i = 0; i < source.length; i++)
        if (source[i].length >= 3 &&
            source[i][0] >= 0 &&
            source[i][0] < scoreTicks &&
            source[i][2] >= 0 &&
            source[i][2] <= 127)
          i,
    ]..sort((a, b) => source[a][0] != source[b][0] ? source[a][0] - source[b][0] : a - b);
    final notes = <List<int>>[];
    var together = 0;
    for (final i in order) {
      final start = source[i][0], pitch = source[i][2];
      final length = start + source[i][1] > scoreTicks
          ? scoreTicks - start
          : source[i][1];
      if (length < _minNoteTicks) continue;
      if (lane == 2) {
        together = notes.isNotEmpty && notes.last[0] == start ? together + 1 : 1;
        if (together > 4) continue;
      } else if (notes.isNotEmpty) {
        final last = notes.last;
        if (last[0] == start) {
          if (lane == 0 ? pitch > last[2] : pitch < last[2]) {
            notes[notes.length - 1] = [start, length, pitch];
          }
          continue;
        }
        if (last[0] + last[1] > start) {
          last[1] = start - last[0];
          if (last[1] < _minNoteTicks) notes.removeLast();
        }
      }
      notes.add([start, length, pitch]);
    }
    if (notes.length > limits[lane]) notes.length = limits[lane];
    if (notes.isNotEmpty) {
      // far outliers come in by octaves, so one octave shift fits the lane
      final pitches = [for (final note in notes) note[2]]..sort();
      final middle = pitches[pitches.length ~/ 2];
      for (final note in notes) {
        while (note[2] > middle + 30) {
          note[2] -= 12;
        }
        while (note[2] < middle - 30) {
          note[2] += 12;
        }
      }
    }
    fitted.add(notes);
  }
  return fitted;
}

/// The arrangers cannot place a shorter note (1/32 of a beat).
const _minNoteTicks = 15;

/// The same clip may fill two roles when the user records only one long sound.
/// Missing roles are kept null rather than synthesizing an unrelated source.
final class SongRoles {
  const SongRoles({this.beat, this.bass, this.keys, this.melody});

  final String? beat;
  final String? bass;
  final String? keys;
  final String? melody;

  Map<String, Object?> toJson() => {
    if (beat != null) 'beat': beat,
    if (bass != null) 'bass': bass,
    if (keys != null) 'keys': keys,
    if (melody != null) 'melody': melody,
  };

  factory SongRoles.fromJson(Map<String, Object?> json) => SongRoles(
    beat: json['beat'] as String?,
    bass: json['bass'] as String?,
    keys: json['keys'] as String?,
    melody: json['melody'] as String?,
  );
}

final class MelodyNote {
  const MelodyNote(this.pitchSemitones, {this.delayed = false});

  /// Null denotes a deliberate rest, rather than a silent source segment.
  final int? pitchSemitones;
  final bool delayed;
}
