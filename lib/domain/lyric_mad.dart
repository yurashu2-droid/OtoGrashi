part of 'mad_arranger.dart';

// Nigero! Matte! at 160 BPM. The names are score positions, never captions.
// Each slot selects a voice, a target window (ms) and a take.
const _slots = <String, (int, int, int)>{
  'final': (2, 760, 0),
  'run': (0, 425, 0),
  'run2': (0, 425, 1),
  'run3': (0, 425, 2),
  'ni': (0, 140, 0),
  'hey': (2, 215, 0),
  'stop': (2, 730, 0),
  'freeze': (2, 1360, 0),
  'all': (2, 1430, 0),
  'wait': (1, 620, 0),
  'little': (1, 240, 0),
  'matte': (1, 355, 0),
  'eh': (3, 145, 0),
  'ee': (3, 315, 0),
  'what': (3, 935, 0),
  'nani': (3, 320, 0),
  'why': (4, 390, 0),
  'follow': (4, 1320, 0),
  'how': (5, 1160, 0),
};

// Beat, slot, length in beats (0 = natural), pitches (empty = spoken).
const _lines = <(double, String, double, List<int>)>[
  (0.07, 'all', 3.66, []),
  (4.0, 'run', 0, []),
  (5.25, 'run2', 0, []),
  (6.5, 'run3', 0, []),
  (7.55, 'wait', 0, []),
  (9.5, 'nani', 0.78, [67, 69]),
  (10.52, 'nani', 0.78, [71, 73]),
  (11.53, 'what', 2.57, []),
  (15.02, 'little', 0.64, []),
  (16, 'run', 1.39, [71, 74, 78]),
  (17.49, 'run2', 1.38, [71, 69, 67]),
  (19, 'wait', 1.89, []),
  (21, 'matte', 0.95, [66, 64]),
  (22, 'run3', 1.59, [69, 73, 76]),
  (24, 'freeze', 3.82, [54, 57, 61, 61, 59, 57, 54, 52, 54, 57, 59]),
  (28, 'eh', 0, []),
  (28.53, 'ee', 0.79, [71, 74]),
  (29.51, 'what', 2.43, []),
  (32, 'why', 1, [59, 62]),
  (33, 'why', 0.92, [62, 64]),
  (34, 'follow', 3.67, []),
  (38, 'little', 0.65, [66, 64]),
  (38.75, 'matte', 0.99, [61, 66]),
  (40, 'run2', 1.28, [71, 74, 78]),
  (41.5, 'run3', 1.2, [78, 76, 74]),
  (43, 'how', 3.28, []),
  (48.16, 'follow', 0, []),
  (52, 'ee', 0, []),
  (53.04, 'what', 0, []),
  (55.44, 'hey', 0.48, []),
  (56, 'stop', 1.91, []),
  (58, 'stop', 1.91, []),
  (60.0, 'ni', 0.35, [66]),
  (60.5, 'ni', 0.35, [68]),
  (61.0, 'ni', 0.35, [71]),
  (61.5, 'ni', 0.35, [74]),
  (62.26, 'wait', 0, []),
  (64, 'run', 1.39, [73, 76, 80]),
  (65.49, 'run2', 1.38, [73, 71, 69]),
  (67, 'wait', 1.89, []),
  (69, 'matte', 0.95, [68, 66]),
  (70, 'run3', 1.59, [71, 75, 78]),
  (72.0, 'ni', 0.41, [68]),
  (72.5, 'ni', 0.41, [71]),
  (73.0, 'ni', 0.41, [73]),
  (73.5, 'run', 1.42, [75, 78, 80]),
  (75, 'run2', 1.22, [75, 73, 71]),
  (76.52, 'what', 2.84, []),
  (79.5, 'hey', 0.41, []),
  (80, 'why', 1, [61, 64]),
  (81, 'why', 0.92, [64, 66]),
  (82, 'wait', 1.84, []),
  (84, 'stop', 1.9, []),
  (86, 'run3', 1.56, [72, 75, 80]),
  (88, 'how', 2.9, []),
  (91, 'nani', 0.72, [76, 78]),
  (92, 'what', 2.81, []),
  (96, 'run3', 1.54, [76, 78, 73]),
  (98.02, 'how', 0, []),
  (101.55, 'hey', 0, []),
];

// Match the entire cast at once. For fewer than six takes, use each once
// before doubling up. A quiet but usable take still gets a speaking part.
List<_Voice> _cast(List<_Voice> pool) {
  const targets = [
    (65, 430, 2.1),
    (57, 625, 1.6),
    (46, 1430, 1.35),
    (65, 940, 1.45),
    (50, 1240, 1.15),
    (58, 1020, 1.25),
  ];
  final path = <_Voice>[];
  var best = <_Voice>[];
  var cost = double.infinity;
  void visit(double sum) {
    if (sum >= cost) return;
    if (path.length == 6) {
      cost = sum;
      best = path.toList();
      return;
    }
    final (pitch, ms, weight) = targets[path.length];
    for (final v in pool) {
      if (path.skip(path.length - path.length % pool.length).contains(v)) {
        continue;
      }
      final penalty =
          math.log(v.whole.length / (48 * ms)).abs() * weight +
          (v.medianMidi - pitch).abs() / 10;
      path.add(v);
      visit(sum + penalty);
      path.removeLast();
    }
  }

  visit(0);
  return best;
}

