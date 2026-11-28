import 'package:flutter_test/flutter_test.dart';
import 'package:ncloud/core/sources/merged_timeline.dart';
import 'package:ncloud/models.dart';

CloudFile _photo(String name, DateTime taken) => CloudFile(
  path: ['Photos', name],
  name: name,
  isDirectory: false,
  contentType: 'image/jpeg',
  taken: taken,
);

void main() {
  test('sources are merged newest first and tagged with their source', () {
    final merged = mergeSources({
      'nextcloud': [
        _photo('n1.jpg', DateTime.utc(2026, 5, 3)),
        _photo('n2.jpg', DateTime.utc(2026, 5, 1)),
      ],
      'immich': [
        _photo('i1.jpg', DateTime.utc(2026, 5, 2)),
        _photo('i2.jpg', DateTime.utc(2026, 4, 30)),
      ],
    });
    expect(
      [for (final m in merged) m.file.name],
      ['n1.jpg', 'i1.jpg', 'n2.jpg', 'i2.jpg'],
    );
    expect(
      [for (final m in merged) m.sources.single],
      ['nextcloud', 'immich', 'nextcloud', 'immich'],
    );
  });

  test('an item both sources have is shown once with both sources', () {
    final merged = mergeSources({
      'nextcloud': [_photo('beach.jpg', DateTime.utc(2026, 5, 2))],
      'immich': [_photo('beach-copy.jpg', DateTime.utc(2026, 5, 2))],
    }, duplicateKey: (file) => file.taken?.toIso8601String());
    expect(merged, hasLength(1));
    expect(merged.single.file.name, 'beach.jpg');
    expect(merged.single.sources, ['nextcloud', 'immich']);
  });

  test('items without a duplicate key are never merged', () {
    final merged = mergeSources({
      'a': [_photo('x.jpg', DateTime.utc(2026, 5, 2))],
      'b': [_photo('x.jpg', DateTime.utc(2026, 5, 2))],
    });
    expect(merged, hasLength(2));
  });

  test('an item with no date sorts after dated items', () {
    final undated = CloudFile(
      path: ['Photos', 'undated.jpg'],
      name: 'undated.jpg',
      isDirectory: false,
      contentType: 'image/jpeg',
    );
    final merged = mergeSources({
      'a': [undated],
      'b': [_photo('dated.jpg', DateTime.utc(2026, 1, 1))],
    });
    expect([for (final m in merged) m.file.name], ['dated.jpg', 'undated.jpg']);
  });

  test('a source with no items contributes nothing', () {
    final merged = mergeSources({
      'a': const [],
      'b': [_photo('only.jpg', DateTime.utc(2026, 5, 2))],
    });
    expect(merged.single.sources, ['b']);
  });
}
