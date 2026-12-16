import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:otogurashi/domain/arrangement.dart';
import 'package:otogurashi/domain/arrangement_engine.dart';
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
}
