import 'dart:math' as math;
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter/scheduler.dart';

import '../../design/tokens.dart';
import '../../domain/clip_asset.dart';

/// The making screen's row of collected sounds, which hop one after another
/// over a little equaliser, with [footer] (what is happening, and how far)
/// below. Left alone it is just that. A touched sound can be pulled back
/// like a slingshot and let go; when it knocks into another sound, the one
/// it hits plays, higher the harder it was hit. Everything slides to a stop
/// and goes back into the row. A tap plays the sound as it is.
///
/// A ticker runs only while something moves, so the screen settles when
/// nobody plays; the hop and the bars follow the making screen's [beat].
final class SoundSlingshot extends StatefulWidget {
  const SoundSlingshot({
    required this.clips,
    required this.thumbnails,
    required this.onPlay,
    required this.footer,
    this.beat = 0,
    super.key,
  });

  final List<ClipAsset> clips;
  final Map<String, Uint8List> thumbnails;

  /// Plays [clip] moved by [semitones].
  final void Function(ClipAsset clip, int semitones) onPlay;
  final Widget footer;

  /// Advances with the making screen's tick; the row hops and the bars sway to it.
  final int beat;

  @override
  State<SoundSlingshot> createState() => _SoundSlingshotState();
}

final class _Sound {
  Offset position = Offset.zero;
  Offset velocity = Offset.zero;
  double swell = 1;
}

final class _Spark {
  _Spark(this.position, this.velocity, this.color);

  Offset position;
  Offset velocity;
  final Color color;
  double life = 1;
}

final class _Pop {
  _Pop(this.position, this.text, this.color);

  Offset position;
  final String text;
  final Color color;
  double age = 0;
}

final class _Pull {
  _Pull(this.from);

  final Offset from;
  Offset by = Offset.zero;
}

