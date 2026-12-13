// Seed the emulator with ncloud-playback-probe.mp4 (at least ten seconds)
// and grant library access. Exercises the OS decoder and actual device source.
import 'dart:async';

import 'package:flutter_driver/driver_extension.dart';
import 'package:material_ui/material_ui.dart';
import 'package:ncloud/app/app_controller.dart';
import 'package:ncloud/features/backup/platform/folder_access.dart';
import 'package:ncloud/features/phone/phone_choice.dart';
import 'package:ncloud/features/phone/phone_library.dart';
import 'package:ncloud/features/phone/phone_source.dart';
import 'package:ncloud/features/phone/phone_timeline.dart';
import 'package:ncloud/features/viewer/asset_viewer.dart';
import 'package:video_player/video_player.dart';

import '../test/app_test.dart' show MemoryStore;
import '../test/support/sample_library.dart';

class _Device extends NativePhoneSource {
  _Device() : super(NativeFolderAccess());
  bool staged = false;
  @override
  Future<PhoneVideo> video(String id, {bool copy = false}) =>
      super.video(id, copy: staged || copy);
}

VideoPlayerController? currentPlayer() {
  VideoPlayerController? current;
  void find(Element e) {
    if (e.widget case VideoPlayer(:final controller)) current = controller;
    e.visitChildren(find);
  }

  find(WidgetsBinding.instance.rootElement!);
  return current;
}

void main() {
  final screen = ValueNotifier<Widget>(const SizedBox());
  late _Device source;
  late PhoneTimeline phone;
  late AppController app;
  enableFlutterDriverExtension(
    handler: (message) async {
      if (message == 'start' || message == 'copy') {
        if (message == 'start') {
          source = _Device();
          phone = PhoneTimeline(
            library: PhoneLibrary(
              source: source,
              pairs: () async => [],
              marks: (_) async => [],
            ),
            source: source,
            choices: MemoryPhoneChoiceStore(),
          );
          app = AppController(
            store: MemoryStore(),
            client: SampleLibrary(),
            phoneTimeline: phone,
          );
          await phone.load();
        }
        source.staged = message == 'copy';
        final probe = phone.files
            .where(
              (f) => f.isVideo && f.name.startsWith('ncloud-playback-probe'),
            )
            .firstOrNull;
        if (probe == null) {
          throw StateError('Seed the probe video and grant access first.');
        }
        screen.value = AssetViewer(
          key: UniqueKey(),
          files: [probe],
          initialIndex: 0,
          controller: app,
        );
        // Do not let the driver bind to the previous page's player during the
        // transition from in-place playback to an exported copy.
        await WidgetsBinding.instance.endOfFrame;
        return 'ready';
      }
      final player = currentPlayer();
      if (player == null) throw StateError('No player is attached');
      if (message == 'playing') {
        final moved = Completer<void>();
        final initial = player.value.position;
        void changed() {
          if (!moved.isCompleted &&
              player.value.isPlaying &&
              player.value.position >
                  initial + const Duration(milliseconds: 300)) {
            moved.complete();
          }
        }

        player.addListener(changed);
        try {
          await moved.future.timeout(const Duration(seconds: 10));
        } finally {
          player.removeListener(changed);
        }
        return 'playing';
      }
      if (message == 'paused') {
        return player.value.isPlaying ? 'playing' : 'paused';
      }
      if (message == 'muted') {
        return player.value.volume == 0 ? 'muted' : 'audible';
      }
      if (message == 'seek') {
        return player.value.position.inSeconds >= 3 ? 'seeked' : 'not seeked';
      }
      throw ArgumentError(message);
    },
  );
  runApp(
    MaterialApp(
      home: ValueListenableBuilder<Widget>(
        valueListenable: screen,
        builder: (_, current, _) => current,
      ),
    ),
  );
}
