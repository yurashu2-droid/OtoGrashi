import 'package:flutter_test/flutter_test.dart';
import 'package:otogurashi/domain/arrangement.dart';
import 'package:otogurashi/domain/arrangement_engine.dart';
import 'package:otogurashi/domain/melody_template.dart';

AnalyzedClip _clip(int i, {bool voiced = true, double? register, double? purity}) => AnalyzedClip(
  assetId: 'clip-$i',
  sourceStartSample: 4800,
  durationSamples: 144000,
  sampleRate: 48000,
  onsetSamples: [9600 + i * 480, 60000],
  audibleRegions: const [
    AudibleRegion(startSample: 9600, durationSamples: 48000),
    AudibleRegion(startSample: 72000, durationSamples: 60000),
  ],
  peak: .8,
  rms: .2,
  suggestedRole: i == 0 ? SuggestedRole.transient : SuggestedRole.sustain,
  registerMidiNote: register ?? 50.0 + i * 4,
  syllables: const [
    AudibleRegion(startSample: 9600, durationSamples: 9600, fundamentalMidiNote: 55),
    AudibleRegion(startSample: 19200, durationSamples: 12000, fundamentalMidiNote: 57),
    AudibleRegion(startSample: 31200, durationSamples: 26400),
    AudibleRegion(startSample: 72000, durationSamples: 60000, fundamentalMidiNote: 56),
  ],
  voicedRuns: voiced
      ? const [
          AudibleRegion(startSample: 9600, durationSamples: 21600),
          AudibleRegion(startSample: 72000, durationSamples: 60000),
        ]
      : const [],
  pitchSpread: voiced ? 2.0 + i : 30,
  purity: purity ?? (i == 1 ? .9 : .1),
);