class _SoundSlingshotState extends State<SoundSlingshot>
    with SingleTickerProviderStateMixin {
  static const _radius = 22.0;
  static const _gap = 52.0;
  static const _bars = 18;
  static const _maxPull = 110.0;
  static const _launch = 1500.0;
  // The row, the bars and the footer, stacked as the making screen always had them.
  static const _rowBox = 84.0, _space = 30.0, _barBox = 42.0, _footerBox = 50.0;

  late final Ticker _ticker = createTicker(_tick);
  final _sounds = <_Sound>[];
  final _pulls = <int, _Pull>{};
  final _sparks = <_Spark>[];
  final _pops = <_Pop>[];
  final _taps = <int, int>{};
  final _random = math.Random();
  var _last = Duration.zero;
  var _clock = 0.0;
  var _frozenUntil = 0.0;
  var _shake = 0.0;
  var _boost = 0.0;
  Size _size = Size.zero;

  List<ClipAsset> get _clips => widget.clips.take(6).toList();
  bool get _calm => MediaQuery.disableAnimationsOf(context);
  double get _top => math.max(
    0,
    (_size.height - _rowBox - _space * 2 - _barBox - _footerBox) / 2,
  );
  double get _rowY => _top + _rowBox - _radius;

  @override
  void dispose() {
    _ticker.dispose();
    super.dispose();
  }

  Offset _home(int index) {
    final count = _clips.length;
    final gap = math.min(_gap, _size.width / math.max(count, 1));
    return Offset(_size.width / 2 + gap * (index + 0.5 - count / 2), _rowY);
  }

  bool _moving(int index) {
    final sound = _sounds[index];
    return _pulls.containsKey(index) ||
        sound.velocity.distance > 5 ||
        (sound.position - _home(index)).distance > 1.5;
  }

  bool get _playing =>
      _pulls.isNotEmpty ||
      (_ticker.isActive &&
          List.generate(_sounds.length, _moving).contains(true));

  void _wake() {
    if (_ticker.isActive) return;
    _last = Duration.zero;
    _ticker.start();
  }

  void _tick(Duration elapsed) {
    // Making a video keeps the phone busy; a slow frame still moves at full speed.
    final dt = ((elapsed - _last).inMicroseconds / 1e6).clamp(0.0, 1 / 20);
    _last = elapsed;
    _clock += dt;
    if (_clock >= _frozenUntil) _move(dt);
    for (final spark in _sparks) {
      spark.position += spark.velocity * dt;
      spark.velocity = spark.velocity * math.pow(0.02, dt).toDouble();
      spark.life -= dt / 0.5;
    }
    _sparks.removeWhere((spark) => spark.life <= 0);
    for (final pop in _pops) {
      pop.age += dt;
      pop.position += Offset(0, -30 * dt);
    }
    _pops.removeWhere((pop) => pop.age >= 0.8);
    _shake = math.max(0, _shake - dt * 6);
    _boost = math.max(0, _boost - dt * 2.5);
    final moving = List.generate(_sounds.length, _moving).contains(true);
    if (!moving &&
        _sparks.isEmpty &&
        _pops.isEmpty &&
        _shake == 0 &&
        _boost == 0) {
      for (final sound in _sounds) {
        sound
          ..velocity = Offset.zero
          ..swell = 1;
      }
      _ticker.stop();
    }
    setState(() {});
  }

  void _move(double dt) {
    final friction = math.exp(-1.7 * dt);
    for (var index = 0; index < _sounds.length; index++) {
      final sound = _sounds[index];
      if (_pulls.containsKey(index)) continue;
      sound.position += sound.velocity * dt;
      sound.velocity = sound.velocity * friction;
      var Offset(dx: x, dy: y) = sound.position;
      var Offset(dx: vx, dy: vy) = sound.velocity;
      final right = math.max(_radius, _size.width - _radius);
      final bottom = math.max(_radius, _size.height - _radius);
      if (x < _radius && vx < 0 || x > right && vx > 0) {
        vx = -vx * 0.8;
        x = x.clamp(_radius, right);
      }
      if (y < _radius && vy < 0 || y > bottom && vy > 0) {
        vy = -vy * 0.8;
        y = y.clamp(_radius, bottom);
      }
      sound.position = Offset(x, y);
      sound.velocity = Offset(vx, vy);
      // Slow enough: back into its place in the row.
      if (sound.velocity.distance < 60) {
        final pull = math.min(1.0, dt * 5);
        sound.position += (_home(index) - sound.position) * pull;
        sound.velocity = sound.velocity * 0.9;
        if ((sound.position - _home(index)).distance < 1.5) {
          sound.position = _home(index);
        }
      }
      sound.swell += (1 - sound.swell) * math.min(1.0, dt * 10);
    }
    final clips = _clips;
    for (var a = 0; a < _sounds.length; a++) {
      for (var b = a + 1; b < _sounds.length; b++) {
        if (_pulls.containsKey(a) || _pulls.containsKey(b)) continue;
        _collide(a, b, clips);
      }
    }
  }

  void _collide(int a, int b, List<ClipAsset> clips) {
    final p = _sounds[a], q = _sounds[b];
    final apart = q.position - p.position;
    final distance = apart.distance;
    if (distance >= _radius * 2 || distance == 0) return;
    final normal = apart / distance;
    final overlap = (_radius * 2 - distance) / 2;
    p.position -= normal * overlap;
    q.position += normal * overlap;
    final closing =
        (p.velocity.dx - q.velocity.dx) * normal.dx +
        (p.velocity.dy - q.velocity.dy) * normal.dy;
    if (closing <= 0) return;
    final impulse = normal * (closing * 0.95);
    p.velocity -= impulse;
    q.velocity += impulse;
    if (closing < 50) return;
    // The one sent moving faster is the one that was hit.
    final struck = q.velocity.distance >= p.velocity.distance ? b : a;
    final semitones = ((closing - 260) / 85).round().clamp(-5, 12);
    _hit(struck, clips[struck], semitones);
    if (closing > 500) {
      // A beat of stillness sells a hard hit; the shake follows it.
      _frozenUntil = _clock + 0.05;
      if (!_calm) _shake = 1;
    }
  }

  void _hit(int index, ClipAsset clip, int semitones) {
    final sound = _sounds[index];
    final color = AppTokens.soundColor(index);
    widget.onPlay(clip, semitones);
    sound.swell = 1.35;
    _boost = math.min(1.4, _boost + 0.4 + semitones / 20);
    _pops.add(
      _Pop(
        sound.position - const Offset(0, _radius + 10),
        semitones > 0 ? '+$semitones' : '$semitones',
        color,
      ),
    );
    if (_calm) return;
    for (var n = 0; n < 9; n++) {
      final angle = n / 9 * math.pi * 2 + _random.nextDouble() * 0.4;
      final speed = 120 + _random.nextDouble() * 120;
      _sparks.add(
        _Spark(
          sound.position,
          Offset(math.cos(angle), math.sin(angle)) * speed,
          color,
        ),
      );
    }
  }

  void _grab(int index) {
    _sounds[index].velocity = Offset.zero;
    setState(() => _pulls[index] = _Pull(_sounds[index].position));
  }

  void _drag(int index, Offset delta) {
    final pull = _pulls[index];
    if (pull == null) return;
    var by = pull.by + delta;
    if (by.distance > _maxPull) by = by / by.distance * _maxPull;
    setState(() => pull.by = by);
  }

  void _release(int index) {
    final pull = _pulls.remove(index);
    if (pull == null) return;
    _sounds[index].position = pull.from + pull.by;
    if (pull.by.distance >= 14) {
      _sounds[index].velocity = -pull.by * (_launch / _maxPull);
    }
    _wake();
    setState(() {});
  }

  void _tap(int index) {
    if (_ticker.isActive && _moving(index)) return;
    widget.onPlay(_clips[index], 0);
    setState(() => _taps[index] = (_taps[index] ?? 0) + 1);
  }

  /// Where the pulled sound would go if let go now.
  List<Offset> _aim() => [
    for (final pull in _pulls.values)
      if (pull.by.distance >= 14)
        for (var n = 1; n <= 9; n++) pull.from + pull.by - pull.by * (n * 0.45),
  ];

  double _barHeight(int index) {
    if (_calm) return 20;
    final beat = widget.beat;
    final sway =
        math.sin(beat * 0.9 + index * 1.7) * math.cos(beat * 0.37 + index);
    final jump = 1 + _boost * (0.6 + 0.4 * math.sin(index * 2.1 + _clock * 11));
    return math.min(_barBox, (10 + 30 * sway.abs()) * jump);
  }

  @override
  Widget build(BuildContext context) {
    final clips = _clips;
    final calm = _calm;
    return LayoutBuilder(
      builder: (context, constraints) {
        _size = constraints.biggest;
        while (_sounds.length < clips.length) {
          _sounds.add(_Sound());
        }
        if (_sounds.length > clips.length) _sounds.length = clips.length;
        final playing = _playing;
        if (!_ticker.isActive && _pulls.isEmpty) {
          for (var index = 0; index < _sounds.length; index++) {
            _sounds[index].position = _home(index);
          }
        }
        final hopping = clips.isEmpty || calm || playing
            ? -1
            : widget.beat % (clips.length + 2);
        final shake = calm || _shake == 0
            ? Offset.zero
            : Offset(
                math.sin(_clock * 90) * 3 * _shake,
                math.cos(_clock * 70) * 2 * _shake,
              );
        final barsTop = _top + _rowBox + _space;
        return Transform.translate(
          offset: shake,
          child: Stack(
            clipBehavior: Clip.none,
            children: [
              Positioned(
                left: 0,
                right: 0,
                top: barsTop,
                height: _barBox,
                child: Row(
                  mainAxisAlignment: MainAxisAlignment.center,
                  crossAxisAlignment: CrossAxisAlignment.end,
                  children: [
                    for (var i = 0; i < _bars; i++)
                      Padding(
                        padding: const EdgeInsets.symmetric(horizontal: 2),
                        child: AnimatedContainer(
                          duration: Duration(
                            milliseconds: _ticker.isActive ? 60 : 240,
                          ),
                          curve: Curves.easeInOut,
                          width: 4,
                          height: _barHeight(i),
                          decoration: BoxDecoration(
                            color: AppTokens.soundColor(
                              clips.isEmpty ? 0 : i % clips.length,
                            ),
                            borderRadius: BorderRadius.circular(3),
                          ),
                        ),
                      ),
                  ],
                ),
              ),
              Positioned(
                left: 0,
                right: 0,
                top: barsTop + _barBox + _space,
                child: widget.footer,
              ),
              Positioned.fill(
                child: IgnorePointer(
                  child: CustomPaint(
                    painter: _SlingPainter(
                      bands: [
                        for (final pull in _pulls.values)
                          if (pull.by.distance >= 14)
                            (pull.from, pull.from + pull.by),
                      ],
                      aim: _aim(),
                      homes: playing
                          ? [for (var i = 0; i < clips.length; i++) _home(i)]
                          : const [],
                      sparks: _sparks,
                    ),
                  ),
                ),
              ),
              for (var index = 0; index < clips.length; index++)
                _sound(index, clips[index], index == hopping),
              for (final pop in _pops)
                Positioned(
                  left: pop.position.dx - 30,
                  top: pop.position.dy - 12,
                  width: 60,
                  child: IgnorePointer(
                    child: Opacity(
                      opacity: (1 - pop.age / 0.8).clamp(0.0, 1.0),
                      child: Text(
                        pop.text,
                        textAlign: TextAlign.center,
                        style: TextStyle(
                          color: pop.color,
                          fontSize: 18,
                          fontWeight: FontWeight.w800,
                        ),
                      ),
                    ),
                  ),
                ),
            ],
          ),
        );
      },
    );
  }

  Widget _sound(int index, ClipAsset clip, bool hop) {
    final sound = _sounds[index];
    final pull = _pulls[index];
    final position = pull == null ? sound.position : pull.from + pull.by;
    final motion = pull == null ? sound.velocity : pull.by * 12;
    // Stretched along the way it moves and thinned across it, so it keeps its size.
    final stretch = (motion.distance / _launch).clamp(0.0, 1.0) * 0.25;
    final angle = math.atan2(motion.dy, motion.dx);
    final matrix = Matrix4.rotationZ(angle)
      ..scaleByDouble(
        (1 + stretch) * sound.swell,
        (1 - stretch * 0.6) * sound.swell,
        1,
        1,
      )
      ..rotateZ(-angle);
    final taps = _taps[index] ?? 0;
    return Positioned(
      left: position.dx - _radius,
      top: position.dy - _radius,
      child: Semantics(
        button: true,
        excludeSemantics: true,
        label: '${clip.label}を鳴らす',
        onTap: () => _tap(index),
        child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTap: () => _tap(index),
          onPanStart: (_) => _grab(index),
          onPanUpdate: (details) => _drag(index, details.delta),
          onPanEnd: (_) => _release(index),
          onPanCancel: () => _release(index),
          child: AnimatedSlide(
            // a hop up out of the row, and a bounce back into it
            offset: hop ? const Offset(0, -0.45) : Offset.zero,
            duration: const Duration(milliseconds: 220),
            curve: hop ? Curves.easeOut : Curves.bounceOut,
            child: AnimatedScale(
              scale: hop ? 1.08 : 1,
              duration: const Duration(milliseconds: 220),
              child: TweenAnimationBuilder<double>(
                key: ValueKey(taps),
                tween: Tween(begin: taps == 0 ? 1 : 1.3, end: 1),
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
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

final class _SoundChip extends StatelessWidget {
  const _SoundChip({
    required this.image,
    required this.color,
    required this.number,
  });

  final Uint8List? image;
  final Color color;
  final int number;

  @override
  Widget build(BuildContext context) => SizedBox.square(
    dimension: 44,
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
    required this.homes,
    required List<_Spark> sparks,
  }) : _sparks = [
         for (final spark in sparks)
           (spark.position, spark.color, spark.life.clamp(0.0, 1.0)),
       ];

  final List<(Offset, Offset)> bands;
  final List<Offset> aim;

  /// The row's empty places while its sounds are away.
  final List<Offset> homes;
  final List<(Offset, Color, double)> _sparks;

  @override
  void paint(Canvas canvas, Size size) {
    final place = Paint()..color = AppTokens.ink.withValues(alpha: 0.05);
    for (final home in homes) {
      canvas.drawRRect(
        RRect.fromRectAndRadius(
          Rect.fromCenter(center: home, width: 44, height: 44),
          const Radius.circular(12),
        ),
        place,
      );
    }
    final band = Paint()
      ..color = AppTokens.ink.withValues(alpha: 0.55)
      ..strokeWidth = 3
      ..strokeCap = StrokeCap.round;
    for (final (from, held) in bands) {
      canvas.drawLine(from + const Offset(-16, 0), held, band);
      canvas.drawLine(from + const Offset(16, 0), held, band);
    }
    final dot = Paint()..color = AppTokens.ink.withValues(alpha: 0.28);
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
