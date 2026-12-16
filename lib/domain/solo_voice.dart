part of 'mad_arranger.dart';

/// One recording supplies both the words and the band. All distances are
/// samples on the original media timeline, including a user-selected trim.
extension _SoloVoice on _MadBuilder {
  bool canSingSolo(MelodyTemplate song) =>
      (song == MelodyTemplate.fate || song == MelodyTemplate.voicePop) &&
      // A clear vowel can dominate the purity estimate even in a sentence.
      // Multiple pitched runs in the speech register distinguish it from a tone.
      (lead.speech ||
          (lead.syllables.length >= 4 &&
              lead.voicedRuns.length >= 3 &&
              lead.medianMidi < 82)) &&
      lead.clip.voicedRuns.isNotEmpty &&
      lead.voicedSeconds >= .32 &&
      lead.whole.length >= _beat;

  // Prefer a real pause, otherwise the nearest measured dip in loudness.
  // Leave at least a fifth of the phrase on either side of the cut.
  (_Span, _Span) _split(_Span line, double fraction) {
    final target = line.start + (fraction * line.length).round();
    var left = target, right = target;
    var best = double.infinity;
    for (final (i, s) in lead.syllables.indexed.skip(1)) {
      final end = math.min(s.start, lead.syllables[i - 1].end);
      if (end < line.start + line.length ~/ 5 ||
          s.start > line.end - line.length ~/ 5) {
        continue;
      }
      final cost = (s.start - target).abs() - 2 * (s.start - end);
      if (cost < best) {
        left = end;
        right = s.start;
        best = cost.toDouble();
      }
    }
    return (
      _Span(line.start, left - line.start),
      _Span(right, line.end - right),
    );
  }

  // A long take advances to the next phrase rather than always playing the
  // first bar. Split only at measured boundaries when one is available.
  List<_Span> _lines() {
    final lines = <_Span>[];
    final whole = lead.whole;
    var start = whole.start;
    while (whole.end - start > _bar) {
      final limit = start + _bar;
      final end =
          lead.syllables
              .where((s) => s.end >= start + _beat * 2 && s.end <= limit)
              .lastOrNull
              ?.end ??
          limit;
      lines.add(_Span(start, end - start));
      start =
          lead.syllables.where((s) => s.end > end).firstOrNull?.start ?? end;
      start = math.max(start, end);
    }
    if (whole.end - start >= _beat ~/ 2) {
      lines.add(_Span(start, whole.end - start));
    }
    return lines;
  }

  void buildSolo(MelodyTemplate song) {
    final lines = _lines();
    final fate = song == MelodyTemplate.fate;
    final shift = lead.medianMidi.round().clamp(40, 80) - (fate ? 65 : 61);
    for (var bar = 0; bar < total ~/ _bar; bar++) {
      final i = bar % 8;
      final at = bar * _bar;
      final index = fate ? bar ~/ 2 : math.max(0, bar - 1);
      final line = lines[index % lines.length];
      final notes = scoreNotes.first.where((n) => n[0] ~/ 1920 == i).toList();
      if (fate) {
        _fifth(at, i, line, notes, shift);
      } else {
        _pop(at, i, line, notes, shift);
      }
      if (bar == 0 && !fate) continue;
      final root = scoreNotes[1].firstWhere((n) => n[0] ~/ 1920 == i)[2];
      _band(
        at,
        root + shift,
        sparse: fate && (i < 2 || i == 6),
        full: i == 4 || i == 5 || bar >= 8,
      );
    }
    for (var start = 0; start < total ~/ _bar; start += 8) {
      sections.addAll([
        SongSection(fromBar: start, toBar: start + 2, energy: 'calm'),
        SongSection(fromBar: start + 2, toBar: start + 4, energy: 'mid'),
        SongSection(fromBar: start + 4, toBar: start + 6, energy: 'high'),
        SongSection(fromBar: start + 6, toBar: start + 7, energy: 'mid'),
        SongSection(fromBar: start + 7, toBar: start + 8, energy: 'high'),
      ]);
    }
  }

