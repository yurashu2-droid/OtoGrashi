import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';

import '../../design/tokens.dart';
import '../../domain/song_draft.dart';
import '../../media/score_synth.dart';
import '../../media/tone_player.dart';

/// What the composer hands back: a name and a score in the format of the
/// bundled songs.
typedef ComposedSong = ({String title, List<List<List<int>>> lanes});

/// 曲をつくる: eight bars written on a roll of ドレミ rows, two bars at a
/// time, one part (melody, bass, chords) at a time, or rolled with the dice
/// and then changed. It opens with a rolled song, so there is always
/// something to hear and to change.
final class ComposerScreen extends StatefulWidget {
  const ComposerScreen({
    required this.tones,
    this.random,
    this.title = 'わたしの曲',
    super.key,
  });

  final TonePlayer tones;
  final math.Random? random;
  final String title;

  @override
  State<ComposerScreen> createState() => _ComposerScreenState();
}

const _melodyColors = [
  Color(0xFFEF716C),
  Color(0xFFF2A93B),
  Color(0xFF4FAE8C),
  Color(0xFF4E97E0),
  Color(0xFF9C84F0),
  Color(0xFFE071B4),
  Color(0xFFEF716C),
];
const _bassColor = Color(0xFF2F5E9E);
const _chordColor = Color(0xFF8A6FE0);
const _rowNames = ['ド', 'レ', 'ミ', 'ファ', 'ソ', 'ラ', 'シ'];

Color _noteColor(DraftPart part, int row) => switch (part) {
  DraftPart.melody => _melodyColors[row % 7],
  DraftPart.bass => _bassColor,
  DraftPart.chords => _chordColor,
};

String _partName(DraftPart part) => switch (part) {
  DraftPart.melody => 'メロディ',
  DraftPart.bass => 'ベース',
  DraftPart.chords => '和音',
};

String _partHint(DraftPart part) => switch (part) {
  DraftPart.melody => 'メロディ：声が歌うパート。同時に1音。',
  DraftPart.bass => 'ベース：低い音で支えるパート。同時に1音。',
  DraftPart.chords => '和音：縦に重ねて置ける。同時に4音まで。',
};

