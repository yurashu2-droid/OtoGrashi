import 'dart:math' as math;

import 'arrangement.dart';

/// Word timestamps are absolute samples on the original movie timeline.
typedef SpokenWord = ({String text, int start, int duration});

final class LyricCue {
  LyricCue(this.eventIndex, this.text, List<int> offsets)
    : offsets = List.unmodifiable(offsets) {
    if (eventIndex < 0 ||
        eventIndex >= Arrangement.maxEvents ||
        text.trim().isEmpty ||
        text.runes.length > 20 ||
        offsets.length != text.runes.length ||
        offsets.first != 0 ||
        offsets.last >= 720000 ||
        offsets.indexed.any((e) => e.$1 > 0 && e.$2 < offsets[e.$1 - 1])) {
      throw const MediaContractException('Invalid lyric timing.');
    }
  }
  final int eventIndex;
  final String text;
  final List<int> offsets;

  Map<String, Object?> toJson() => {
    'eventIndex': eventIndex,
    'text': text,
    'offsets': offsets,
  };
  factory LyricCue.fromJson(Map<String, Object?> json) => LyricCue(
    json['eventIndex'] as int,
    json['text'] as String,
    (json['offsets'] as List).cast<int>(),
  );
}

final _punctuation = RegExp(r'[\s、。，！？,.!?「」『』…・]');
int _weight(String c) => 'ゃゅょぁぃぅぇぉャュョァィゥェォ'.contains(c)
    ? 1
    : c.codeUnitAt(0) >= 0x4e00 && c.codeUnitAt(0) <= 0x9fff
    ? 5
    : 3;

/// Subdivide each recognized word, snapping the estimated character starts
/// to nearby syllables. Keep only characters audible in the selected take.
List<LyricCue> lyricCues(
  Arrangement song,
  Map<String, List<SpokenWord>> words,
  Map<String, String> labels,
  List<AnalyzedClip> clips,
) {
  final grid = <String, List<(String, int, int)>>{};
  for (final clip in clips) {
    final cells = grid[clip.assetId] = [];
    for (final word in words[clip.assetId] ?? const <SpokenWord>[]) {
      final chars = word.text
          .replaceAll(_punctuation, '')
          .runes
          .map(String.fromCharCode)
          .toList();
      final sum = chars.fold<int>(0, (s, c) => s + _weight(c));
      var used = 0;
      var start = word.start;
      for (final c in chars) {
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
        cells.add((c, start, end));
        start = end;
      }
    }
  }
  final result = <LyricCue>[];
  for (final (i, e) in song.events.indexed) {
    if (e.role != 'melody' && e.role != 'phrase') continue;
    final from = e.sourceStartSample;
    final to = from + e.effectiveSourceDurationSamples;
    final chars = <String>[];
    final offsets = <int>[];
    for (final (c, a, b) in grid[e.assetId] ?? const <(String, int, int)>[]) {
      final overlap = math.min(b, to) - math.max(a, from);
      if (overlap <= 0 || overlap * 3 < math.min(b - a, to - from)) continue;
      chars.add(c);
      offsets.add(
        offsets.isEmpty
            ? 0
            : ((a - from) / (e.stretch ?? 1)).round().clamp(
                offsets.last,
                e.durationSamples - 1,
              ),
      );
      if (chars.length >= 20) break;
    }
    if (chars.isEmpty) {
      final label = labels[e.assetId]?.trim() ?? '';
      final name = label.isEmpty
          ? '音${song.sourceAssetIds.indexOf(e.assetId) + 1}'
          : label;
      chars.addAll(name.runes.take(20).map(String.fromCharCode));
      offsets.addAll(
        List.generate(
          chars.length,
          (j) => j * e.durationSamples * 3 ~/ (4 * chars.length),
        ),
      );
    }
    result.add(LyricCue(i, chars.join(), offsets));
  }
  return result;
}