  void _fifth(int at, int bar, _Span line, List<List<int>> notes, int shift) {
    final (head, tail) = _split(line, .55);
    final high = (notes.first[2] + shift).toDouble();
    final low = (notes.last[2] + shift).toDouble();
    if (bar == 2 || bar == 6) {
      phrase(lead, at, line, limit: _bar / _sampleRate);
    } else if (bar == 3) {
      _legato(at, line, [0, tail.start - line.start], [high, low]);
    } else {
      final reply = bar.isOdd;
      final call = reply ? tail : head;
      final attack = bar == 4 && seed.isEven ? _split(head, .65).$2 : call;
      for (final (i, n) in notes.take(3).indexed) {
        final t = at + (n[0] % 1920) * _beat ~/ 480;
        final count = math.min(7488, attack.length);
        // The opening consonant stays dry. Later answers are more pitched.
        final dry = bar < 2 && at < 8 * _bar;
        add(
          lead,
          t,
          count,
          attack.start,
          role: 'chop',
          gain: .70 + .08 * i,
          note: dry ? null : high,
          stretch: dry ? null : 1,
          refMidi: dry ? null : lead.medianMidi,
          fadeOut: 1152,
        );
      }
      final landing = at + 2 * _beat;
      if (bar == 0 && call.length <= 2 * _beat + 3600) {
        // Allow a pickup after the third short hit, so even a one-second
        // introductory line can keep its exact spoken timing.
        final pickup = math.max(0, call.length - 2 * _beat);
        phrase(lead, landing - pickup, call);
      } else {
        _hold(landing, call, low);
      }
    }
    // Let the four-note motif remain audible under the unpitched words.
    for (final (i, n) in notes.indexed) {
      final t = at + (n[0] % 1920) * _beat ~/ 480;
      _pluck(t, i == 3 ? 19200 : 6900, n[2] + shift - 12, .29);
    }
  }

  void _hold(int at, _Span part, double note) {
    const slot = 2 * _beat - 960;
    final end = part.end;
    // Stretch the last voiced portion. The attack and trailing breath keep
    // their original pace, with short overlaps at the two joins.
    final run = lead.voicedRuns
        .where(
          (r) => math.min(r.end, end) - math.max(r.start, part.start) >= 4320,
        )
        .lastOrNull;
    if (part.length >= slot || run == null) {
      final length = math.min(slot, part.length);
      add(
        lead,
        at,
        length,
        part.start,
        role: 'melody',
        gain: .96,
        note: note,
        stretch: part.length / length,
        refMidi: lead.medianMidi,
      );
      return;
    }
    final b = math.min(run.end, end);
    final a = math.max(math.max(run.start, part.start), b - 6240);
    final head = a - part.start, tail = end - b;
    final overlap = math.min(480, math.min(head ~/ 3, (b - a) ~/ 4));
    final out = math.min(480, tail ~/ 3);
    if (head > 0) {
      add(
        lead,
        at,
        head + overlap,
        part.start,
        role: 'melody',
        gain: .96,
        note: note,
        stretch: 1,
        refMidi: lead.medianMidi,
        fadeOut: overlap,
      );
    }
    final held = math.min(slot - head - tail, (b - a) * 8);
    add(
      lead,
      at + head,
      held,
      a,
      role: 'melody',
      gain: .84,
      note: note,
      stretch: (b - a) / held,
      refMidi: lead.medianMidi,
      fadeIn: head == 0 ? 144 : overlap,
      fadeOut: tail == 0 ? 1200 : out,
    );
    if (tail > 0) {
      add(
        lead,
        at + head + held - out,
        tail + out,
        b - out,
        role: 'phrase',
        gain: .58,
        fadeIn: out,
      );
    }
  }

  void _pop(int at, int bar, _Span line, List<List<int>> notes, int shift) {
    final (head, tail) = _split(line, .60);
    if (at == 0) {
      phrase(lead, at, line, limit: _bar / _sampleRate);
    } else if (bar == 3 || bar == 6) {
      // Repetition belongs to the replies, never inside the main lyric.
      final answer = bar == 3 ? _split(head, .60).$2 : tail;
      final step = bar == 3 ? _beat : _beat * 3 ~/ 2;
      for (var i = 0; i < 2; i++) {
        add(
          lead,
          at + i * step,
          math.min(step - 480, answer.length),
          answer.start,
          role: 'echo',
          gain: .89 - i * .15,
          fadeOut: 960,
        );
      }
      if (bar == 3) {
        add(
          lead,
          at + 2 * _beat,
          math.min(tail.length, _beat * 3 ~/ 2),
          tail.start,
          role: 'phrase',
          gain: .96,
        );
      }
      final hits = bar == 3 || (seed + at ~/ (8 * _bar)).isEven ? 2 : 3;
      stutterHead(
        lead,
        at + _bar - hits * _sixteenth,
        bar == 3 ? tail : head,
        times: hits,
        gain: .68,
      );
    } else {
      final ticks = notes.last[0] % 1920 + notes.last[1];
      _legato(
        at,
        line,
        [for (final n in notes) (n[0] % 1920) * line.length ~/ ticks],
        [for (final n in notes) (n[2] + shift).toDouble()],
      );
      final space = _bar - line.length - 1200;
      if (space >= 5760) {
        final count = math.min(space, tail.length);
        add(
          lead,
          at + line.length + 1200,
          count,
          tail.end - count,
          role: 'echo',
          gain: .25,
          fadeIn: 480,
          fadeOut: 1800,
        );
      }
    }
  }

