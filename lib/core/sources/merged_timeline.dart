import '../../models.dart';

/// One photo or video in the combined view, with every source that has it.
class MergedItem {
  const MergedItem({required this.file, required this.sources});

  /// The copy shown; the first source that listed it wins.
  final CloudFile file;

  /// The sources (account keys) that have this item, in the order they were
  /// given.
  final List<String> sources;
}

/// Combines items from several sources into one newest-first list.
///
/// Each source's list must already be newest-first. Items that
/// [duplicateKey] maps to the same key are shown once, with every source that
/// has them listed. A null key means the item is never merged with another.
List<MergedItem> mergeSources(
  Map<String, List<CloudFile>> bySource, {
  String? Function(CloudFile file)? duplicateKey,
}) {
  final cursors = {for (final source in bySource.keys) source: 0};
  final result = <MergedItem>[];
  final byKey = <String, MergedItem>{};
  final sourceLists = bySource.entries.toList();

  while (true) {
    String? best;
    DateTime? bestDate;
    for (final entry in sourceLists) {
      final index = cursors[entry.key]!;
      if (index >= entry.value.length) continue;
      final date = entry.value[index].timelineDate;
      if (best == null || _isNewer(date, bestDate)) {
        best = entry.key;
        bestDate = date;
      }
    }
    if (best == null) break;

    final index = cursors[best]!;
    cursors[best] = index + 1;
    final file = bySource[best]![index];
    final key = duplicateKey?.call(file);
    if (key != null && byKey.containsKey(key)) {
      final existing = byKey[key]!;
      if (!existing.sources.contains(best)) {
        existing.sources.add(best);
      }
      continue;
    }
    final item = MergedItem(file: file, sources: [best]);
    if (key != null) byKey[key] = item;
    result.add(item);
  }
  return result;
}

/// Whether [date] is newer than [other]. An unknown date sorts last.
bool _isNewer(DateTime? date, DateTime? other) {
  if (date == null) return false;
  if (other == null) return true;
  return date.isAfter(other);
}
