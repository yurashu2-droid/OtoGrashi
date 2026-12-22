import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:otogurashi/domain/arrangement.dart';
import 'package:otogurashi/domain/arrangement_engine.dart';
import 'package:otogurashi/domain/clip_asset.dart';
import 'package:otogurashi/domain/lyric_cue.dart';
import 'package:otogurashi/domain/melody_template.dart';
import 'package:otogurashi/domain/video_recipe.dart';

void main() {
  final clips = [
    for (final (i, ms) in [430, 625, 1430, 940, 1240, 1020].indexed)
      AnalyzedClip(
        assetId: 'voice$i',
        sourceStartSample: 12000,
        durationSamples: ms * 48,
        sampleRate: 48000,
        onsetSamples: const [12000],
        registerMidiNote: [65, 57, 46, 65, 50, 58][i].toDouble(),
        peak: .8,
        rms: .2,
        suggestedRole: SuggestedRole.sustain,
      ),
  ];
  for (final seconds in [15, 30, 39]) {
    test(
      'lyric MAD $seconds s keeps all six voices and timed type through export JSON',
      () {
        final song = arrange(
          clips: clips.reversed.toList(),
          style: ArrangementStyle.lively,
          seed: 1,
          melodyTemplate: MelodyTemplate.voicePop,
          performanceMode: PerformanceMode.lyricMad,
          durationSeconds: seconds,
        );
        final recipe = VideoRecipe.fromArrangement(
          arrangement: song,
          layout: VideoLayout.buildUp,
          analyses: clips,
          words: const {
            'voice0': [(text: 'にげろ！', start: 12000, duration: 20400)],
          },
          labels: const {'voice1': '待って'},
        );
        final saved = Arrangement.fromJson(
          jsonDecode(jsonEncode(song.toJson())),
        );
        final video = VideoRecipe.fromJson(
          jsonDecode(jsonEncode(recipe.toJson())),
        );
        expect(saved.totalSamples, seconds * 48000);
        expect(video.events.last.destinationEndSample, saved.totalSamples);
        expect(
          video.lyrics.map((c) => saved.events[c.eventIndex].assetId).toSet(),
          clips.map((c) => c.assetId).toSet(),
        );
        expect(saved.songRoles!.melody, 'voice0');
        expect(
          video.lyrics.map((c) => c.text),
          containsAll(['にげろ', 'に', '待って']),
        );
        expect(
          saved.events.map((e) => e.role),
          containsAll([
            'kick',
            'snare',
            'hat',
            'bass',
            'melody',
            'phrase',
            'backing',
          ]),
        );
        for (final cue in video.lyrics) {
          final e = saved.events[cue.eventIndex];
          expect(e.role, anyOf('melody', 'phrase'));
          expect(cue.offsets.last, lessThan(e.durationSamples));
          if (cue.text == 'にげろ' && e.stretch != null) {
            expect(cue.offsets[1], (6800 / e.stretch!).round());
          }
        }
      },
    );
  }

  /// 「やばい、マジ」 said once, one syllable per character.
  AnalyzedClip speaker({List<double?> pitches = const [50, 51, 50, 49, 52]}) =>
      AnalyzedClip(
        assetId: 'me',
        sourceStartSample: 4800,
        durationSamples: 57600,
        sampleRate: 48000,
        onsetSamples: const [4800],
        syllables: [
          for (final (i, midi) in pitches.indexed)
            AudibleRegion(
              startSample: 4800 + i * 9600,
              durationSamples: 9000,
              fundamentalMidiNote: midi,
            ),
        ],
        voicedRuns: [
          for (final (i, midi) in pitches.indexed)
            if (midi != null)
              AudibleRegion(
                startSample: 5800 + i * 9600,
                durationSamples: 7200,
              ),
        ],
        registerMidiNote: 50,
        pitchSpread: 2,
        purity: .2,
        peak: .8,
        rms: .2,
        suggestedRole: SuggestedRole.sustain,
      );
  VideoRecipe written(
    Arrangement song,
    List<AnalyzedClip> clips, {
    Map<String, List<SpokenWord>> words = const {},
    Map<String, String> labels = const {},
  }) => VideoRecipe.fromJson(
    jsonDecode(
      jsonEncode(
        VideoRecipe.fromArrangement(
          arrangement: song,
          layout: VideoLayout.buildUp,
          analyses: clips,
          words: words,
          labels: labels,
        ).toJson(),
      ),
    ),
  );
  const said = {
    'me': [
      (text: 'やばい', start: 4800, duration: 28800),
      (text: 'マジ', start: 33600, duration: 18600),
    ],
  };

  for (final melody in [
    MelodyTemplate.jingleBells,
    MelodyTemplate.fate,
    MelodyTemplate.hop,
  ]) {
    for (final seconds in [15, 30]) {
      test('文字MV writes ${melody.name} for $seconds s in readable lines', () {
        final clips = [speaker()];
        Arrangement make(PerformanceMode mode) => arrange(
          clips: clips,
          style: ArrangementStyle.lively,
          seed: 3,
          melodyTemplate: melody,
          performanceMode: mode,
          durationSeconds: seconds,
        );
        final song = make(PerformanceMode.lyricMad);
        // the sound is the MAD the person already knows
        expect(
          jsonEncode(song.toJson()['events']),
          jsonEncode(make(PerformanceMode.mad).toJson()['events']),
        );
        expect(Arrangement.fromJson(song.toJson()).playsChosenSong, isTrue);
        final cues = written(song, clips, words: said).lyrics;
        expect(cues.length, inInclusiveRange(5, 60));
        var last = -1;
        for (final cue in cues) {
          final e = song.events[cue.eventIndex];
          expect(cue.eventIndex, greaterThan(last));
          last = cue.eventIndex;
          expect(cue.text, matches(RegExp(r'^[やばいマジ]+$')));
          // a word always opens on や or マ
          for (final at in cue.breaks) {
            expect('やマ', contains(cue.text[at]));
          }
          expect(
            e.destinationStartSample + cue.offsets.last,
            lessThan(song.totalSamples),
          );
        }
        // several notes share a line, and each keeps its own moment
        final longest = cues.reduce(
          (a, b) => b.text.length > a.text.length ? b : a,
        );
        expect(longest.text.length, greaterThan(3));
        expect(longest.offsets.toSet().length, longest.offsets.length);
      });
    }
  }

  test('文字MV scats a sound nobody could spell, and reads a given name', () {
    final clips = [
      speaker(pitches: const [50, null, 50, null, 52]),
    ];
    final song = arrange(
      clips: clips,
      style: ArrangementStyle.lively,
      seed: 3,
      melodyTemplate: MelodyTemplate.odeToJoy,
      performanceMode: PerformanceMode.lyricMad,
      durationSeconds: 15,
    );
    final scat = written(song, clips).lyrics.map((c) => c.text).join();
    expect(scat, matches(RegExp(r'^[ラタ]+$')));
    expect(scat, allOf(contains('ラ'), contains('タ')));
    final named = written(
      song,
      clips,
      labels: const {'me': 'ちょっと！'},
    ).lyrics.map((c) => c.text);
    expect(named.join(), matches(RegExp(r'^[ちょっと]+$')));
    // ょ and っ never open a line on their own
    expect(named.where((t) => 'ょっ'.contains(t[0])), isEmpty);
  });

  test('only names someone gave are read as words', () {
    ClipAsset named(String label) => ClipAsset(
      id: 'a',
      relativePath: 'a.mov',
      durationUs: 1,
      selectionStartUs: 0,
      selectionDurationUs: 1,
      width: 1,
      height: 1,
      rotation: 0,
      sha256: '',
      label: label,
    );
    for (final label in ['録った音 12/23 09:05', 'IMG_1740', 'synthetic-tap']) {
      expect(named(label).isNamed, isFalse, reason: label);
    }
    expect(named('友だちのわっ！').isNamed, isTrue);
  });
}