  // A single continuous source read. Small intermediate pitch steps soften
  // the MAD renderer's hard note transitions without retriggering the voice.
  void _legato(int at, _Span line, List<int> offsets, List<double> pitches) {
    final steps = <PitchStep>[];
    for (final (i, start) in offsets.indexed) {
      final end = i + 1 == offsets.length ? line.length : offsets[i + 1];
      final ramp = i == 0 ? 0 : math.min(1440, (end - start) ~/ 2);
      for (var j = 0; j < 3 && ramp > 0; j++) {
        steps.add(
          PitchStep(
            offsetSamples: start + ramp * j ~/ 3,
            durationSamples: ramp * (j + 1) ~/ 3 - ramp * j ~/ 3,
            midiNote:
                pitches[i - 1] + (pitches[i] - pitches[i - 1]) * (j + 1) / 4,
          ),
        );
      }
      steps.add(
        PitchStep(
          offsetSamples: start + ramp,
          durationSamples: end - start - ramp,
          midiNote: pitches[i],
        ),
      );
    }
    add(
      lead,
      at,
      line.length,
      line.start,
      role: 'melody',
      gain: .98,
      note: pitches.first,
      pitchSteps: steps,
    );
  }

  // Keep each bass sample inside one vowel. A long voiced run can contain
  // several different syllables and sound like a second, slowed-down lyric.
  _Span get _vowel {
    for (final s in lead.syllables) {
      if (s.midi == null) continue;
      for (final r in lead.voicedRuns) {
        final start = math.max(r.start, s.start);
        final end = math.min(r.end, s.end);
        if (end - start >= 7200) {
          return _Span(start, end - start, s.midi);
        }
      }
    }
    return lead.body;
  }

  // Pitch the recorded vowel down by playback rate for a soft bass,
  // without repeatedly stretching speech grains across several octaves.
  void _pluck(int at, int length, int midi, double gain) {
    final body = _vowel;
    final centre = body.start + body.length ~/ 2;
    final ref = body.midi ?? lead.medianMidi;
    final pitch = _MadBuilder._into(midi.toDouble(), ref - 24, ref);
    final rate = math.pow(2, (pitch - ref) / 12).toDouble();
    final count = math.min(
      length,
      (math.min(4800, body.length - 2) / rate).floor(),
    );
    add(
      lead,
      at,
      count,
      centre - (count * rate / 2).round(),
      role: 'bass',
      rate: rate,
      gain: gain,
      fadeIn: 432,
      fadeOut: count ~/ 4,
    );
  }

  void _band(int at, int root, {required bool sparse, required bool full}) {
    final noise = lead.syllables.where((s) => s.midi == null).firstOrNull;
    final vowel = _vowel;
    final gaps = lead.voicedRuns.indexed
        .skip(1)
        .where(
          (pair) =>
              pair.$2.start - lead.voicedRuns[pair.$1 - 1].end >= 2160 &&
              pair.$2.start - lead.voicedRuns[pair.$1 - 1].end <= 6480,
        );
    final gap = gaps.firstOrNull;
    final hiss = gap == null ? noise?.start : lead.voicedRuns[gap.$1 - 1].end;
    for (var i = 0; i < 4; i++) {
      final t = at + i * _beat;
      if (sparse && i != 2) continue;
      add(
        lead,
        t,
        9600,
        vowel.start + vowel.length ~/ 2 - 1680,
        role: 'kick',
        gain: .77,
        rate: .48,
        glide: -23,
        fadeIn: 48,
      );
      if (sparse) continue;
      _pluck(t + _beat * 2 ~/ 5, 12960, root + (i == 3 ? 7 : 0), .30);
      if (i.isOdd) {
        add(
          lead,
          t,
          4800,
          hiss ?? lead.attacks.first,
          role: 'snare',
          gain: .19,
          fadeOut: 1200,
        );
      }
      if (full || hiss != null) {
        add(
          lead,
          t + _beat ~/ 2,
          2160,
          hiss ?? lead.attacks.first,
          role: 'hat',
          rate: 1.45,
          gain: .085,
          fadeOut: 540,
        );
      }
    }
  }
}
