import 'dart:io';
import 'package:flutter_driver/flutter_driver.dart';

Future<void> main() async {
  final driver = await FlutterDriver.connect();
  const limit = Duration(seconds: 25);
  Future<void> check(String action, String expected) async {
    final response = await driver.requestData(action, timeout: limit);
    if (response != expected) throw StateError('$action: $response');
  }

  try {
    for (final mode in ['start', 'copy']) {
      await check(mode, 'ready');
      await driver.runUnsynchronized(() async {
        final toggle = find.byValueKey('video-toggle');
        await driver.waitFor(toggle, timeout: limit);
        await check('playing', 'playing');
        await driver.tap(toggle, timeout: limit);
        await check('paused', 'paused');
        await driver.tap(find.byValueKey('video-volume'), timeout: limit);
        await check('muted', 'muted');
        await driver.tap(find.byValueKey('video-seek'), timeout: limit);
        await driver.tap(toggle, timeout: limit);
        await check('playing', 'playing');
        await check('seek', 'seeked');
      });
      stdout.writeln(
        '$mode: phone playback, pause, mute, seek and resume passed',
      );
    }
  } finally {
    await driver.close();
  }
}
