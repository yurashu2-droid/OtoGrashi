import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:otogurashi/domain/clip_asset.dart';
import 'package:otogurashi/features/create/making_screen.dart';
import 'package:otogurashi/features/create/sound_slingshot.dart';
import 'package:otogurashi/media/sound_shooter.dart';

ClipAsset _clip(int n) => ClipAsset(
  id: 'clip$n',
  relativePath: 'clips/$n.mov',
  durationUs: 2000000,
  selectionStartUs: 0,
  selectionDurationUs: 1000000,
  width: 720,
  height: 1280,
  rotation: 0,
  sha256: '$n' * 64,
  label: '音$n',
);

final class _Shooter implements SoundShooter {
  final played = <(String, int)>[];
  var stopped = 0;

  @override
  Future<void> play(ClipAsset clip, int semitones) async =>
      played.add((clip.id, semitones));

  @override
  Future<void> stop() async => stopped++;
}

Widget _toy(void Function(ClipAsset, int) onPlay) => MaterialApp(
  home: Scaffold(
    body: Center(
      child: SizedBox(
        width: 360,
        height: 420,
        child: SoundSlingshot(
          clips: [_clip(1)],
          thumbnails: const {},
          onPlay: onPlay,
        ),
      ),
    ),
  ),
);

void main() {
  testWidgets('a sound pulled down and let go flies up and plays the note it hits', (
    tester,
  ) async {
    final played = <int>[];
    await tester.pumpWidget(_toy((clip, semitones) => played.add(semitones)));
    expect(find.text('音を下に引っぱって、はなしてみよう'), findsOneWidget);

    await tester.drag(find.bySemanticsLabel('音1を鳴らす'), const Offset(0, 150));
    for (var n = 0; n < 60; n++) {
      await tester.pump(const Duration(milliseconds: 16));
    }
    // Straight up from the middle it meets ファ first, the lower of the two notes beside it.
    expect(played.first, 5);
    expect(find.text('音を下に引っぱって、はなしてみよう'), findsNothing);
    await tester.pumpAndSettle();
  });

  testWidgets('a tap plays the sound as it is, and a short pull throws nothing', (
    tester,
  ) async {
    final played = <int>[];
    await tester.pumpWidget(_toy((clip, semitones) => played.add(semitones)));
    await tester.tap(find.bySemanticsLabel('音1を鳴らす'));
    await tester.pumpAndSettle();
    expect(played, [0]);

    await tester.drag(find.bySemanticsLabel('音1を鳴らす'), const Offset(0, 25));
    await tester.pumpAndSettle();
    expect(played, [0]);
    expect(find.text('音を下に引っぱって、はなしてみよう'), findsOneWidget);
  });

  testWidgets('the making screen holds the toy and quiets its sounds when it goes', (
    tester,
  ) async {
    final shooter = _Shooter();
    await tester.pumpWidget(
      MediaQuery(
        data: const MediaQueryData(size: Size(390, 844), disableAnimations: true),
        child: MaterialApp(
          home: MakingScreen(
            clips: [_clip(1), _clip(2)],
            thumbnails: const {},
            seconds: 15,
            stage: 'video',
            sounds: shooter,
          ),
        ),
      ),
    );
    expect(find.text('映像を組み立てています'), findsOneWidget);
    await tester.tap(find.bySemanticsLabel('音2を鳴らす'));
    await tester.pump(const Duration(milliseconds: 500));
    expect(shooter.played, [('clip2', 0)]);

    await tester.pumpWidget(const MaterialApp(home: SizedBox()));
    expect(shooter.stopped, 1);
  });
}
