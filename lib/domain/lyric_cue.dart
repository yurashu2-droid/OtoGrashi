import 'dart:math' as math;

import 'arrangement.dart';

/// Word timestamps are absolute samples on the original movie timeline.
typedef SpokenWord = ({String text, int start, int duration});

/// Words on screen from the start of one sound until the next cue.
final class LyricCue {
  LyricCue(
    this.eventIndex,
    this.text,
    List<int> offsets, {
    List<int> breaks = const [],
    this.spoken = false,
  }) : offsets = List.unmodifiable(offsets),
       breaks = List.unmodifiable(breaks) {
    final length = text.runes.length;
    if (eventIndex < 0 ||
        eventIndex >= Arrangement.maxEvents ||
        text.trim().isEmpty ||
        length > maxCharacters ||
        offsets.length != length ||
        offsets.first != 0 ||
        offsets.last >= 720000 ||
        offsets.indexed.any((e) => e.$1 > 0 && e.$2 < offsets[e.$1 - 1]) ||
        breaks.indexed.any(
          (e) => e.$2 <= (e.$1 == 0 ? 0 : breaks[e.$1 - 1]) || e.$2 >= length,
        )) {
      throw const MediaContractException('Invalid lyric timing.');
    }
  }
  static const maxCharacters = 20;
  static const maxCues = 128;

  final int eventIndex;
  final String text;

  /// When each character starts, counted from the start of the event.
  final List<int> offsets;

  /// Characters that open a new word, except the first one.
  final List<int> breaks;

  /// Plain speech outside the beat: the picture leaves it alone.
  final bool spoken;

  Map<String, Object?> toJson() => {
    'eventIndex': eventIndex,
    'text': text,
    'offsets': offsets,
    if (breaks.isNotEmpty) 'breaks': breaks,
    if (spoken) 'spoken': true,
  };
  factory LyricCue.fromJson(Map<String, Object?> json) => LyricCue(
    json['eventIndex'] as int,
    json['text'] as String,
    (json['offsets'] as List).cast<int>(),
    breaks: (json['breaks'] as List? ?? const []).cast<int>(),
    spoken: json['spoken'] as bool? ?? false,
  );
}

/// One character and the stretch of the recording that says it.
typedef _Cell = ({String text, int start, int end, bool head});

final _punctuation = RegExp(r'[\s、。，！？,.!?「」『』…・]');
int _weight(String c) => 'ゃゅょぁぃぅぇぉャュョァィゥェォ'.contains(c)
    ? 1
    : c.codeUnitAt(0) >= 0x4e00 && c.codeUnitAt(0) <= 0x9fff
    ? 5
    : 3;

/// What is written while each sound plays: the recognised words, or the name
/// the person gave the sound (read as what it says), or ラ and タ for a sound
/// nobody could spell. Only characters heard in the selected take appear.
List<LyricCue> lyricCues(
  Arrangement song,
  Map<String, List<SpokenWord>> words,
  Map<String, String> labels,
  List<AnalyzedClip> clips,
) {
  final grid = {
    for (final clip in clips)
      clip.assetId: _cells(
        clip,
        words[clip.assetId] ?? const [],
        labels[clip.assetId] ?? '',
      ),
  };
  for (final id in song.sourceAssetIds) {
    grid.putIfAbsent(id, () => [(text: 'ラ', start: 0, end: 1, head: true)]);
  }
  final cues = song.playsChosenSong ? _lines(song, grid) : _hits(song, grid);
  return cues.take(LyricCue.maxCues).toList();
}

