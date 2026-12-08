import 'dart:math' as math;

/// The three parts of a song, as the app's scores have them.
enum DraftPart {
  /// Sung by the recorded voices, one note at a time.
  melody(base: 60, limit: 96, stack: 1),

  /// The low part under it, one note at a time.
  bass(base: 36, limit: 48, stack: 1),

  /// The harmony: up to four notes sounding together.
  chords(base: 48, limit: 80, stack: 4);

  const DraftPart({
    required this.base,
    required this.limit,
    required this.stack,
  });

  /// The MIDI pitch of the bottom row.
  final int base;

  /// The most notes the part may hold, as `fitScore` keeps them.
  final int limit;

  /// How many of its notes may sound at once.
  final int stack;
}

/// Major or minor: which seven notes the rows stand for.
enum DraftMood {
  bright([0, 2, 4, 5, 7, 9, 11]),
  wistful([0, 2, 3, 5, 7, 8, 10]);

  const DraftMood(this.scale);

  /// Semitones above the tonic of each scale step.
  final List<int> scale;
}

/// How many notes the dice put in a bar.
enum DraftPace { calm, steady, lively }

/// One note of a draft: from [step] (an eighth note) for [length] steps on
/// [row] (a scale step above the part's base).
final class DraftNote {
  DraftNote(this.step, this.length, this.row);

  final int step;
  int length;
  final int row;

  int get end => step + length;

  @override
  String toString() => 'DraftNote($step, $length, $row)';
}

/// What a tap on the roll did.
enum DraftTap {
  placed,
  removed,

  /// Four chord notes already sound there.
  stackFull,

  /// The part holds as many notes as a song may.
  partFull,
}

/// A song being made on the phone: eight bars of eighth-note steps, rows of
/// the scale over two octaves for each part, and the chord of each bar that
/// the dice write to. It becomes a score in the format of the bundled songs.
final class SongDraft {
  SongDraft({this.mood = DraftMood.bright});

  static const bars = 8;
  static const stepsPerBar = 8;
  static const steps = bars * stepsPerBar;

  /// Two octaves and the top tonic.
  static const rows = 15;
  static const ticksPerStep = 240;

  DraftMood mood;

  /// The scale step each bar's chord is built on, as the dice chose it.
  List<int> chords = const [0, 4, 5, 3, 0, 4, 3, 0];

  final Map<DraftPart, List<DraftNote>> _notes = {
    for (final part in DraftPart.values) part: <DraftNote>[],
  };

  List<DraftNote> notes(DraftPart part) => List.unmodifiable(_notes[part]!);

  bool get isEmpty => _notes.values.every((notes) => notes.isEmpty);
  bool get hasMelody => _notes[DraftPart.melody]!.isNotEmpty;

  /// The MIDI pitch of [row] in [part].
  int pitch(DraftPart part, int row) =>
      part.base + 12 * (row ~/ 7) + mood.scale[row % 7];

  /// The notes of [part] sounding during [step].
  List<DraftNote> sounding(DraftPart part, int step) => [
    for (final note in _notes[part]!)
      if (note.step <= step && step < note.end) note,
  ];

  DraftNote? noteAt(DraftPart part, int step, int row) {
    for (final note in sounding(part, step)) {
      if (note.row == row) return note;
    }
    return null;
  }

  /// Removes the note of [part] on [row] at [step], or places a one-step
  /// note there. In the melody and the bass a note already sounding stops
  /// where the new one starts.
  (DraftTap, DraftNote?) tap(DraftPart part, int step, int row) {
    RangeError.checkValueInInterval(step, 0, steps - 1, 'step');
    RangeError.checkValueInInterval(row, 0, rows - 1, 'row');
    final notes = _notes[part]!;
    final hit = noteAt(part, step, row);
    if (hit != null) {
      notes.remove(hit);
      return (DraftTap.removed, null);
    }
    final here = sounding(part, step);
    if (part.stack > 1 && here.length >= part.stack) {
      return (DraftTap.stackFull, null);
    }
    final replaced = part.stack == 1
        ? here.where((note) => note.step == step).length
        : 0;
    if (notes.length - replaced >= part.limit) {
      return (DraftTap.partFull, null);
    }
    if (part.stack == 1) {
      for (final note in here) {
        note.length = step - note.step;
      }
      notes.removeWhere((note) => note.length <= 0);
    }
    final note = DraftNote(step, 1, row);
    notes.add(note);
    return (DraftTap.placed, note);
  }

  /// Makes [note] of [part] [length] steps long, as far as the end of the
  /// song. In the melody and the bass the notes it now covers go; in the
  /// chords it stops short of a moment that would have five notes. Returns
  /// whether the length changed.
  bool stretch(DraftPart part, DraftNote note, int length) {
    var wanted = length.clamp(1, steps - note.step);
    if (part.stack == 1) {
      _notes[part]!.removeWhere(
        (other) =>
            other != note &&
            other.step > note.step &&
            other.step < note.step + wanted,
      );
    } else {
      for (var k = note.length; k < wanted; k++) {
        final others = sounding(part, note.step + k).where((n) => n != note);
        if (others.length >= part.stack) {
          wanted = k;
          break;
        }
      }
    }
    if (wanted == note.length) return false;
    note.length = wanted;
    return true;
  }

  void clear() {
    for (final notes in _notes.values) {
      notes.clear();
    }
  }

