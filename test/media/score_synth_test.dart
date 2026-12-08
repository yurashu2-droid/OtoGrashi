import 'dart:math' as math;

import 'package:flutter_test/flutter_test.dart';
import 'package:otogurashi/domain/song_draft.dart';
import 'package:otogurashi/media/score_synth.dart';

void main() {
  test('a whole song renders as fifteen seconds of sound', () {
    final draft = SongDraft()..roll(math.Random(2), pace: DraftPace.lively);
    final samples = renderScore(draft.toScore());
    expect(samples.length / synthSampleRate, closeTo(15.25, .01));
    final loudest = samples.fold<int>(0, (m, s) => math.max(m, s.abs()));
    expect(loudest, greaterThan(3000));
    expect(loudest, lessThanOrEqualTo(32767));
    // the last quarter second is the tail: quiet
    final tail = samples.sublist(samples.length - synthSampleRate ~/ 10);
    expect(tail.every((s) => s.abs() < 200), isTrue);
  });

  test('a tapped note is a short sound that starts and ends quietly', () {
    final tone = renderTone(64, part: 1);
    expect(tone.length, synthSampleRate * 3 ~/ 10);
    expect(tone.first, 0);
    expect(tone.last.abs(), lessThan(100));
    expect(tone.any((s) => s.abs() > 3000), isTrue);
  });
}
