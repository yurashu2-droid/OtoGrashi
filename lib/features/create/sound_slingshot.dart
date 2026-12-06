import 'dart:math' as math;
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter/scheduler.dart';

import '../../design/tokens.dart';
import '../../domain/clip_asset.dart';

/// Something to play with while a song is made: pull a collected sound back
/// like a slingshot and let go. When it hits a note it plays at that note's
/// pitch and bounces on, so one throw can play a little run. There is no
/// score and no miss: a sound that hits nothing comes home and plays as it is.
///
/// A ticker runs only while something moves, so the screen settles when
/// nobody plays; the idle hop follows the making screen's own [beat].
final class SoundSlingshot extends StatefulWidget {
  const SoundSlingshot({
    required this.clips,
    required this.thumbnails,
    required this.onPlay,
    this.beat = 0,
    super.key,
  });

  final List<ClipAsset> clips;
  final Map<String, Uint8List> thumbnails;

  /// Plays [clip] moved by [semitones].
  final void Function(ClipAsset clip, int semitones) onPlay;

  /// Advances with the making screen's tick; the waiting sounds hop to it.
  final int beat;

  @override
  State<SoundSlingshot> createState() => _SoundSlingshotState();
}

const _notes = <(String, int)>[
  ('ド', 0),
  ('レ', 2),
  ('ミ', 4),
  ('ファ', 5),
  ('ソ', 7),
  ('ラ', 9),
  ('シ', 11),
  ('ド', 12),
];

final class _Shot {
  _Shot(this.position, this.velocity);

  Offset position;
  Offset velocity;
  double flown = 0;
  bool hit = false;
  Offset? homeFrom;
  double home = 0;
}

final class _Spark {
  _Spark(this.position, this.velocity, this.color);

  Offset position;
  Offset velocity;
  final Color color;
  double life = 1;
}

