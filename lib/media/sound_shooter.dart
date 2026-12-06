import 'package:flutter/services.dart';

import '../domain/clip_asset.dart';
import 'platform_media_gateway.dart';

/// Plays the start of a recorded sound moved up or down by semitones, for
/// the toy on the making screen. A sound that cannot play stays silent:
/// the toy is never worth an error.
abstract interface class SoundShooter {
  /// Gets [clip] ready, so its first throw sounds with the hit.
  Future<void> prepare(ClipAsset clip);
  Future<void> play(ClipAsset clip, int semitones);
  Future<void> stop();
}

final class PlatformSoundShooter implements SoundShooter {
  const PlatformSoundShooter([
    this._channel = const MethodChannel(PlatformMediaGateway.channelName),
  ]);

  final MethodChannel _channel;

  @override
  Future<void> prepare(ClipAsset clip) => _call('soundPrepare', clip, 0);

  @override
  Future<void> play(ClipAsset clip, int semitones) =>
      _call('soundPlay', clip, semitones);

  Future<void> _call(String method, ClipAsset clip, int semitones) async {
    try {
      await _channel.invokeMethod<void>(method, <String, Object?>{
        'relativePath': clip.relativePath,
        'key':
            '${clip.id}:${clip.selectionStartUs}:${clip.selectionDurationUs}',
        'selectionStartUs': clip.selectionStartUs,
        'selectionDurationUs': clip.selectionDurationUs,
        'semitones': semitones,
      });
    } on PlatformException catch (_) {
    } on MissingPluginException catch (_) {}
  }

  @override
  Future<void> stop() async {
    try {
      await _channel.invokeMethod<void>('soundStop');
    } on PlatformException catch (_) {
    } on MissingPluginException catch (_) {}
  }
}
