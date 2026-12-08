import 'dart:math' as math;
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:otogurashi/design/tokens.dart';
import 'package:otogurashi/features/songs/composer_screen.dart';
import 'package:otogurashi/media/tone_player.dart';

void main() {
  Future<List<ComposedSong?>> open(WidgetTester tester, FakeTones tones) async {
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final results = <ComposedSong?>[];
    await tester.pumpWidget(
      MaterialApp(
        theme: buildOtogurashiTheme(),
        home: Builder(
          builder: (context) => TextButton(
            onPressed: () async => results.add(
              await Navigator.of(context).push<ComposedSong>(
                MaterialPageRoute(
                  builder: (_) =>
                      ComposerScreen(tones: tones, random: math.Random(7)),
                ),
              ),
            ),
            child: const Text('open'),
          ),
        ),
      ),
    );
    await tester.tap(find.text('open'));
    await tester.pumpAndSettle();
    return results;
  }

  // The middle of a cell of the roll on screen: [column] of the page shown,
  // [row] from the bottom ド.
  Offset cell(WidgetTester tester, String part, int column, int row) {
    final roll = tester.getRect(find.bySemanticsLabel('$partを打ち込むマス目'));
    final width = (roll.width - 30 - 2 * 16) / 16;
    return Offset(
      roll.left + 32 + column * (width + 2) + width / 2,
      roll.top + (14 - row) * 24 + 11,
    );
  }

  Future<void> tapText(WidgetTester tester, String text) async {
    await tester.scrollUntilVisible(
      find.text(text),
      200,
      scrollable: find.byType(Scrollable).first,
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text(text));
    await tester.pumpAndSettle();
  }

  testWidgets('notes are tapped in, drawn out, heard and saved', (
    tester,
  ) async {
    final tones = FakeTones();
    final results = await open(tester, tones);
    // it opens with a rolled song, ready to hear
    expect(find.text('サイコロで作る'), findsOneWidget);
    expect(find.text('この2小節のメロディだけ振り直す'), findsOneWidget);

    await tapText(tester, 'ぜんぶ消す');
    expect(find.text('メロディを1音以上置くと保存できます'), findsOneWidget);

    await tester.ensureVisible(find.bySemanticsLabel('メロディを打ち込むマス目'));
    await tester.pumpAndSettle();
    await tester.tapAt(cell(tester, 'メロディ', 0, 7));
    await tester.pumpAndSettle();
    expect(tones.notes, 1);
    final drag = await tester.startGesture(cell(tester, 'メロディ', 2, 9));
    for (var column = 2; column <= 5; column++) {
      await drag.moveTo(cell(tester, 'メロディ', column, 9));
      await tester.pump();
    }
    await drag.up();
    await tester.pumpAndSettle();
    expect(tones.notes, 2);

    await tester.ensureVisible(find.text('▶ 聞く'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('▶ 聞く'));
    await tester.pump();
    expect(tones.songs, 1);
    expect(find.text('■ 止める'), findsOneWidget);
    await tester.tap(find.text('■ 止める'));
    await tester.pumpAndSettle();
    expect(tones.stops, greaterThan(0));
    expect(find.text('▶ 聞く'), findsOneWidget);

    await tester.scrollUntilVisible(
      find.byType(TextField),
      -200,
      scrollable: find.byType(Scrollable).first,
    );
    await tester.enterText(find.byType(TextField), 'さんぽ');
    await tester.testTextInput.receiveAction(TextInputAction.done);
    await tester.pumpAndSettle();
    await tapText(tester, '保存して使う');
    final song = results.single!;
    expect(song.title, 'さんぽ');
    expect(song.lanes.first, [
      [0, 240, 72],
      [480, 960, 76],
    ]);
    expect(song.lanes[1], isEmpty);
    expect(song.lanes[2], isEmpty);
  });

  testWidgets('each part is written on its own rows', (tester) async {
    final tones = FakeTones();
    final results = await open(tester, tones);
    await tapText(tester, 'ぜんぶ消す');
    await tester.tap(find.text('和音'));
    await tester.pumpAndSettle();
    expect(find.text('この2小節の和音だけ振り直す'), findsOneWidget);
    await tester.ensureVisible(find.bySemanticsLabel('和音を打ち込むマス目'));
    await tester.pumpAndSettle();
    for (final row in [0, 2, 4, 7, 9]) {
      await tester.tapAt(cell(tester, '和音', 0, row));
      await tester.pumpAndSettle();
    }
    expect(find.text('和音は同時に4音までです'), findsOneWidget);
    expect(find.text('C'), findsOneWidget);

    await tester.tap(find.text('メロディ'));
    await tester.pumpAndSettle();
    await tester.tapAt(cell(tester, 'メロディ', 4, 4));
    await tester.pumpAndSettle();
    await tapText(tester, '保存して使う');
    final song = results.single!;
    expect(song.lanes.first, [
      [960, 240, 67],
    ]);
    expect([for (final note in song.lanes.last) note[2]], [48, 52, 55, 60]);
  });

  testWidgets('leaving a changed song asks first', (tester) async {
    final tones = FakeTones();
    final results = await open(tester, tones);
    await tester.tap(find.text('サイコロで作る'));
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('閉じる'));
    await tester.pumpAndSettle();
    expect(find.text('つくりかけの曲を捨てますか？'), findsOneWidget);
    await tester.tap(find.text('つづける'));
    await tester.pumpAndSettle();
    expect(find.text('サイコロで作る'), findsOneWidget);
    await tester.tap(find.byTooltip('閉じる'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('捨てる'));
    await tester.pumpAndSettle();
    expect(find.text('サイコロで作る'), findsNothing);
    expect(results, [null]);
    expect(tones.stops, greaterThan(0));
  });
}

final class FakeTones implements TonePlayer {
  var songs = 0, notes = 0, stops = 0;

  @override
  Future<void> playSong(Int16List samples) async => songs++;

  @override
  Future<void> playNote(Int16List samples) async => notes++;

  @override
  Future<void> stop() async => stops++;
}
