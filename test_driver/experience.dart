import 'dart:io';
import 'package:flutter_driver/flutter_driver.dart';

Future<void> main() async {
  final driver = await FlutterDriver.connect();
  const limit = Duration(seconds: 20);
  Future<void> tap(SerializableFinder target) async {
    stdout.writeln('Tap $target');
    await driver.tap(target, timeout: limit);
  }

  Future<void> check(String key, String expected) async {
    final actual = await driver.requestData(key, timeout: limit);
    if (actual != expected) {
      throw StateError('Expected $key $expected, got $actual');
    }
  }

  Future<void> capture(String name) async {
    final path = Platform.environment['NCLOUD_SCREENSHOTS'];
    if (path == null) return;
    await Directory(path).create(recursive: true);
    await File('$path/$name.png').writeAsBytes(await driver.screenshot());
  }

  try {
    await driver.waitFor(find.byValueKey('navigate-timeline'), timeout: limit);
    await check('destination', 'timeline');
    await capture('photos');
    await tap(find.byValueKey('backup-status'));
    await tap(find.text('View activity'));
    await driver.waitFor(find.text('Open in Drive'), timeout: limit);
    await capture('backup');
    await tap(find.byType('BackButton'));
    await tap(find.byValueKey('navigate-albums'));
    await check('destination', 'albums');
    await tap(find.byValueKey('View all Albums'));
    await capture('albums');
    await tap(find.byValueKey('library-back'));
    await tap(find.byValueKey('navigate-drive'));
    await check('destination', 'drive');
    await tap(find.byValueKey('view-options'));
    await tap(find.text('Grid view'));
    await check('grid', 'true');
    await driver.scroll(
      find.text('View options'),
      0,
      640,
      const Duration(milliseconds: 450),
      timeout: limit,
    );
    await tap(find.byValueKey('drive:Photos'));
    await driver.waitFor(find.text('All files'), timeout: limit);
    await capture('drive');
    await tap(find.text('All files'));
    await tap(find.byValueKey('settings'));
    await driver.waitFor(find.text('Reconnect'), timeout: limit);
    await capture('settings');
    await tap(find.text('Reconnect'));
    await driver.waitFor(find.text('Reconnect Nextcloud'), timeout: limit);
    await capture('reconnect');
    await tap(find.byType('BackButton'));
    await tap(find.byType('BackButton'));
    await tap(find.byValueKey('navigate-timeline'));
    await check('destination', 'timeline');
    stdout.writeln(
      'Photos → backup activity → Albums → Drive grid → folder → Settings → reconnect → Photos passed.',
    );
  } finally {
    await driver.close();
  }
}
