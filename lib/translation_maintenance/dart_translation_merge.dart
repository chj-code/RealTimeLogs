import 'dart_translation_collaboration.dart';

/// Build a review against current disk and local drafts; never mutates either side.
List<Map<String, dynamic>> translationMergeRows(
  Map changes,
  Map disk,
  Map drafts,
) {
  return [
    for (final change in changes.entries)
      _row('${change.key}', change.value as Map, disk, drafts),
  ];
}

Map<String, dynamic> _row(String key, Map incoming, Map disk, Map drafts) {
  final now = disk[key] as Map?;
  final baseEntry = incoming['base'] as Map;
  final local =
      drafts[key]?['values'] ?? (now == null ? null : translationValues(now));
  final base = translationValues(baseEntry);
  final structuralConflict =
      now == null ||
      now['source']?['file'] != baseEntry['source']?['file'] ||
      now['mode'] != baseEntry['mode'] ||
      !translationEqual(now['parameterNames'], baseEntry['parameterNames']);
  final conflict =
      structuralConflict ||
      (!translationEqual(base, local) &&
          !translationEqual(incoming['values'], local));
  return {
    'key': key,
    'base': base,
    'current': local,
    'incoming': incoming['values'],
    'conflict': conflict,
    'missing': now == null,
  };
}