class _ComposerScreenState extends State<ComposerScreen>
    with TickerProviderStateMixin {
  static const _pageSteps = 2 * SongDraft.stepsPerBar;
  static const _pages = SongDraft.bars ~/ 2;
  static const _popMs = 280;
  static const _staggerMs = 18;

  late final math.Random _random = widget.random ?? math.Random();
  late final TextEditingController _title = TextEditingController(
    text: widget.title,
  );
  final _draft = SongDraft();
  var _part = DraftPart.melody;
  var _pace = DraftPace.steady;
  var _page = 0;
  var _dirty = false;
  String? _warning;
  DraftNote? _dragging;

  // the notes popping in, and when each starts, in ms after _pop started
  late final AnimationController _pop = AnimationController(
    vsync: this,
    duration: Duration(milliseconds: _popMs + _pageSteps * _staggerMs),
  );
  var _popDelays = <DraftNote, int>{};

  // runs while the song plays: its value is the share of the eight bars
  late final AnimationController _clock = AnimationController(
    vsync: this,
    duration: Duration(
      microseconds: (SongDraft.bars * 4 * 60 / synthBpm * 1e6).round(),
    ),
  );

  @override
  void initState() {
    super.initState();
    _draft.roll(_random, pace: _pace);
    _clock
      ..addListener(_followPlayhead)
      ..addStatusListener((status) {
        if (status == AnimationStatus.completed) _stop();
      });
  }

  @override
  void dispose() {
    unawaited(widget.tones.stop());
    _pop.dispose();
    _clock.dispose();
    _title.dispose();
    super.dispose();
  }

  bool get _calm => MediaQuery.of(context).disableAnimations;

  void _popIn(Iterable<DraftNote> notes, {bool stagger = false}) {
    if (_calm) return;
    _popDelays = {
      for (final note in notes)
        note: stagger ? (note.step % _pageSteps) * _staggerMs : 0,
    };
    _pop.forward(from: 0);
  }

  void _popPage() => _popIn(
    _draft
        .notes(_part)
        .where(
          (n) =>
              n.step >= _page * _pageSteps && n.step < (_page + 1) * _pageSteps,
        ),
    stagger: true,
  );

  void _roll() {
    _stop();
    setState(() {
      _draft.roll(_random, pace: _pace);
      _page = 0;
      _dirty = true;
      _warning = null;
    });
    _popPage();
  }

  void _rollPage() {
    setState(() {
      _draft.roll(
        _random,
        pace: _pace,
        from: _page * 2,
        to: _page * 2 + 2,
        only: _part,
      );
      _dirty = true;
      _warning = null;
    });
    _popPage();
  }

  void _choosePart(DraftPart part) {
    if (part == _part) return;
    setState(() {
      _part = part;
      _warning = null;
    });
    _popPage();
  }

  void _turn(int page) {
    setState(() {
      _page = page;
      _warning = null;
    });
  }

  void _sound(int row) => unawaited(
    widget.tones.playNote(
      renderTone(_draft.pitch(_part, row), part: _part.index),
    ),
  );

  void _tapAt(int step, int row) {
    final (result, note) = _draft.tap(_part, step, row);
    setState(() {
      _dirty = true;
      _warning = switch (result) {
        DraftTap.stackFull => '和音は同時に4音までです',
        DraftTap.partFull => '${_partName(_part)}の音は${_part.limit}個までです',
        _ => null,
      };
    });
    if (note != null) {
      _sound(row);
      _popIn([note]);
    }
    _dragging = note;
  }

  void _stretchTo(int step) {
    final note = _dragging;
    if (note == null) return;
    final pageEnd = (_page + 1) * _pageSteps;
    final length = math.min(step, pageEnd - 1) - note.step + 1;
    if (_draft.stretch(_part, note, length)) setState(() {});
  }

  void _play() {
    if (_clock.isAnimating) return _stop();
    unawaited(widget.tones.playSong(renderScore(_draft.toScore())));
    _clock.forward(from: 0);
    setState(() {});
  }

  void _stop() {
    if (!_clock.isAnimating && _clock.value == 0) return;
    unawaited(widget.tones.stop());
    _clock
      ..stop()
      ..value = 0;
    if (mounted) setState(() {});
  }

  void _followPlayhead() {
    if (!_clock.isAnimating) return;
    final page = (_clock.value * _pages).floor().clamp(0, _pages - 1);
    if (page != _page) setState(() => _page = page);
  }

  void _clear() {
    _stop();
    setState(() {
      _draft.clear();
      _dirty = true;
      _warning = null;
    });
  }

  void _save() {
    _stop();
    _dirty = false;
    final title = _title.text.trim();
    Navigator.of(context).pop<ComposedSong>((
      title: title.isEmpty ? widget.title : title,
      lanes: _draft.toScore(),
    ));
  }

  Future<void> _leave() async {
    final leave = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: const Text('つくりかけの曲を捨てますか？'),
        content: const Text('保存していない音は消えます。'),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialogContext, false),
            child: const Text('つづける'),
          ),
          TextButton(
            onPressed: () => Navigator.pop(dialogContext, true),
            child: const Text('捨てる'),
          ),
        ],
      ),
    );
    if ((leave ?? false) && mounted) {
      _dirty = false;
      Navigator.of(context).pop();
    }
  }

  @override
  Widget build(BuildContext context) {
    final playing = _clock.isAnimating;
    return PopScope<ComposedSong>(
      canPop: !_dirty,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop) unawaited(_leave());
      },
      child: Scaffold(
        backgroundColor: AppTokens.surfaceColor,
        bottomNavigationBar: SafeArea(
          top: false,
          child: Center(
            heightFactor: 1,
            child: ConstrainedBox(
              constraints: const BoxConstraints(
                maxWidth: AppTokens.contentWidth,
              ),
              child: Padding(
                padding: const EdgeInsets.fromLTRB(12, 8, 12, 8),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Row(
                      children: [
                        Expanded(
                          child: OutlinedButton(
                            style: OutlinedButton.styleFrom(
                              minimumSize: const Size.fromHeight(48),
                            ),
                            onPressed: _draft.isEmpty ? null : _clear,
                            child: const Text('ぜんぶ消す'),
                          ),
                        ),
                        const SizedBox(width: 8),
                        Expanded(
                          child: FilledButton(
                            style: FilledButton.styleFrom(
                              backgroundColor: const Color(0xFF4FAE8C),
                              minimumSize: const Size.fromHeight(48),
                            ),
                            onPressed: _draft.hasMelody ? _save : null,
                            child: const Text('保存して使う'),
                          ),
                        ),
                      ],
                    ),
                    if (!_draft.hasMelody)
                      const Padding(
                        padding: EdgeInsets.only(top: 6),
                        child: Text(
                          'メロディを1音以上置くと保存できます',
                          textAlign: TextAlign.center,
                          style: TextStyle(
                            fontSize: 12,
                            color: AppTokens.mutedInk,
                          ),
                        ),
                      ),
                  ],
                ),
              ),
            ),
          ),
        ),
        body: SafeArea(
          child: Center(
            child: ConstrainedBox(
              constraints: const BoxConstraints(
                maxWidth: AppTokens.contentWidth,
              ),
              child: ListView(
                padding: const EdgeInsets.fromLTRB(12, 8, 12, 24),
                children: [
                  Row(
                    children: [
                      IconButton(
                        tooltip: '閉じる',
                        onPressed: () => Navigator.maybePop(context),
                        icon: const Icon(Icons.close),
                      ),
                      Expanded(
                        child: TextField(
                          controller: _title,
                          maxLength: 40,
                          style: const TextStyle(
                            fontSize: 18,
                            fontWeight: FontWeight.w800,
                          ),
                          decoration: const InputDecoration(
                            labelText: '曲名',
                            counterText: '',
                            border: InputBorder.none,
                          ),
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 8),
                  Row(
                    children: [
                      Expanded(
                        child: FilledButton.icon(
                          style: FilledButton.styleFrom(
                            backgroundColor: AppTokens.ink,
                            minimumSize: const Size.fromHeight(48),
                          ),
                          onPressed: _roll,
                          icon: const Icon(Icons.casino_outlined),
                          label: const Text('サイコロで作る'),
                        ),
                      ),
                      const SizedBox(width: 8),
                      FilledButton(
                        style: FilledButton.styleFrom(
                          backgroundColor: AppTokens.seedColor,
                          minimumSize: const Size(104, 48),
                        ),
                        onPressed: _play,
                        child: Text(playing ? '■ 止める' : '▶ 聞く'),
                      ),
                    ],
                  ),
                  const SizedBox(height: 10),
                  Wrap(
                    spacing: 6,
                    runSpacing: 6,
                    children: [
                      for (final (mood, label) in const [
                        (DraftMood.bright, '明るい'),
                        (DraftMood.wistful, '切ない'),
                      ])
                        _Pill(
                          label: label,
                          selected: _draft.mood == mood,
                          onTap: () => setState(() {
                            _draft.mood = mood;
                            _dirty = true;
                          }),
                        ),
                      const SizedBox(width: 6),
                      for (final (pace, label) in const [
                        (DraftPace.calm, 'ゆったり'),
                        (DraftPace.steady, 'ふつう'),
                        (DraftPace.lively, 'にぎやか'),
                      ])
                        _Pill(
                          label: label,
                          selected: _pace == pace,
                          onTap: () => setState(() => _pace = pace),
                        ),
                    ],
                  ),
                  const SizedBox(height: 12),
                  _rollCard(),
                  const SizedBox(height: 10),
                  _PageMap(draft: _draft, page: _page, onPage: _turn),
                  const SizedBox(height: 8),
                  Semantics(
                    liveRegion: true,
                    child: Text(
                      _warning ?? '${_partHint(_part)}タップで置く・消す、横になぞると長い音。',
                      style: TextStyle(
                        fontSize: 12,
                        height: 1.5,
                        color: _warning == null
                            ? AppTokens.mutedInk
                            : const Color(0xFFD9534F),
                        fontWeight: _warning == null
                            ? FontWeight.w500
                            : FontWeight.w800,
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }

  Widget _rollCard() => Container(
    padding: const EdgeInsets.fromLTRB(8, 8, 8, 8),
    decoration: BoxDecoration(
      color: AppTokens.tile,
      borderRadius: BorderRadius.circular(22),
    ),
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        _PartSwitch(part: _part, onPart: _choosePart),
        const SizedBox(height: 6),
        Row(
          children: [
            _PageButton(
              icon: Icons.chevron_left,
              tooltip: '前の2小節',
              onTap: () => _turn((_page + _pages - 1) % _pages),
            ),
            Expanded(
              child: Text(
                '${_page * 2 + 1}〜${_page * 2 + 2}小節',
                textAlign: TextAlign.center,
                style: const TextStyle(
                  fontSize: 13,
                  fontWeight: FontWeight.w800,
                ),
              ),
            ),
            _PageButton(
              icon: Icons.chevron_right,
              tooltip: '次の2小節',
              onTap: () => _turn((_page + 1) % _pages),
            ),
          ],
        ),
        const SizedBox(height: 6),
        LayoutBuilder(
          builder: (context, constraints) {
            final geometry = _RollGeometry(constraints.maxWidth);
            return Semantics(
              label: '${_partName(_part)}を打ち込むマス目',
              child: GestureDetector(
                behavior: HitTestBehavior.opaque,
                dragStartBehavior: DragStartBehavior.down,
                onTapUp: (details) {
                  final cell = geometry.cellAt(details.localPosition, _page);
                  if (cell != null) _tapAt(cell.$1, cell.$2);
                  _dragging = null;
                },
                onHorizontalDragStart: (details) {
                  final cell = geometry.cellAt(details.localPosition, _page);
                  if (cell == null) return;
                  final held = _draft.noteAt(_part, cell.$1, cell.$2);
                  if (held != null) {
                    _dragging = held;
                  } else {
                    _tapAt(cell.$1, cell.$2);
                  }
                },
                onHorizontalDragUpdate: (details) {
                  final cell = geometry.cellAt(
                    details.localPosition,
                    _page,
                    clampColumn: true,
                  );
                  if (cell != null) _stretchTo(cell.$1);
                },
                onHorizontalDragEnd: (_) => _dragging = null,
                onHorizontalDragCancel: () => _dragging = null,
                child: CustomPaint(
                  size: Size(constraints.maxWidth, geometry.height),
                  painter: _RollPainter(
                    draft: _draft,
                    part: _part,
                    page: _page,
                    geometry: geometry,
                    pop: _pop,
                    popDelays: _popDelays,
                    clock: _clock,
                    playing: _clock.isAnimating,
                  ),
                ),
              ),
            );
          },
        ),
        const SizedBox(height: 6),
        Row(
          children: [
            const SizedBox(width: _RollGeometry.nameWidth + 2),
            for (final bar in [_page * 2, _page * 2 + 1]) ...[
              Expanded(
                child: Container(
                  padding: const EdgeInsets.symmetric(vertical: 3),
                  decoration: BoxDecoration(
                    color: Colors.white,
                    borderRadius: BorderRadius.circular(6),
                  ),
                  child: Text(
                    _draft.chordName(bar) ?? '—',
                    textAlign: TextAlign.center,
                    style: const TextStyle(
                      fontSize: 11,
                      fontWeight: FontWeight.w800,
                      color: AppTokens.mutedInk,
                    ),
                  ),
                ),
              ),
              if (bar.isEven) const SizedBox(width: 2),
            ],
          ],
        ),
        const SizedBox(height: 8),
        OutlinedButton(
          style: OutlinedButton.styleFrom(
            backgroundColor: Colors.white,
            minimumSize: const Size.fromHeight(44),
          ),
          onPressed: _rollPage,
          child: Text('この2小節の${_partName(_part)}だけ振り直す'),
        ),
      ],
    ),
  );
}

final class _Pill extends StatelessWidget {
  const _Pill({
    required this.label,
    required this.selected,
    required this.onTap,
  });

  final String label;
  final bool selected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) => Semantics(
    button: true,
    selected: selected,
    child: Material(
      color: selected ? AppTokens.ink : AppTokens.tile,
      shape: const StadiumBorder(),
      child: InkWell(
        customBorder: const StadiumBorder(),
        onTap: onTap,
        child: ConstrainedBox(
          constraints: const BoxConstraints(minHeight: 36),
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
            child: Text(
              label,
              style: TextStyle(
                fontSize: 13,
                fontWeight: FontWeight.w800,
                color: selected ? Colors.white : AppTokens.ink,
              ),
            ),
          ),
        ),
      ),
    ),
  );
}

final class _PartSwitch extends StatelessWidget {
  const _PartSwitch({required this.part, required this.onPart});

  final DraftPart part;
  final ValueChanged<DraftPart> onPart;

  @override
  Widget build(BuildContext context) => Container(
    padding: const EdgeInsets.all(4),
    decoration: BoxDecoration(
      color: const Color(0xFFE4E3DE),
      borderRadius: BorderRadius.circular(14),
    ),
    child: Row(
      children: [
        for (final each in DraftPart.values)
          Expanded(
            child: Semantics(
              button: true,
              selected: each == part,
              child: GestureDetector(
                onTap: () => onPart(each),
                child: AnimatedContainer(
                  duration: const Duration(milliseconds: 160),
                  height: 40,
                  decoration: BoxDecoration(
                    color: each == part ? Colors.white : Colors.transparent,
                    borderRadius: BorderRadius.circular(11),
                    boxShadow: each == part
                        ? const [
                            BoxShadow(
                              color: Color(0x1F000000),
                              blurRadius: 3,
                              offset: Offset(0, 1),
                            ),
                          ]
                        : null,
                  ),
                  child: Row(
                    mainAxisAlignment: MainAxisAlignment.center,
                    children: [
                      Container(
                        width: 10,
                        height: 10,
                        decoration: BoxDecoration(
                          shape: BoxShape.circle,
                          color: each == DraftPart.melody
                              ? null
                              : _noteColor(each, 0),
                          gradient: each == DraftPart.melody
                              ? const LinearGradient(colors: _melodyColors)
                              : null,
                        ),
                      ),
                      const SizedBox(width: 6),
                      Text(
                        _partName(each),
                        style: const TextStyle(
                          fontSize: 13,
                          fontWeight: FontWeight.w800,
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ),
          ),
      ],
    ),
  );
}

final class _PageButton extends StatelessWidget {
  const _PageButton({
    required this.icon,
    required this.tooltip,
    required this.onTap,
  });

  final IconData icon;
  final String tooltip;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) => IconButton.filledTonal(
    tooltip: tooltip,
    style: IconButton.styleFrom(backgroundColor: Colors.white),
    onPressed: onTap,
    icon: Icon(icon),
  );
}

/// Where the rows and columns of the roll are, for painting and touching.
final class _RollGeometry {
  _RollGeometry(this.width)
    : cell = (width - nameWidth - gap * columns) / columns;

  static const nameWidth = 30.0;
  static const gap = 2.0;
  static const rowHeight = 22.0;
  static const columns = 2 * SongDraft.stepsPerBar;

  final double width;
  final double cell;

  double get height => SongDraft.rows * (rowHeight + gap) - gap;

  double left(int column) => nameWidth + gap + column * (cell + gap);
  double top(int row) => (SongDraft.rows - 1 - row) * (rowHeight + gap);

  /// The step and row under [position] on [page], or null off the cells.
  (int, int)? cellAt(Offset position, int page, {bool clampColumn = false}) {
    var column = ((position.dx - nameWidth - gap) / (cell + gap)).floor();
    final row = SongDraft.rows - 1 - (position.dy / (rowHeight + gap)).floor();
    if (clampColumn) column = column.clamp(0, columns - 1);
    if (column < 0 || column >= columns || row < 0 || row >= SongDraft.rows) {
      return null;
    }
    return (page * columns + column, row);
  }
}

final class _RollPainter extends CustomPainter {
  _RollPainter({
    required this.draft,
    required this.part,
    required this.page,
    required this.geometry,
    required this.pop,
    required this.popDelays,
    required this.clock,
    required this.playing,
  }) : super(repaint: Listenable.merge([pop, clock]));

  final SongDraft draft;
  final DraftPart part;
  final int page;
  final _RollGeometry geometry;
  final AnimationController pop;
  final Map<DraftNote, int> popDelays;
  final Animation<double> clock;
  final bool playing;

  static const _columns = _RollGeometry.columns;

  @override
  void paint(Canvas canvas, Size size) {
    final g = geometry;
    final names = TextPainter(textDirection: TextDirection.ltr);
    for (var row = 0; row < SongDraft.rows; row++) {
      final top = g.top(row);
      names
        ..text = TextSpan(
          text: _rowNames[row % 7] + (row >= 7 ? '↑' : ''),
          style: const TextStyle(
            fontSize: 10,
            fontWeight: FontWeight.w800,
            color: AppTokens.mutedInk,
          ),
        )
        ..layout();
      names.paint(
        canvas,
        Offset(
          _RollGeometry.nameWidth - 4 - names.width,
          top + (_RollGeometry.rowHeight - names.height) / 2,
        ),
      );
      for (var column = 0; column < _columns; column++) {
        final rect = RRect.fromRectAndRadius(
          Rect.fromLTWH(g.left(column), top, g.cell, _RollGeometry.rowHeight),
          const Radius.circular(4),
        );
        canvas.drawRRect(
          rect,
          Paint()
            ..color = row % 7 == 0
                ? const Color(0xFFFBF3F2)
                : column.isEven
                ? const Color(0xFFF7F6F3)
                : Colors.white,
        );
        if (column % SongDraft.stepsPerBar == 0) {
          canvas.drawRect(
            Rect.fromLTWH(g.left(column), top, 2, _RollGeometry.rowHeight),
            Paint()..color = const Color(0xFFD4D3CE),
          );
        }
      }
    }

    final from = page * _columns, to = from + _columns;
    bool inPage(DraftNote n) => n.step < to && n.end > from;
    for (final other in DraftPart.values) {
      if (other == part) continue;
      for (final note in draft.notes(other).where(inPage)) {
        final row = _ghostRow(other, note.row);
        if (row == null) continue;
        _note(canvas, note, row, _noteColor(other, note.row), ghost: true);
      }
    }
    final elapsed = pop.value * pop.duration!.inMilliseconds;
    for (final note in draft.notes(part).where(inPage)) {
      final delay = popDelays[note];
      final t = delay == null || !pop.isAnimating
          ? 1.0
          : ((elapsed - delay) / _ComposerScreenState._popMs).clamp(0.0, 1.0);
      _note(canvas, note, note.row, _noteColor(part, note.row), pop: t);
    }

    if (playing) {
      final step = clock.value * SongDraft.steps - from;
      if (step >= 0 && step <= _columns) {
        final x = g.left(0) + step * (g.cell + _RollGeometry.gap);
        canvas.drawRect(
          Rect.fromLTWH(x - 1, 0, 2, size.height),
          Paint()..color = AppTokens.seedColor,
        );
      }
    }
  }

  // Where a note of another part sits on this part's rows: the same pitch,
  // moved by octaves into range, or null when it is not on the scale.
  int? _ghostRow(DraftPart other, int row) {
    var pitch = draft.pitch(other, row);
    while (pitch < part.base) {
      pitch += 12;
    }
    while (pitch > draft.pitch(part, SongDraft.rows - 1)) {
      pitch -= 12;
    }
    for (var r = 0; r < SongDraft.rows; r++) {
      if (draft.pitch(part, r) == pitch) return r;
    }
    return null;
  }

  void _note(
    Canvas canvas,
    DraftNote note,
    int row,
    Color color, {
    bool ghost = false,
    double pop = 1,
  }) {
    final g = geometry;
    final first = math.max(note.step, page * _columns) - page * _columns;
    final last = math.min(note.end, (page + 1) * _columns) - page * _columns;
    final width =
        (last - first) * (g.cell + _RollGeometry.gap) - _RollGeometry.gap - 2;
    var rect = Rect.fromLTWH(
      g.left(first) + 1,
      g.top(row) + (ghost ? 7 : 1),
      width,
      _RollGeometry.rowHeight - (ghost ? 14 : 2),
    );
    if (pop < 1) {
      // squash and stretch: in tall and thin, past round, then settled
      final (sx, sy) = pop < .6
          ? _mix((.4, 1.4), (1.15, .85), Curves.easeOut.transform(pop / .6))
          : _mix(
              (1.15, .85),
              (1, 1),
              Curves.easeInOut.transform((pop - .6) / .4),
            );
      rect = Rect.fromCenter(
        center: rect.center,
        width: rect.width * sx,
        height: rect.height * sy,
      );
    }
    canvas.drawRRect(
      RRect.fromRectAndRadius(rect, Radius.circular(ghost ? 3 : 5)),
      Paint()..color = ghost ? color.withValues(alpha: .25) : color,
    );
  }

  static (double, double) _mix(
    (double, double) a,
    (double, double) b,
    double t,
  ) => (a.$1 + (b.$1 - a.$1) * t, a.$2 + (b.$2 - a.$2) * t);

  @override
  bool shouldRepaint(_RollPainter old) => true;
}

/// The eight bars in four pages of two, with each page's notes as dots;
/// tapping one opens it.
final class _PageMap extends StatelessWidget {
  const _PageMap({
    required this.draft,
    required this.page,
    required this.onPage,
  });

  final SongDraft draft;
  final int page;
  final ValueChanged<int> onPage;

  @override
  Widget build(BuildContext context) => Row(
    children: [
      for (var p = 0; p < 4; p++) ...[
        if (p > 0) const SizedBox(width: 4),
        Expanded(
          child: Semantics(
            button: true,
            selected: p == page,
            label: '${p * 2 + 1}〜${p * 2 + 2}小節',
            child: GestureDetector(
              onTap: () => onPage(p),
              child: Container(
                height: 22,
                decoration: BoxDecoration(
                  color: const Color(0xFFE6E5E0),
                  borderRadius: BorderRadius.circular(5),
                  border: Border.all(
                    color: p == page ? AppTokens.ink : Colors.transparent,
                    width: 2,
                  ),
                ),
                child: CustomPaint(painter: _MapPainter(draft, p)),
              ),
            ),
          ),
        ),
      ],
    ],
  );
}

final class _MapPainter extends CustomPainter {
  _MapPainter(this.draft, this.page);

  final SongDraft draft;
  final int page;

  @override
  void paint(Canvas canvas, Size size) {
    const columns = _RollGeometry.columns;
    for (final part in DraftPart.values) {
      final floor = switch (part) {
        DraftPart.bass => 1.0,
        DraftPart.chords => 4.0,
        DraftPart.melody => 7.0,
      };
      for (final note in draft.notes(part)) {
        if (note.step < page * columns || note.step >= (page + 1) * columns) {
          continue;
        }
        final x = (note.step - page * columns) / columns * size.width;
        canvas.drawRect(
          Rect.fromLTWH(
            x,
            size.height - floor - note.row * .3 - 2,
            math.max(2, note.length / columns * size.width - 1),
            2,
          ),
          Paint()..color = _noteColor(part, note.row),
        );
      }
    }
  }

  @override
  bool shouldRepaint(_MapPainter old) => true;
}
