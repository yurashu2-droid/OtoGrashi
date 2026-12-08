import 'dart:math' as math;

import 'package:flutter_test/flutter_test.dart';
import 'package:otogurashi/domain/arrangement.dart';
import 'package:otogurashi/domain/arrangement_engine.dart';
import 'package:otogurashi/domain/custom_song.dart';
import 'package:otogurashi/domain/melody_template.dart';
import 'package:otogurashi/domain/song_draft.dart';

void main() {
  test('the dice write a whole song that the score rules keep as it is', () {
    for (var seed = 0; seed < 40; seed++) {
      final draft = SongDraft(mood: DraftMood.values[seed % 2]);
      draft.roll(math.Random(seed), pace: DraftPace.values[seed % 3]);
      final score = draft.toScore();
      for (final lane in score) {
        expect(lane, isNotEmpty, reason: 'seed $seed');
      }
      expect(fitScore(score), score, reason: 'seed $seed');
      // the tune comes home: the last note is the upper tonic
      final last = score.first.last;
      expect(last[0] + last[1], scoreTicks, reason: 'seed $seed');
      expect(last[2], 72, reason: 'seed $seed');
    }
  });

  test('bars five and six answer bars one and two', () {
    final draft = SongDraft()..roll(math.Random(3));
    List<(int, int, int)> bars(int from) => [
      for (final note in draft.notes(DraftPart.melody))
        if (note.step >= from * 8 && note.step < from * 8 + 16)
          (note.step - from * 8, note.length, note.row),
    ];
    expect(bars(4), bars(0));
    expect(bars(0), isNotEmpty);
  });

  test('rolling one part again leaves the others alone', () {
    final draft = SongDraft()..roll(math.Random(1));
    final melody = draft.toScore().first;
    final chords = draft.toScore().last;
    draft.roll(math.Random(9), from: 2, to: 4, only: DraftPart.bass);
    expect(draft.toScore().first, melody);
    expect(draft.toScore().last, chords);
    expect(
      draft.notes(DraftPart.bass).where((n) => n.step >= 16 && n.step < 32),
      isNotEmpty,
    );
  });

  test('a melody note stops where the next one is placed', () {
    final draft = SongDraft();
    final (placed, first) = draft.tap(DraftPart.melody, 0, 3);
    expect(placed, DraftTap.placed);
    expect(draft.stretch(DraftPart.melody, first!, 4), isTrue);
    expect(draft.tap(DraftPart.melody, 2, 5).$1, DraftTap.placed);
    expect(first.length, 2);
    // the same step on another row replaces the note there
    draft.tap(DraftPart.melody, 2, 6);
    expect(draft.sounding(DraftPart.melody, 2).single.row, 6);
    // and tapping a note takes it away
    expect(draft.tap(DraftPart.melody, 2, 6).$1, DraftTap.removed);
    expect(draft.notes(DraftPart.melody), [first]);
  });

  test('stretching a melody note swallows the notes it now covers', () {
    final draft = SongDraft();
    final note = draft.tap(DraftPart.melody, 0, 0).$2!;
    draft
      ..tap(DraftPart.melody, 2, 1)
      ..tap(DraftPart.melody, 6, 2);
    draft.stretch(DraftPart.melody, note, 4);
    expect([for (final n in draft.notes(DraftPart.melody)) n.step], [0, 6]);
    expect(fitScore(draft.toScore()), draft.toScore());
  });

  test('chords stack up to four notes and stretch only into room', () {
    final draft = SongDraft();
    for (final row in [0, 2, 4, 7]) {
      expect(draft.tap(DraftPart.chords, 0, row).$1, DraftTap.placed);
    }
    expect(draft.tap(DraftPart.chords, 0, 9).$1, DraftTap.stackFull);
    for (final row in [2, 4, 7]) {
      draft.stretch(
        DraftPart.chords,
        draft.noteAt(DraftPart.chords, 0, row)!,
        4,
      );
    }
    final late = draft.tap(DraftPart.chords, 1, 9).$2!;
    expect(draft.notes(DraftPart.chords), hasLength(5));
    final early = draft.noteAt(DraftPart.chords, 0, 0)!;
    // a fifth note would sound at step 1
    expect(draft.stretch(DraftPart.chords, early, 4), isFalse);
    draft.tap(DraftPart.chords, 1, 9);
    expect(draft.notes(DraftPart.chords), isNot(contains(late)));
    expect(draft.stretch(DraftPart.chords, early, 4), isTrue);
    expect(early.length, 4);
  });

  test('a part stops taking notes at the most a song may hold', () {
    final draft = SongDraft();
    for (var step = 0; step < DraftPart.bass.limit; step++) {
      draft.tap(DraftPart.bass, step, 0);
    }
    expect(draft.tap(DraftPart.bass, 60, 1).$1, DraftTap.partFull);
    // replacing a note is still allowed
    expect(draft.tap(DraftPart.bass, 3, 1).$1, DraftTap.placed);
  });

  test('chord names follow the notes and the mood', () {
    final draft = SongDraft();
    expect(draft.chordName(0), isNull);
    for (final row in [3, 5, 7]) {
      draft.tap(DraftPart.chords, 0, row);
    }
    expect(draft.chordName(0), 'F');
    draft.mood = DraftMood.wistful;
    expect(draft.chordName(0), 'Fm');
    draft.tap(DraftPart.chords, 0, 5);
    expect(draft.chordName(0), '自由');
    // the mood changes the pitches, not the rows
    expect(draft.pitch(DraftPart.melody, 2), 63);
    expect(draft.pitch(DraftPart.bass, 7), 48);
  });

  test('a written song is kept, read back and arranged like any score', () {
    final draft = SongDraft()..roll(math.Random(5), pace: DraftPace.lively);
    final song = CustomSong(
      id: 'song-1',
      title: 'わたしの曲',
      lanes: draft.toScore(),
      origin: SongOrigin.composed,
    );
    final back = CustomSong.tryFromJson(song.toJson())!;
    expect(back.origin, SongOrigin.composed);
    expect(back.lanes, draft.toScore());
    final arrangement = arrange(
      clips: [
        _clip('low', 49, SuggestedRole.sustain),
        _clip('high', 70, SuggestedRole.sustain),
        _clip('keys', 58, SuggestedRole.texture),
      ],
      style: ArrangementStyle.lively,
      melodyTemplate: MelodyTemplate.imported,
      performanceMode: PerformanceMode.natural,
      durationSeconds: 30,
      seed: 2,
      score: back.lanes,
    );
    expect(arrangement.events, isNotEmpty);
    expect(arrangement.events.length, lessThanOrEqualTo(Arrangement.maxEvents));
  });
}

AnalyzedClip _clip(String id, double? pitch, SuggestedRole role) =>
    AnalyzedClip(
      assetId: id,
      durationSamples: 96000,
      sampleRate: 48000,
      onsetSamples: const [],
      audibleRegions: const [
        AudibleRegion(startSample: 12000, durationSamples: 48000),
      ],
      peak: 0.6,
      rms: 0.2,
      suggestedRole: role,
      fundamentalMidiNote: pitch,
    );