  /// The chord sounding at the start of [bar]: a name, '自由' for notes that
  /// make no chord of the scale, or null for none.
  String? chordName(int bar) {
    final degrees = {
      for (final note in sounding(DraftPart.chords, bar * stepsPerBar))
        note.row % 7,
    };
    if (degrees.isEmpty) return null;
    for (var root = 0; root < 7; root++) {
      if ([0, 2, 4].every((k) => degrees.contains((root + k) % 7))) {
        return (mood == DraftMood.bright ? _brightNames : _wistfulNames)[root];
      }
    }
    return '自由';
  }

  static const _brightNames = ['C', 'Dm', 'Em', 'F', 'G', 'Am', 'B°'];
  static const _wistfulNames = ['Cm', 'D°', 'E♭', 'Fm', 'Gm', 'A♭', 'B♭'];

  /// Writes bars [from] to [to] (all of them by default) with the dice: a
  /// common chord progression, a melody on its chord notes with small steps
  /// between, bars five and six answering bars one and two, the last bar
  /// home on the tonic, and a bass and chords under it. With [only], just
  /// that part is written again, over the chords already chosen.
  void roll(
    math.Random random, {
    DraftPace pace = DraftPace.steady,
    int from = 0,
    int to = bars,
    DraftPart? only,
  }) {
    if (only == null && from == 0 && to == bars) {
      const progressions = [
        [0, 4, 5, 3],
        [0, 5, 3, 4],
        [0, 3, 4, 0],
        [5, 3, 0, 4],
      ];
      final p = progressions[random.nextInt(progressions.length)];
      chords = [...p, ...p.take(3), 0];
    }
    for (final part in only == null ? DraftPart.values : [only]) {
      _notes[part]!.removeWhere(
        (note) =>
            note.step >= from * stepsPerBar && note.step < to * stepsPerBar,
      );
      switch (part) {
        case DraftPart.melody:
          _rollMelody(random, pace, from, to);
        case DraftPart.bass:
          _rollBass(pace, from, to);
        case DraftPart.chords:
          _rollChords(pace, from, to);
      }
      _notes[part]!.sort((a, b) => a.step - b.step);
    }
  }

  void _rollMelody(math.Random random, DraftPace pace, int from, int to) {
    const rhythms = [
      [(0, 4), (4, 4)],
      [(0, 2), (2, 2), (4, 2), (6, 2)],
      [(0, 3), (3, 1), (4, 2), (6, 2)],
      [(0, 1), (1, 1), (2, 2), (4, 1), (5, 1), (6, 2)],
    ];
    const steps = [-2, -1, -1, 1, 1, 2];
    final melody = _notes[DraftPart.melody]!;
    var row = 7 + random.nextInt(3);
    final made = <int, List<DraftNote>>{};
    for (var bar = from; bar < to; bar++) {
      final answered = made[bar - 4];
      if (bar >= 4 && bar < 6 && answered != null) {
        made[bar] = [
          for (final note in answered)
            DraftNote(note.step + 4 * stepsPerBar, note.length, note.row),
        ];
        melody.addAll(made[bar]!);
        continue;
      }
      made[bar] = [];
      final rhythm = rhythms[math.min(3, pace.index + random.nextInt(2))];
      for (final (start, length) in rhythm) {
        final last = bar == bars - 1 && start >= 4;
        if (last) {
          row = 7;
        } else if (start % 4 == 0) {
          final target = (chords[bar] + [0, 2, 4][random.nextInt(3)]) % 7;
          row = (target - row).abs() <= (target + 7 - row).abs()
              ? target
              : target + 7;
        } else {
          row = (row + steps[random.nextInt(steps.length)]).clamp(0, rows - 1);
        }
        final note = DraftNote(
          bar * stepsPerBar + start,
          last ? stepsPerBar - start : length,
          row,
        );
        melody.add(note);
        made[bar]!.add(note);
        if (last) break;
      }
    }
  }

  void _rollBass(DraftPace pace, int from, int to) {
    const shapes = [
      [(0, 8, 0)],
      [(0, 4, 0), (4, 4, 4)],
      [(0, 2, 0), (2, 2, 7), (4, 2, 0), (6, 2, 4)],
    ];
    for (var bar = from; bar < to; bar++) {
      final shape = bar == bars - 1 ? shapes.first : shapes[pace.index];
      for (final (start, length, above) in shape) {
        _notes[DraftPart.bass]!.add(
          DraftNote(
            bar * stepsPerBar + start,
            length,
            math.min(rows - 1, chords[bar] + above),
          ),
        );
      }
    }
  }

  void _rollChords(DraftPace pace, int from, int to) {
    // three notes a hit; the lively rhythm stays under the part's limit
    const shapes = [
      [(0, 8)],
      [(0, 4), (4, 4)],
      [(0, 3), (3, 3), (6, 2)],
    ];
    for (var bar = from; bar < to; bar++) {
      final shape = bar == bars - 1 ? shapes.first : shapes[pace.index];
      for (final (start, length) in shape) {
        for (final above in const [0, 2, 4]) {
          _notes[DraftPart.chords]!.add(
            DraftNote(bar * stepsPerBar + start, length, chords[bar] + above),
          );
        }
      }
    }
  }

  /// `[melody, bass, chords]`, each note `[start tick, duration tick, pitch]`
  /// at 480 ticks per beat, in time order.
  List<List<List<int>>> toScore() => [
    for (final part in DraftPart.values)
      [
        for (final note in [
          ..._notes[part]!,
        ]..sort((a, b) => a.step != b.step ? a.step - b.step : a.row - b.row))
          [
            note.step * ticksPerStep,
            note.length * ticksPerStep,
            pitch(part, note.row),
          ],
      ],
  ];
}
