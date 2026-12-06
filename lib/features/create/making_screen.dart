import 'dart:async';
import 'dart:typed_data';

import 'package:flutter/material.dart';

import '../../design/tokens.dart';
import '../../domain/clip_asset.dart';
import '../../media/sound_shooter.dart';
import 'sound_slingshot.dart';

/// Shown while the first preview of a song renders: the collected sounds
/// hop one after another, their colours bounce as a little equaliser, and a
/// line of text says what is happening. A touched sound can be thrown into
/// the others to play them ([SoundSlingshot]).
///
/// Driven by a periodic timer plus implicit animations (not a repeating
/// controller), so tests can still settle while a render is pending; the
/// toy's own ticker runs only while something flies.
final class MakingScreen extends StatefulWidget {
  const MakingScreen({
    required this.clips,
    required this.thumbnails,
    required this.seconds,
    this.onCancel,
    this.progress,
    this.stage,
    this.sounds,
    super.key,
  });

  final List<ClipAsset> clips;
  final Map<String, Uint8List> thumbnails;
  final int seconds;
  final double? progress;
  final String? stage;

  /// Plays the thrown sounds; silent without one.
  final SoundShooter? sounds;

  /// Stops making and goes back; shown as × at the top left.
  final VoidCallback? onCancel;

  @override
  State<MakingScreen> createState() => _MakingScreenState();
}

class _MakingScreenState extends State<MakingScreen> {
  static const _tick = Duration(milliseconds: 240);

  Timer? _timer;
  var _step = 0;

  @override
  void initState() {
    super.initState();
    for (final clip in widget.clips.take(6)) {
      unawaited(widget.sounds?.prepare(clip));
    }
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (MediaQuery.disableAnimationsOf(context)) {
      _timer?.cancel();
      _timer = null;
    } else {
      _timer ??= Timer.periodic(_tick, (_) {
        if (mounted) setState(() => _step++);
      });
    }
  }

  @override
  void dispose() {
    _timer?.cancel();
    unawaited(widget.sounds?.stop());
    super.dispose();
  }

  double? get _progress => widget.progress;

  @override
  Widget build(BuildContext context) {
    final line = switch (widget.stage) {
      'audio' => '声と音程を整えています',
      'video' => '映像を組み立てています',
      'finalizing' => '動画を書き出しています',
      'validating' => 'できあがりを確認しています',
      'waitingForeground' => 'アプリに戻ると作成を再開します',
      _ => '音を調べています',
    };
    return Scaffold(
      body: SafeArea(
        child: Padding(
          padding: const EdgeInsets.fromLTRB(20, 16, 20, 28),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Row(
                children: [
                  if (widget.onCancel != null) ...[
                    IconButton(
                      onPressed: widget.onCancel,
                      tooltip: 'やめる',
                      style: IconButton.styleFrom(
                        backgroundColor: AppTokens.tile,
                        foregroundColor: AppTokens.ink,
                      ),
                      icon: const Icon(Icons.close_rounded),
                    ),
                    const SizedBox(width: 10),
                  ],
                  const Text(
                    '曲をつくっています',
                    style: TextStyle(
                      fontSize: 17,
                      fontWeight: FontWeight.w800,
                      color: AppTokens.ink,
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 4),
              Text(
                '${widget.seconds}秒 · ${widget.clips.length}つの音',
                style: const TextStyle(fontSize: 12, color: AppTokens.mutedInk),
              ),
              const SizedBox(height: 18),
              Expanded(
                child: Container(
                  padding: const EdgeInsets.all(12),
                  decoration: BoxDecoration(
                    color: AppTokens.tile,
                    borderRadius: BorderRadius.circular(AppTokens.tileRadius),
                  ),
                  child: SoundSlingshot(
                    clips: widget.clips,
                    thumbnails: widget.thumbnails,
                    beat: _step,
                    onPlay: (clip, semitones) =>
                        unawaited(widget.sounds?.play(clip, semitones)),
                    footer: Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        SizedBox(
                          height: 26,
                          child: AnimatedSwitcher(
                            duration: const Duration(milliseconds: 320),
                            transitionBuilder: (child, animation) =>
                                FadeTransition(
                                  opacity: animation,
                                  child: SlideTransition(
                                    position: Tween(
                                      begin: const Offset(0, 0.6),
                                      end: Offset.zero,
                                    ).animate(animation),
                                    child: child,
                                  ),
                                ),
                            child: Text(
                              line,
                              key: ValueKey(line),
                              style: const TextStyle(
                                fontSize: 15,
                                fontWeight: FontWeight.w800,
                                letterSpacing: 1,
                                color: AppTokens.ink,
                              ),
                            ),
                          ),
                        ),
                        const SizedBox(height: 18),
                        SizedBox(
                          width: 200,
                          child: ClipRRect(
                            borderRadius: BorderRadius.circular(6),
                            child: LinearProgressIndicator(
                              value: _progress,
                              minHeight: 6,
                              color: AppTokens.ink,
                              backgroundColor: AppTokens.hairline,
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              ),
              const SizedBox(height: 14),
              const Text(
                'アプリを離れても作成を続けます\n長く離れた場合は、戻ると作成を再開します',
                textAlign: TextAlign.center,
                style: TextStyle(fontSize: 12, color: AppTokens.mutedInk),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