/// Subdivide each recognized word, snapping the estimated character starts
/// to nearby syllables.
List<_Cell> _cells(AnalyzedClip clip, List<SpokenWord> words, String label) {
  final cells = <_Cell>[];
  final said = clip.syllables.isNotEmpty
      ? clip.syllables
      : clip.audibleRegions.isNotEmpty
      ? clip.audibleRegions
      : [
          AudibleRegion(
            startSample: clip.sourceStartSample,
            durationSamples: clip.durationSamples,
          ),
        ];
  void write(SpokenWord word) {
    final chars = word.text
        .replaceAll(_punctuation, '')
        .runes
        .map(String.fromCharCode)
        .toList();
    final sum = chars.fold<int>(0, (s, c) => s + _weight(c));
    var used = 0;
    var start = word.start;
    for (final (i, c) in chars.indexed) {
      used += _weight(c);
      var end = word.start + (word.duration * used ~/ sum);
      if (used < sum) {
        final target = end;
        var distance = math.min((end - start) ~/ 3, 2400);
        for (final syllable in clip.syllables) {
          final d = (syllable.startSample - target).abs();
          if (d < distance) {
            end = syllable.startSample;
            distance = d;
          }
        }
      }
      cells.add((text: c, start: start, end: end, head: i == 0));
      start = end;
    }
  }

  words.forEach(write);
  if (cells.isEmpty) {
    final from = said.map((s) => s.startSample).reduce(math.min);
    final to = said
        .map((s) => s.startSample + s.durationSamples)
        .reduce(math.max);
    write((text: label, start: from, duration: to - from));
  }
  if (cells.isEmpty) {
    for (final (i, s) in said.indexed) {
      final end = s.startSample + s.durationSamples;
      final voiced =
          s.fundamentalMidiNote != null ||
          clip.voicedRuns.any(
            (r) =>
                math.min(end, r.startSample + r.durationSamples) -
                    math.max(s.startSample, r.startSample) >=
                2400,
          );
      cells.add((
        text: voiced ? 'ラ' : 'タ',
        start: s.startSample,
        end: end,
        head: i == 0,
      ));
    }
  }
  return cells;
}

/// Written only after another character: ょ, っ, ん and ー.
bool _leans(_Cell c) => !c.head && 'ゃゅょぁぃぅぇぉっんャュョァィゥェォッンー'.contains(c.text);

/// The characters one event reads, or the one closest to it.
List<int> _heard(SoundEvent e, List<_Cell> cells) {
  final from = e.sourceStartSample;
  final to = from + e.effectiveSourceDurationSamples;
  final heard = <int>[];
  var nearest = 0;
  var distance = 1 << 40;
  for (final (i, c) in cells.indexed) {
    final int overlap = math.min(c.end, to) - math.max(c.start, from);
    if (overlap > 0 && overlap * 3 >= math.min(c.end - c.start, to - from)) {
      heard.add(i);
    }
    if (-overlap < distance) {
      distance = -overlap;
      nearest = i;
    }
  }
  return heard.isEmpty ? [nearest] : heard;
}

final class _Line {
  _Line(this.first, this.event);
  final int first;
  SoundEvent event;
  final chars = <String>[];
  final offsets = <int>[];
  final breaks = <int>[];
  int cell = -1;

  void add(int index, List<_Cell> cells, SoundEvent e, int start) {
    if (chars.length >= LyricCue.maxCharacters) return;
    final c = cells[index];
    // ょ or っ alone cannot be read: it brings the character it belongs to
    if (chars.isEmpty && _leans(c)) {
      chars.add(cells[index - 1].text);
      offsets.add(0);
    }
    if (c.head && chars.isNotEmpty) breaks.add(chars.length);
    final read = (c.start - e.sourceStartSample) / (e.rate ?? e.stretch ?? 1);
    chars.add(c.text);
    final at = read.round().clamp(0, e.durationSamples - 1);
    offsets.add(
      offsets.isEmpty
          ? 0
          : math.max(offsets.last, e.destinationStartSample - start + at),
    );
    cell = index;
  }

  LyricCue cue({bool spoken = false}) =>
      LyricCue(first, chars.join(), offsets, breaks: breaks, spoken: spoken);
}

/// A song written for this mode: every call is one line of its own.
List<LyricCue> _hits(Arrangement song, Map<String, List<_Cell>> grid) => [
  for (final (i, e) in song.events.indexed)
    if (e.role == 'melody' || e.role == 'phrase')
      () {
        final cells = grid[e.assetId]!;
        final line = _Line(i, e);
        for (final c in _heard(e, cells)) {
          line.add(c, cells, e, e.destinationStartSample);
        }
        return line.cue();
      }(),
];

/// What never shares a line: the song, a climbing run of hits, the drums.
int _part(SoundEvent e) => switch (e.role) {
  'fx' => 1,
  'kick' || 'snare' => 2,
  _ => 0,
};

