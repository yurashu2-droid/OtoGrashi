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
  final prepared = <String>[];
  var stopped = 0;

  @override
  Future<void> prepare(ClipAsset clip) async => prepared.add(clip.id);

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
        width: 330,
        height: 420,
        child: SoundSlingshot(
          clips: [_clip(1), _clip(2), _clip(3)],
          thumbnails: const {},
          onPlay: onPlay,
          footer: const Text('映像を組み立てています'),
        ),
      ),
    ),
  ),
);

void main() {
  testWidgets(
    'left alone it is the row; a sound pulled back and let go knocks the next one, which plays higher',
    (tester) async {
      final played = <(String, int)>[];
      await tester.pumpWidget(
        _toy((clip, semitones) => played.add((clip.id, semitones))),
      );
      expect(find.text('映像を組み立てています'), findsOneWidget);
      final home = tester.getCenter(find.bySemanticsLabel('音2を鳴らす'));

      await tester.drag(find.bySemanticsLabel('音1を鳴らす'), const Offset(-150, 0));
      for (var n = 0; n < 30; n++) {
        await tester.pump(const Duration(milliseconds: 16));
      }
      // A full pull is a hard hit: the second sound plays well above itself.
      expect(played.first.$1, 'clip2');
      expect(played.first.$2, greaterThan(6));
      await tester.pumpAndSettle();
      expect(tester.getCenter(find.bySemanticsLabel('音2を鳴らす')), home);
    },
  );

  testWidgets(
    'a tap plays the sound as it is, and a short pull throws nothing',
    (tester) async {
      final played = <(String, int)>[];
      await tester.pumpWidget(
        _toy((clip, semitones) => played.add((clip.id, semitones))),
      );
      await tester.tap(find.bySemanticsLabel('音1を鳴らす'));
      await tester.pumpAndSettle();
      expect(played, [('clip1', 0)]);

      await tester.drag(find.bySemanticsLabel('音1を鳴らす'), const Offset(-25, 0));
      await tester.pumpAndSettle();
      expect(played, [('clip1', 0)]);
    },
  );

  testWidgets(
    'the making screen holds the toy and quiets its sounds when it goes',
    (tester) async {
      final shooter = _Shooter();
      await tester.pumpWidget(
        MediaQuery(
          data: const MediaQueryData(
            size: Size(390, 844),
            disableAnimations: true,
          ),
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
      expect(shooter.prepared, ['clip1', 'clip2']);
      await tester.tap(find.bySemanticsLabel('音2を鳴らす'));
      await tester.pump(const Duration(milliseconds: 500));
      expect(shooter.played, [('clip2', 0)]);

      await tester.pumpWidget(const MaterialApp(home: SizedBox()));
      expect(shooter.stopped, 1);
    },
  );
}
