import 'dart:math' as math;
import 'dart:typed_data';

/// The rate of the sound [renderScore] and [renderTone] make.
const synthSampleRate = 24000;

/// A song plays its eight bars in fifteen seconds: 128 beats a minute.
const synthBpm = 128.0;

/// A plain electronic rendering of a score (`[melody, bass, chords]`, notes
/// as `[start tick, duration tick, pitch]` at 480 ticks a beat), to hear a
/// song while it is being made: no recorded sounds, only the notes.
Int16List renderScore(List<List<List<int>>> score, {double bpm = synthBpm}) {
  final secondsPerTick = 60 / bpm / 480;
  var end = 0;
  for (final lane in score) {
    for (final note in lane) {
      end = math.max(end, note[0] + note[1]);
    }
  }
  final mix = Float32List(
    (end * secondsPerTick * synthSampleRate).ceil() + synthSampleRate ~/ 4,
  );
  for (final (index, lane) in score.indexed) {
    final voice = _voices[math.min(index, _voices.length - 1)];
    for (final note in lane) {
      _add(
        mix,
        start: note[0] * secondsPerTick,
        seconds: note[1] * secondsPerTick * voice.held,
        pitch: note[2],
        voice: voice,
      );
    }
  }
  return _pcm(mix);
}

/// One short note of a part (0 melody, 1 bass, 2 chords), for a tap.
Int16List renderTone(int pitch, {int part = 0}) {
  final voice = _voices[part.clamp(0, _voices.length - 1)];
  final mix = Float32List(synthSampleRate * 3 ~/ 10);
  _add(mix, start: 0, seconds: .25, pitch: pitch, voice: voice);
  return _pcm(mix);
}

final class _Voice {
  const _Voice({
    required this.triangle,
    required this.volume,
    required this.held,
  });

  final bool triangle;
  final double volume;

  /// The share of its written length a note sounds for.
  final double held;
}

const _voices = [
  _Voice(triangle: true, volume: .25, held: .95),
  _Voice(triangle: true, volume: .3, held: .9),
  _Voice(triangle: false, volume: .07, held: .85),
];

void _add(
  Float32List mix, {
  required double start,
  required double seconds,
  required int pitch,
  required _Voice voice,
}) {
  final first = (start * synthSampleRate).round();
  final count = math.min(
    (seconds * synthSampleRate).round(),
    mix.length - first,
  );
  if (count <= 0) return;
  final frequency = 440 * math.pow(2, (pitch - 69) / 12);
  final step = frequency / synthSampleRate;
  // a quick rise, then a fall to a thousandth over the note
  final attack = synthSampleRate ~/ 100;
  final fall = math.log(.001) / count;
  var phase = 0.0;
  for (var i = 0; i < count; i++) {
    final wave = voice.triangle
        ? 1 - 4 * (phase - .5).abs()
        : math.sin(2 * math.pi * phase);
    final envelope = (i < attack ? i / attack : 1) * math.exp(fall * i);
    mix[first + i] += wave * voice.volume * envelope;
    phase += step;
    if (phase >= 1) phase -= 1;
  }
}

Int16List _pcm(Float32List mix) {
  final out = Int16List(mix.length);
  for (var i = 0; i < mix.length; i++) {
    // a soft limit, so chords piled up do not clip harshly
    final x = mix[i], a = x.abs();
    final y = a <= .7 ? a : .7 + .3 * (1 - math.exp(-(a - .7) / .3));
    out[i] = (x.sign * y * 32767).round();
  }
  return out;
}