/// Any other song is sung a syllable per note, so the notes are gathered back
/// into lines about a bar long, turning at a word where one is near.
List<LyricCue> _lines(Arrangement song, Map<String, List<_Cell>> grid) {
  const beat = Arrangement.beatSamples;
  const bar = Arrangement.barSamples;
  int over(Iterable<SoundEvent> events, int from, int to) => events.fold(
    0,
    (sum, e) =>
        sum +
        math.max(
          0,
          math.min(e.destinationEndSample, to) -
              math.max(e.destinationStartSample, from),
        ),
  );
  final leads = [
    for (final e in song.events)
      if (e.role == 'melody' || e.role == 'phrase') e,
  ];
  // a run of hits climbing into the next part, unless the song goes on under it
  final runs = <List<SoundEvent>>[];
  for (final e in song.events.where((e) => e.role == 'fx')) {
    if (runs.isEmpty ||
        e.destinationStartSample - runs.last.last.destinationStartSample >=
            beat) {
      runs.add([]);
    }
    runs.last.add(e);
  }
  for (final run in runs) {
    final from = run.first.destinationStartSample;
    if (over(leads, from, run.last.destinationEndSample) < beat ~/ 4) {
      leads.addAll(run);
    }
  }
  // a stutter or an answer is written only where nobody sings over it
  final voices = [...leads];
  for (final role in ['chop', 'echo']) {
    voices.addAll([
      for (final e in song.events)
        if (e.role == role &&
            e.gain >= .3 &&
            over(voices, e.destinationStartSample, e.destinationEndSample) <
                e.durationSamples ~/ 2)
          e,
    ]);
  }
  // and the drums, voices too, only where nobody says anything at all
  final written = {
    ...voices,
    for (final e in song.events)
      if ((e.role == 'kick' || e.role == 'snare') &&
          over(
                voices,
                e.destinationStartSample - beat ~/ 2,
                e.destinationStartSample + beat * 3 ~/ 4,
              ) ==
              0)
        e,
  };
  final cues = <LyricCue>[];
  _Line? line;
  var start = 0;
  void close() {
    if (line case final done?) cues.add(done.cue());
    line = null;
  }

  for (final (i, e) in song.events.indexed) {
    if (!written.contains(e)) continue;
    final cells = grid[e.assetId]!;
    final at = e.destinationStartSample;
    var heard = _heard(e, cells);
    var open = line;
    if (open != null) {
      final before = open.event;
      final gap = at - before.destinationEndSample;
      final joined = before.assetId == e.assetId && gap.abs() <= 1440;
      // the sung body of a note whose attack already wrote its character
      if (joined &&
          e.role == 'melody' &&
          before.durationSamples <= 1920 &&
          e.stretch == null &&
          e.pitchSteps.isEmpty) {
        open.event = e;
        continue;
      }
      // the same character, held or continued
      if (heard.first == open.cell &&
          before.assetId == e.assetId &&
          e.sourceStartSample > before.sourceStartSample) {
        heard = heard.sublist(1);
        if (heard.isEmpty && gap < beat) {
          open.event = e;
          continue;
        }
        if (heard.isEmpty) heard = _heard(e, cells);
      }
      final from = (start / bar).round() * bar;
      final inBar = at % bar;
      final head = cells[heard.first].head;
      final turn =
          open.chars.length >= 10 ||
          (at - from >= bar &&
              (head || inBar >= beat || at - from >= 2 * bar)) ||
          (head &&
              open.chars.length >= 3 &&
              inBar >= 3 * beat &&
              at - start >= 2 * beat);
      if (before.assetId != e.assetId ||
          (e.role == 'phrase' && !joined) ||
          e.role == 'chop' ||
          e.role == 'echo' ||
          _part(e) != _part(before) ||
          gap >= beat * 3 ~/ 2 ||
          (turn && !_leans(cells[heard.first]))) {
        close();
        open = null;
      }
    }
    if (open == null) {
      open = line = _Line(i, e);
      start = at;
    }
    for (final c in heard) {
      open.add(c, cells, e, start);
    }
    open.event = e;
    if (e.role == 'phrase' && open.first == i && e.durationSamples >= beat) {
      cues.add(open.cue(spoken: true));
      line = null;
    } else if (e.role == 'chop' || e.role == 'echo') {
      close();
    }
  }
  close();
  return cues;
}
