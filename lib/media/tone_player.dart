import 'dart:typed_data';

import 'package:flutter/services.dart';

import 'platform_media_gateway.dart';
import 'score_synth.dart';

/// Plays sound made on the phone ([renderScore], [renderTone]) while a song
/// is being written. A song and a tapped note play side by side; playing
/// either again starts it over. A sound that cannot play stays silent.
abstract interface class TonePlayer {
  Future<void> playSong(Int16List samples);
  Future<void> playNote(Int16List samples);
  Future<void> stop();
}

final class PlatformTonePlayer implements TonePlayer {
  const PlatformTonePlayer([
    this._channel = const MethodChannel(PlatformMediaGateway.channelName),
  ]);

  final MethodChannel _channel;

  @override
  Future<void> playSong(Int16List samples) => _play(samples, 0);

  @override
  Future<void> playNote(Int16List samples) => _play(samples, 1);

  Future<void> _play(Int16List samples, int layer) => _call('tonePlay', {
    'samples': samples.buffer.asUint8List(
      samples.offsetInBytes,
      samples.lengthInBytes,
    ),
    'sampleRate': synthSampleRate,
    'layer': layer,
  });

  @override
  Future<void> stop() => _call('toneStop', null);

  Future<void> _call(String method, Object? arguments) async {
    try {
      await _channel.invokeMethod<void>(method, arguments);
    } on PlatformException catch (_) {
    } on MissingPluginException catch (_) {}
  }
}