void main() {
  test('a pure vowel in a varied sentence still gets the three opening hits', () {
    final clip = AnalyzedClip.fromJson({
      ..._clip(0, purity: .92).toJson(),
      'voicedRuns': [
        for (final at in [9600, 24000, 72000, 84000])
          {'startSample': at, 'durationSamples': 9600},
      ],
    });
    final a = arrange(
      clips: [clip],
      style: ArrangementStyle.lively,
      seed: 12,
      melodyTemplate: MelodyTemplate.fate,
      performanceMode: PerformanceMode.mad,
    );
    expect(a.events.first.destinationStartSample, Arrangement.beatSamples ~/ 2);
    expect(a.events.first.role, 'chop');
  });

  test('solo speech alternates intact lines with the Fifth or pop replies', () {
    final clip = _clip(0);
    for (final song in [MelodyTemplate.fate, MelodyTemplate.voicePop]) {
      for (final seconds in [15, 30]) {
        final a = arrange(
          clips: [clip],
          style: ArrangementStyle.lively,
          seed: 3,
          melodyTemplate: song,
          performanceMode: PerformanceMode.mad,
          durationSeconds: seconds,
        );
        expect(Arrangement.fromJson(a.toJson()).toJson(), a.toJson());
        expect(a.events.length, lessThanOrEqualTo(Arrangement.maxEvents));
        for (final e in a.events) {
          expect(e.sourceStartSample, greaterThanOrEqualTo(clip.sourceStartSample));
          expect(e.sourceStartSample + e.effectiveSourceDurationSamples,
              lessThanOrEqualTo(clip.sourceStartSample + clip.durationSamples));
        }
        final sung = a.events.where((e) => e.pitchSteps.isNotEmpty);
        expect(sung, isNotEmpty);
        for (final e in sung) {
          expect(e.effectiveSourceDurationSamples, e.durationSamples);
          expect(e.pitchSteps.last.offsetSamples + e.pitchSteps.last.durationSamples,
              e.durationSamples);
        }
        expect(a.events.any((e) => e.role == 'phrase' && e.durationSamples >= 48000), isTrue);
        if (song == MelodyTemplate.fate) {
          final hits = a.events.where((e) => e.role == 'chop').take(3);
          expect(hits.map((e) => e.destinationStartSample), [11250, 22500, 33750]);
          expect(hits.map((e) => e.sourceStartSample).toSet(), {9600});
          expect(a.events.any((e) => (e.stretch ?? 1) < 1), isTrue);
        } else {
          expect(a.events.first.role, 'phrase');
          expect(sung.first.pitchSteps.length, greaterThanOrEqualTo(10));
          expect(a.events.any((e) => e.role == 'echo'), isTrue);
        }
      }
    }
  });

  test('MAD arrangements stay inside the contract for every shape', () {
    for (final count in [1, 2, 3, 6]) {
      final clips = [for (var i = 0; i < count; i++) _clip(i, voiced: i != 2)];
      for (final seconds in [15, 30]) {
        for (final melody in [MelodyTemplate.midiScore, MelodyTemplate.none]) {
          for (final seed in [1, 2, 3, 4, 5]) {
            final a = arrange(
              clips: clips,
              style: ArrangementStyle.lively,
              seed: seed,
              melodyTemplate: melody,
              performanceMode: PerformanceMode.mad,
              durationSeconds: seconds,
            );
            final b = Arrangement.fromJson(a.toJson());
            expect(b.performanceMode, PerformanceMode.mad);
            expect(b.totalSamples, seconds * 48000);
            expect(b.events.length, lessThanOrEqualTo(Arrangement.maxEvents));
            expect(b.toJson(), a.toJson());
            for (final e in a.events) {
              final clip = clips.singleWhere((c) => c.assetId == e.assetId);
              expect(e.sourceStartSample, greaterThanOrEqualTo(clip.sourceStartSample));
              expect(
                e.sourceStartSample + e.effectiveSourceDurationSamples,
                lessThanOrEqualTo(clip.sourceStartSample + clip.durationSamples),
              );
              expect(SoundEvent.roles.contains(e.role), isTrue);
            }
            if (melody == MelodyTemplate.none) {
              expect(
                a.events.every((e) => e.targetMidiNote == null && e.pitchSteps.isEmpty),
                isTrue,
                reason: 'rhythm only stays unpitched',
              );
            }
          }
        }
      }
    }
  });

  test('a tonal clip plays each note as a raw attack and a tuned body', () {
    final a = arrange(
      clips: [_clip(0, purity: .85), _clip(2, purity: .85)],
      style: ArrangementStyle.lively,
      seed: 3,
      melodyTemplate: MelodyTemplate.midiScore,
      performanceMode: PerformanceMode.mad,
      durationSeconds: 30,
    );
    final melody = a.events.where((e) => e.role == 'melody').toList();
    final attacks = melody.where((e) => e.targetMidiNote == null && e.rate == null);
    final bodies = melody.where((e) => e.targetMidiNote != null);
    expect(attacks, isNotEmpty);
    expect(bodies, isNotEmpty);
    for (final body in bodies) {
      expect(
        attacks.any(
          (h) => h.destinationStartSample + h.durationSamples == body.destinationStartSample,
        ),
        isTrue,
        reason: 'each body continues straight from its attack',
      );
    }
  });

  test('the seed changes the effects but the same seed repeats exactly', () {
    final clips = [_clip(0), _clip(1), _clip(3)];
    Map<String, Object?> make(int seed) => arrange(
      clips: clips,
      style: ArrangementStyle.lively,
      seed: seed,
      melodyTemplate: MelodyTemplate.midiScore,
      performanceMode: PerformanceMode.mad,
      durationSeconds: 30,
    ).toJson();
    expect(make(7), make(7));
    final variants = {
      for (var seed = 1; seed <= 8; seed++) make(seed).toString().hashCode,
    };
    expect(variants.length, greaterThan(4));
  });

  test('a high whistle is retuned by speed, not by grains', () {
    final a = arrange(
      clips: [_clip(1, register: 92)],
      style: ArrangementStyle.lively,
      seed: 2,
      melodyTemplate: MelodyTemplate.midiScore,
      performanceMode: PerformanceMode.mad,
      durationSeconds: 15,
    );
    final bodies = a.events.where((e) => e.role == 'melody' && e.rate != null);
    expect(bodies, isNotEmpty);
    expect(bodies.every((e) => e.targetMidiNote == null), isTrue);
  });

  test('a pure but lower voice keeps its own sound through the grains', () {
    final a = arrange(
      clips: [_clip(1, register: 80)],
      style: ArrangementStyle.lively,
      seed: 2,
      melodyTemplate: MelodyTemplate.midiScore,
      performanceMode: PerformanceMode.mad,
      durationSeconds: 15,
    );
    final melody = a.events.where((e) => e.role == 'melody');
    expect(melody.where((e) => e.targetMidiNote != null), isNotEmpty);
    expect(melody.every((e) => e.rate == null), isTrue);
  });

  test('every clip is heard beyond the drum kit, cameos quietly behind the melody', () {
    final clips = [for (var i = 0; i < 6; i++) _clip(i, voiced: i != 2)];
    for (final seconds in [15, 30]) {
      for (final seed in [1, 2, 3]) {
        final a = arrange(
          clips: clips,
          style: ArrangementStyle.lively,
          seed: seed,
          melodyTemplate: MelodyTemplate.midiScore,
          performanceMode: PerformanceMode.mad,
          durationSeconds: seconds,
        );
        for (final clip in clips) {
          expect(
            a.events.any((e) =>
                e.assetId == clip.assetId &&
                const {'phrase', 'melody', 'bass', 'backing'}.contains(e.role)),
            isTrue,
            reason: '${clip.assetId} ${seconds}s seed $seed',
          );
        }
        final backing = a.events.where((e) => e.role == 'backing').toList();
        expect(backing, hasLength(seconds == 30 ? 4 : 2));
        for (final e in backing) {
          expect(e.gain, lessThan(.5));
          expect(e.treatment, SoundTreatment.phrase);
        }
      }
    }
  });

  test('speech melody includes breathy syllables and holds vowels on long notes', () {
    final clip = _clip(0);
    final a = arrange(
      clips: [clip],
      style: ArrangementStyle.lively,
      seed: 4,
      melodyTemplate: MelodyTemplate.midiScore,
      performanceMode: PerformanceMode.mad,
      durationSeconds: 30,
    );
    final melody = a.events.where((e) => e.role == 'melody').toList();
    expect(melody, isNotEmpty);
    expect(melody.every((e) => e.targetMidiNote != null && e.stretch != null), isTrue);
    expect(melody.any((e) => e.sourceStartSample == 31200), isTrue);
    expect(melody.any((e) => e.stretch! < 1), isTrue, reason: 'a long note holds its vowel');
    expect(Arrangement.fromJson(a.toJson()).toJson(), a.toJson());
  });

  test('speech is sung word by word in every song, within the event limit', () {
    // whole syllables at spoken speed: a syllable starts where the last left off
    for (final melody in [
      MelodyTemplate.odeToJoy,
      MelodyTemplate.furElise,
      MelodyTemplate.fate,
      MelodyTemplate.midiScore,
    ]) {
      for (final seconds in [15, 30]) {
        final a = arrange(
          clips: [_clip(0), _clip(3), _clip(4)],
          style: ArrangementStyle.lively,
          seed: 7,
          melodyTemplate: melody,
          performanceMode: PerformanceMode.mad,
          durationSeconds: seconds,
        );
        expect(a.events.length, lessThanOrEqualTo(Arrangement.maxEvents),
            reason: '${melody.name} $seconds');
        final sung = a.events.where((e) => e.role == 'melody').toList();
        expect(sung, isNotEmpty, reason: melody.name);
        // the onset of a syllable is said, not stretched
        expect(sung.any((e) => e.stretch == 1), isTrue, reason: melody.name);
      }
    }
  });
}
