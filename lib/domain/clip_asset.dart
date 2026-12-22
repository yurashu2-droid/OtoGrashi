final class ClipAsset {
  const ClipAsset({
    required this.id,
    required this.relativePath,
    required this.durationUs,
    this.audioTrackStartUs = 0,
    required this.selectionStartUs,
    required this.selectionDurationUs,
    required this.width,
    required this.height,
    required this.rotation,
    required this.sha256,
    required this.label,
  });

  final String id;
  final String relativePath;
  final int durationUs;
  final int audioTrackStartUs;
  final int selectionStartUs;
  final int selectionDurationUs;
  final int width;
  final int height;
  final int rotation;
  final String sha256;
  final String label;

  /// Someone gave this sound a name; 「録った音 12/23 9:05」 and the names of
  /// files (IMG_1740) are only where it came from.
  bool get isNamed => !_automatic.hasMatch(label) && label.trim().isNotEmpty;
  static final _automatic = RegExp(r'^(録った音 \d.*|[\x00-\x7f]*)$');

  ClipAsset withLabel(String value) => ClipAsset(
    id: id,
    relativePath: relativePath,
    durationUs: durationUs,
    audioTrackStartUs: audioTrackStartUs,
    selectionStartUs: selectionStartUs,
    selectionDurationUs: selectionDurationUs,
    width: width,
    height: height,
    rotation: rotation,
    sha256: sha256,
    label: value,
  );
}