class _SoundSlingshotState extends State<SoundSlingshot>
    with SingleTickerProviderStateMixin {
  static const _soundRadius = 22.0;
  static const _noteRadius = 17.0;
  static const _maxPull = 90.0;
  static const _launch = 1500.0;
  static const _gravity = 1500.0;

  late final Ticker _ticker = createTicker(_tick);
  final _pulls = <int, Offset>{};
  final _shots = <int, _Shot>{};
  final _sparks = <_Spark>[];
  final _noteHits = List<double>.filled(_notes.length, -1);
  final _notePops = List<int>.filled(_notes.length, 0);
  final _taps = <int, int>{};
  final _random = math.Random();
  var _last = Duration.zero;
  var _clock = 0.0;
  var _frozenUntil = 0.0;
  var _shake = 0.0;
  var _thrown = 0;
  Size _size = Size.zero;

  List<ClipAsset> get _clips => widget.clips.take(6).toList();
  bool get _calm => MediaQuery.disableAnimationsOf(context);

  @override
  void dispose() {
    _ticker.dispose();
    super.dispose();
  }

  Offset _anchor(int index) {
    final count = _clips.length;
    final gap = math.min(58.0, _size.width / math.max(count, 1));
    final left = (_size.width - gap * count) / 2;
    return Offset(left + gap * (index + 0.5), _size.height - _soundRadius - 6);
  }

  /// The notes climb from the lower left to the upper right, as a scale does.
  Offset _note(int index) {
    final t = index / (_notes.length - 1);
    return Offset(
      _size.width * (0.1 + 0.8 * t),
      _size.height * (0.46 - 0.34 * t),
    );
  }

  Color _noteColor(int index) =>
      HSVColor.fromAHSV(1, (index * 42.0) % 360, 0.5, 0.92).toColor();

  void _wake() {
    if (_ticker.isActive) return;
    _last = Duration.zero;
    _ticker.start();
  }

  void _tick(Duration elapsed) {
    final dt = ((elapsed - _last).inMicroseconds / 1e6).clamp(0.0, 1 / 30);
    _last = elapsed;
    _clock += dt;
    final frozen = _clock < _frozenUntil;
    final clips = _clips;
    for (final entry in _shots.entries.toList()) {
      final index = entry.key, shot = entry.value;
      if (index >= clips.length) {
        _shots.remove(index);
        continue;
      }
      if (shot.homeFrom != null) {
        shot.home += dt / 0.4;
        if (shot.home >= 1) _shots.remove(index);
        continue;
      }
      if (frozen) continue;
      _fly(shot, clips[index], dt);
      // It starts below the field when pulled far, so only a falling sound has left it.
      final gone =
          shot.velocity.dy > 0 && shot.position.dy > _size.height + _soundRadius;
      if (gone || shot.flown > 5) {
        if (!shot.hit) widget.onPlay(clips[index], 0);
        shot.homeFrom = Offset(
          shot.position.dx.clamp(0, _size.width),
          _size.height + _soundRadius,
        );
      }
    }
    for (final spark in _sparks) {
      spark.position += spark.velocity * dt;
      spark.velocity = spark.velocity * math.pow(0.02, dt).toDouble();
      spark.life -= dt / 0.5;
    }
    _sparks.removeWhere((spark) => spark.life <= 0);
    _shake = math.max(0, _shake - dt * 6);
    if (_shots.isEmpty && _sparks.isEmpty && _shake == 0) _ticker.stop();
    setState(() {});
  }

  void _fly(_Shot shot, ClipAsset clip, double dt) {
    shot.flown += dt;
    shot.velocity += Offset(0, _gravity * dt);
    shot.position += shot.velocity * dt;
    var Offset(dx: x, dy: y) = shot.position;
    var Offset(dx: vx, dy: vy) = shot.velocity;
    if (x < _soundRadius && vx < 0 || x > _size.width - _soundRadius && vx > 0) {
      vx = -vx * 0.7;
      x = x.clamp(_soundRadius, _size.width - _soundRadius);
    }
    if (y < _soundRadius && vy < 0) {
      vy = -vy * 0.7;
      y = _soundRadius;
    }
    shot.position = Offset(x, y);
    shot.velocity = Offset(vx, vy);
    for (var note = 0; note < _notes.length; note++) {
      final centre = _note(note);
      final apart = shot.position - centre;
      final reach = _soundRadius + _noteRadius;
      if (apart.distance >= reach || _clock - _noteHits[note] < 0.2) continue;
      _noteHits[note] = _clock;
      _notePops[note]++;
      shot.hit = true;
      widget.onPlay(clip, _notes[note].$2);
      final normal = apart.distance == 0
          ? const Offset(0, -1)
          : apart / apart.distance;
      final along = shot.velocity.dx * normal.dx + shot.velocity.dy * normal.dy;
      if (along < 0) {
        shot.velocity = (shot.velocity - normal * (2 * along)) * 0.78;
      }
      shot.position = centre + normal * (reach + 1);
      // A beat of stillness sells the hit; the shake and sparks follow it.
      _frozenUntil = _clock + 0.06;
      if (!_calm) {
        _shake = 1;
        for (var n = 0; n < 10; n++) {
          final angle = n / 10 * math.pi * 2 + _random.nextDouble() * 0.5;
          final speed = 160 + _random.nextDouble() * 140;
          _sparks.add(
            _Spark(
              centre,
              Offset(math.cos(angle), math.sin(angle)) * speed,
              _noteColor(note),
            ),
          );
        }
      }
    }
  }

  void _pull(int index, Offset delta) {
    final pulled = (_pulls[index] ?? Offset.zero) + delta;
    setState(
      () => _pulls[index] = pulled.distance > _maxPull
          ? pulled / pulled.distance * _maxPull
          : pulled,
    );
  }

  void _release(int index) {
    final pull = _pulls.remove(index);
    if (pull == null || pull.distance < 14) {
      setState(() {});
      return;
    }
    _thrown++;
    _shots[index] = _Shot(_anchor(index) + pull, -pull * (_launch / _maxPull));
    _wake();
  }

  void _tap(int index) {
    if (_shots.containsKey(index)) return;
    widget.onPlay(_clips[index], 0);
    setState(() => _taps[index] = (_taps[index] ?? 0) + 1);
  }

  /// Where the sound would go if let go now: a few dots of its first flight.
  List<Offset> _aim() {
    final dots = <Offset>[];
    for (final MapEntry(key: index, value: pull) in _pulls.entries) {
      if (pull.distance < 14) continue;
      final start = _anchor(index) + pull;
      final velocity = -pull * (_launch / _maxPull);
      for (var n = 1; n <= 8; n++) {
        final t = n * 0.045;
        dots.add(start + velocity * t + Offset(0, _gravity * t * t / 2));
      }
    }
    return dots;
  }

  @override
  Widget build(BuildContext context) {
    final clips = _clips;
    final calm = _calm;
    return LayoutBuilder(
      builder: (context, constraints) {
        _size = constraints.biggest;
        final shake = calm || _shake == 0
            ? Offset.zero
            : Offset(
                math.sin(_clock * 90) * 3 * _shake,
                math.cos(_clock * 70) * 2 * _shake,
              );
        final hopping = clips.isEmpty || calm
            ? -1
            : widget.beat % (clips.length + 2);
        return Transform.translate(
          offset: shake,
          child: Stack(
            clipBehavior: Clip.none,
            children: [
              Positioned.fill(
                child: CustomPaint(
                  painter: _SlingPainter(
                    bands: [
                      for (final MapEntry(key: index, value: pull)
                          in _pulls.entries)
                        if (index < clips.length)
                          (_anchor(index), _anchor(index) + pull),
                    ],
                    aim: _aim(),
                    sparks: _sparks,
                  ),
                ),
              ),
              for (var note = 0; note < _notes.length; note++)
                Positioned(
                  left: _note(note).dx - _noteRadius,
                  top: _note(note).dy - _noteRadius,
                  child: _NoteBubble(
                    label: _notes[note].$1,
                    color: _noteColor(note),
                    pops: _notePops[note],
                    size: _noteRadius * 2,
                  ),
                ),
              if (_thrown == 0 && clips.isNotEmpty)
                Positioned(
                  left: 0,
                  right: 0,
                  top: _size.height * 0.56,
                  child: const IgnorePointer(
                    child: Text(
                      '音を下に引っぱって、はなしてみよう',
                      textAlign: TextAlign.center,
                      style: TextStyle(
                        fontSize: 12,
                        fontWeight: FontWeight.w700,
                        color: AppTokens.mutedInk,
                      ),
                    ),
                  ),
                ),
              for (var index = 0; index < clips.length; index++)
                _sound(index, clips[index], index == hopping),
            ],
          ),
        );
      },
    );
  }

  Widget _sound(int index, ClipAsset clip, bool hop) {
    final anchor = _anchor(index);
    final shot = _shots[index];
    final pull = _pulls[index];
    var position = anchor;
    var stretch = 0.0;
    var angle = 0.0;
    if (shot != null && shot.homeFrom != null) {
      position = Offset.lerp(
        shot.homeFrom,
        anchor,
        Curves.easeOutBack.transform(shot.home.clamp(0.0, 1.0)),
      )!;
    } else if (shot != null) {
      position = shot.position;
      stretch = (shot.velocity.distance / _launch).clamp(0.0, 1.0) * 0.28;
      angle = math.atan2(shot.velocity.dy, shot.velocity.dx);
    } else if (pull != null) {
      position = anchor + pull;
      stretch = pull.distance / _maxPull * 0.22;
      angle = math.atan2(pull.dy, pull.dx);
    }
    // Stretched along the way it moves and thinned across it, so it keeps its size.
    final matrix = Matrix4.rotationZ(angle)
      ..scaleByDouble(1 + stretch, 1 - stretch * 0.6, 1, 1)
      ..rotateZ(-angle);
    final resting = shot == null && pull == null;
    return Positioned(
      left: position.dx - _soundRadius,
      top: position.dy - _soundRadius,
      child: Semantics(
        button: true,
        excludeSemantics: true,
        label: '${clip.label}を鳴らす',
        child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTap: () => _tap(index),
          onPanStart: shot != null ? null : (_) => _pull(index, Offset.zero),
          onPanUpdate: shot != null
              ? null
              : (details) => _pull(index, details.delta),
          onPanEnd: shot != null ? null : (_) => _release(index),
          onPanCancel: () => setState(() => _pulls.remove(index)),
          child: AnimatedSlide(
            offset: resting && hop ? const Offset(0, -0.3) : Offset.zero,
            duration: const Duration(milliseconds: 220),
            curve: hop ? Curves.easeOut : Curves.bounceOut,
            child: TweenAnimationBuilder<double>(
              key: ValueKey(_taps[index] ?? 0),
              tween: Tween(begin: (_taps[index] ?? 0) == 0 ? 1 : 1.3, end: 1),
              duration: const Duration(milliseconds: 420),
              curve: Curves.elasticOut,
              builder: (context, scale, child) =>
                  Transform.scale(scale: scale, child: child),
              child: Transform(
                alignment: Alignment.center,
                transform: matrix,
                child: _SoundChip(
                  image: widget.thumbnails[clip.id],
                  color: AppTokens.soundColor(index),
                  number: index + 1,
                  size: _soundRadius * 2,
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

final class _NoteBubble extends StatelessWidget {
  const _NoteBubble({
    required this.label,
    required this.color,
    required this.pops,
    required this.size,
  });

  final String label;
  final Color color;
  final int pops;
  final double size;

  @override
  Widget build(BuildContext context) => TweenAnimationBuilder<double>(
    // Hit: swells at once, then wobbles back past its size and settles.
    key: ValueKey(pops),
    tween: Tween(begin: pops == 0 ? 1 : 1.55, end: 1),
    duration: const Duration(milliseconds: 520),
    curve: Curves.elasticOut,
    builder: (context, scale, child) =>
        Transform.scale(scale: scale, child: child),
    child: Container(
      width: size,
      height: size,
      alignment: Alignment.center,
      decoration: BoxDecoration(
        color: color,
        shape: BoxShape.circle,
        border: Border.all(color: AppTokens.tile, width: 2),
      ),
      child: Text(
        label,
        style: const TextStyle(
          color: Colors.white,
          fontSize: 11,
          fontWeight: FontWeight.w800,
        ),
      ),
    ),
  );
}

final class _SoundChip extends StatelessWidget {
  const _SoundChip({
    required this.image,
    required this.color,
    required this.number,
    required this.size,
  });

  final Uint8List? image;
  final Color color;
  final int number;
  final double size;

  @override
  Widget build(BuildContext context) => SizedBox.square(
    dimension: size,
    child: Stack(
      clipBehavior: Clip.none,
      children: [
        Positioned.fill(
          child: ClipRRect(
            borderRadius: BorderRadius.circular(12),
            child: image != null
                ? Image.memory(
                    image!,
                    fit: BoxFit.cover,
                    gaplessPlayback: true,
                    errorBuilder: (context, error, stackTrace) =>
                        ColoredBox(color: color),
                  )
                : ColoredBox(color: color),
          ),
        ),
        Positioned(
          left: -4,
          top: -4,
          child: Container(
            width: 18,
            height: 18,
            alignment: Alignment.center,
            decoration: BoxDecoration(
              color: color,
              borderRadius: BorderRadius.circular(6),
              border: Border.all(color: AppTokens.tile, width: 1.5),
            ),
            child: Text(
              '$number',
              style: const TextStyle(
                color: Colors.white,
                fontSize: 9,
                fontWeight: FontWeight.w800,
              ),
            ),
          ),
        ),
      ],
    ),
  );
}

final class _SlingPainter extends CustomPainter {
  _SlingPainter({
    required this.bands,
    required this.aim,
    required List<_Spark> sparks,
  }) : _sparks = [
        for (final spark in sparks)
          (spark.position, spark.color, spark.life.clamp(0.0, 1.0)),
      ];

  final List<(Offset, Offset)> bands;
  final List<Offset> aim;
  final List<(Offset, Color, double)> _sparks;

  @override
  void paint(Canvas canvas, Size size) {
    final band = Paint()
      ..color = AppTokens.ink.withValues(alpha: 0.55)
      ..strokeWidth = 3
      ..strokeCap = StrokeCap.round;
    for (final (anchor, held) in bands) {
      canvas.drawLine(anchor + const Offset(-18, 0), held, band);
      canvas.drawLine(anchor + const Offset(18, 0), held, band);
    }
    final dot = Paint()..color = AppTokens.ink.withValues(alpha: 0.25);
    for (final point in aim) {
      canvas.drawCircle(point, 2.5, dot);
    }
    for (final (position, color, life) in _sparks) {
      canvas.drawCircle(
        position,
        2 + 3 * life,
        Paint()..color = color.withValues(alpha: life),
      );
    }
  }

  @override
  bool shouldRepaint(_SlingPainter oldDelegate) => true;
}