_Span _take(_Voice v, String slot) {
  final (_, ms, index) = _slots[slot]!;
  final range = v.whole;
  final length = math.min(ms * 48, range.length);
  final last = range.end - length;
  final int goal = switch (slot) {
    'matte' => last,
    'what' => (v.longest.start + v.longest.length ~/ 2 - length ~/ 2).clamp(
      range.start,
      last,
    ),
    _ => range.start + math.min<int>(index * length, last - range.start),
  };
  // Prefer the nearest syllable boundary over cutting through a vowel.
  var start = goal;
  var distance = math.min(length ~/ 3, 4800);
  for (final s in v.syllables) {
    if (s.start >= range.start &&
        s.start <= last &&
        (s.start - goal).abs() < distance) {
      start = s.start;
      distance = (s.start - goal).abs();
    }
  }
  // Later takes can land in a pause between two shouts. In that case
  // anchor the slice on the nearest active region of the same recording.
  final overlap = v.byLength.fold<int>(
    0,
    (sum, region) =>
        sum +
        math.max(
          0,
          math.min(start + length, region.end) - math.max(start, region.start),
        ),
  );
  if (overlap < length ~/ 3) {
    final closest = v.byLength.reduce(
      (a, b) => (a.start - goal).abs() <= (b.start - goal).abs() ? a : b,
    );
    start = closest.start.clamp(range.start, last);
  }
  return _Span(start, length);
}

const _chords = [
  [31, 55, 59, 62, 66],
  [33, 57, 61, 64, 71],
  [30, 54, 57, 61, 64],
  [35, 54, 59, 62, 66],
  [28, 52, 55, 59, 62],
  [30, 54, 58, 61, 64],
  [35, 54, 59, 62, 66],
  [33, 52, 57, 61, 64],
];

Arrangement arrangeLyricMad({
  required List<AnalyzedClip> clips,
  required ArrangementStyle style,
  required int seed,
  required MelodyTemplate melodyTemplate,
  required int seconds,
}) {
  if (!const [15, 30, 39].contains(seconds) ||
      clips.length > 6 ||
      clips.map((c) => c.assetId).toSet().length != clips.length) {
    throw const MediaContractException('Invalid lyric MAD inputs.');
  }
  final audible = clips.where((c) => c.isUsable).toList();
  if (audible.isEmpty) {
    throw ArrangementRejected(
      reason: clips.isEmpty
          ? ArrangementRejectionReason.noSources
          : ArrangementRejectionReason.allSilent,
      assetIds: clips.map((c) => c.assetId).toList(),
    );
  }
  final b = _MadBuilder(
    clips: clips,
    audible: audible,
    seed: seed,
    melodic: melodyTemplate != MelodyTemplate.none,
    scoreNotes: MelodyTemplate.voicePop.scoreNotes,
    total: seconds * _sampleRate,
  );
  final cast = _cast(b.voices.where((v) => v.clip.isUsable).toList());
  const beat = 18000;
  final first = 104 - b.total ~/ beat;
  int at(num t) => ((t - first) * beat).round();
  for (final (index, line) in _lines.indexed) {
    final (t, name, beats, notes) = line;
    if (t < first) continue;
    final slot = index == _lines.length - 1 && cast[2].whole.length < 760 * 48
        ? 'final'
        : name;
    final v = cast[_slots[slot]!.$1];
    final take = _take(v, slot);
    final room =
        (index + 1 < _lines.length ? at(_lines[index + 1].$1) : b.total) -
        at(t) -
        480;
    final limit = math.min(
      room,
      beats == 0 ? take.length : (beats * beat).round(),
    );
    final sing = b.melodic && notes.isNotEmpty;
    final len = math.min(limit, sing ? take.length * 2 : take.length);
    final read = sing ? math.min(take.length, len * 2) : len;
    final speed = sing ? ((read - 2) / len).clamp(.1, 2.0) : null;
    List<PitchStep> tune(int offset) => [
      for (final (i, note) in notes.indexed)
        PitchStep(
          offsetSamples: i * len ~/ notes.length,
          durationSamples:
              (i + 1) * len ~/ notes.length - i * len ~/ notes.length,
          midiNote: (note + offset).toDouble(),
        ),
    ];
    b.add(
      v,
      at(t),
      len,
      take.start,
      span: read,
      role: sing ? 'melody' : 'phrase',
      note: sing ? notes.first.toDouble() : null,
      stretch: speed,
      gain: slot == 'ni' ? .65 : .88,
      pitchSteps: sing ? tune(0) : const [],
    );
    if (sing && slot.startsWith('run')) {
      b.add(
        v,
        at(t) + 540,
        len,
        take.start,
        span: read,
        role: 'backing',
        gain: .19,
        note: notes.first - 4.0,
        stretch: speed,
        pitchSteps: tune(-4),
      );
    }
  }

  void drum(String part, num t, {double gain = 1}) {
    final (v, source) = b.kit[part]!;
    final (len, rate, level) = switch (part) {
      'kick' => (10600, .62, .94),
      'snare' => (6600, 1.42, .54),
      _ => (2600, 2.65, .26),
    };
    b.add(
      v,
      at(t),
      len,
      source,
      role: part,
      gain: gain * level,
      rate: rate,
      glide: part == 'kick' ? -20 : null,
      fadeIn: 24,
      fadeOut: len ~/ 3,
    );
  }

  void tone(
    _Voice v,
    num t,
    double d,
    int pitch,
    double gain, {
    bool bass = false,
  }) {
    if (!b.melodic) return;
    final body = v.body;
    final len = (d * beat).round();
    b.add(
      v,
      at(t),
      len,
      body.start,
      role: bass ? 'bass' : 'stab',
      gain: gain,
      span: math.min(body.length, len),
      note: pitch.toDouble(),
      fadeOut: len ~/ 4,
    );
  }

  if (first == 0) {
    for (var i = 0; i < 4; i++) {
      tone(cast[1], i + .22, .32, i.isEven ? 83 : 78, .14);
    }
    for (var i = 0; i < 3; i++) {
      drum('kick', 4 + i * 1.25, gain: .7);
      tone(cast[0], 4 + i * 1.25, .92, [71, 74, 78][i], .22);
    }
    for (var i = 8; i < 14; i++) {
      drum('kick', i, gain: .75);
      drum('hat', i + .5);
    }
  }
  // Keep the hook on a remake, but vary the answering voice and arpeggio.
  final answer = cast[[3, 5, 4][(seed - 1) % 3]];
  for (var bar = math.max(16, first); bar < 96; bar += 4) {
    final reprise = bar >= 64;
    final bridge = bar >= 48 && bar < 64;
    final i =
        (bar -
            (reprise
                ? 64
                : bridge
                ? 48
                : 16)) ~/
        4;
    final chord = _chords[i];
    final key = reprise ? 2 : 0;
    final end = bar == 60
        ? 2
        : i == 7
        ? 3
        : 4;
    final half = (bridge && bar < 56) || (reprise && i == 6);
    final kicks = half
        ? [0, 1.5, if (reprise) 3.25]
        : reprise && i.isOdd
        ? [0, .75, 1.5, 2.5, 3.25]
        : [0, 1, 2, 3];
    for (final t in kicks.where((t) => t < end)) {
      drum('kick', bar + t);
    }
    for (final t in half ? [2] : [1, 3]) {
      if (t < end) drum('snare', bar + t + .009);
    }
    for (var j = 0; j < end; j++) {
      drum('hat', bar + j + .5, gain: .8 + .2 * b.random.nextDouble());
      if (reprise && j.isOdd) drum('hat', bar + j + .76, gain: .57);
    }
    tone(b.bass, bar, half ? 1.43 : .86, chord[0] + key, .51, bass: true);
    if (end > 2) {
      tone(b.bass, bar + 2.5, .47, chord[0] + key + 7, .39, bass: true);
      if (!half) {
        tone(b.bass, bar + 1.5, .43, chord[0] + key + 12, .34, bass: true);
      }
    }
    for (var j = 1; j <= 4; j++) {
      tone(cast[1], bar + .24, .83, chord[j] + key, .13);
      if (!bridge && end == 4) {
        final step = seed.isOdd ? j : 5 - j;
        tone(answer, bar + 2 + (j - 1) * .5, .38, chord[step] + key + 12, .17);
      }
    }
    if (i == 7 || bar == 60) {
      for (var j = 0; j < 6; j++) {
        drum('snare', bar + end - 1 + j / 6, gain: .28 + .075 * j);
      }
    }
  }
  drum('kick', 96);
  tone(b.bass, 96, 1.58, 37, .54, bass: true);
  for (final n in [56, 61, 64, 68, 75]) {
    tone(cast[1], 96, 1.75, n, .17);
  }
  tone(
    cast[0],
    cast[2].whole.length < 760 * 48 ? 103.33 : 102.23,
    .63,
    85,
    .26,
  );
  b.masterEffects.add(
    MasterEffect(
      type: 'sidechain',
      startSample: 0,
      durationSamples: b.total,
      kickSamples: [
        for (final e in b.events)
          if (e.role == 'kick') e.destinationStartSample,
      ]..sort(),
    ),
  );
  return b.finish(
    leadId: cast.first.id,
    style: style,
    melodyTemplate: melodyTemplate,
    performanceMode: PerformanceMode.lyricMad,
  );
}
