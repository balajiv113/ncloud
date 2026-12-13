import 'dart:convert';
import 'dart:typed_data';

import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:ncloud/app/app_controller.dart';
import 'package:ncloud/app/browse_target.dart';
import 'package:ncloud/features/backup/engine/file_mark.dart';
import 'package:ncloud/features/backup/model/backup_state.dart';
import 'package:ncloud/features/backup/model/folder_pair.dart';
import 'package:ncloud/features/backup/platform/device_library.dart';
import 'package:ncloud/features/backup/platform/folder_access.dart';
import 'package:ncloud/features/phone/not_backed_up_banner.dart';
import 'package:ncloud/features/phone/phone_badge.dart';
import 'package:ncloud/features/phone/phone_choice.dart';
import 'package:ncloud/features/phone/phone_library.dart';
import 'package:ncloud/features/phone/phone_photo.dart';
import 'package:ncloud/features/phone/phone_source.dart';
import 'package:ncloud/features/phone/phone_tile.dart';
import 'package:ncloud/features/phone/phone_timeline.dart';
import 'package:ncloud/features/viewer/asset_viewer.dart';
import 'package:ncloud/models.dart';
import '../../support/sample_library.dart';
import 'package:ncloud/providers/nextcloud/nextcloud_client.dart';

import '../../app_test.dart' show MemoryStore;
import '../../nextcloud_client_test.dart' show account;

final _png = base64Decode(
  'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNkYAAAAAYAAjCB0C8AAAAASUVORK5CYII=',
);

class _Source implements PhoneSource, PhoneMediaActions {
  _Source(this.photoList);
  final List<PhonePhoto> photoList;
  final asked = <String>[];
  @override
  Future<bool> favorite(String id, bool value) async {
    asked.add('favorite:$id:$value');
    return true;
  }

  @override
  Future<bool> trash(String id) async {
    asked.add('trash:$id');
    return true;
  }

  @override
  Future<PhoneVideo> original(String id) async => throw UnimplementedError();

  @override
  Future<LibraryPermission> permission() async => LibraryPermission.granted;
  @override
  Future<LibraryPermission> request() async => LibraryPermission.granted;
  @override
  Future<List<PhonePhoto>> photos() async => photoList;
  @override
  Future<Uint8List?> thumbnail(String id, int size) async {
    asked.add('$id|$size');
    return _png;
  }

  /// What the phone gives for the photo itself, and how often it is asked.
  ImageProvider? full;
  int images = 0;

  @override
  Future<ImageProvider?> image(String id) async {
    images++;
    return full;
  }

  @override
  Future<PhoneVideo> video(String id, {bool copy = false}) async =>
      throw UnimplementedError();

  @override
  Stream<void> get changes => const Stream.empty();
}

PhonePhoto photo(String id, int day, {String album = 'Camera'}) => PhonePhoto(
  id: id,
  name: '$id.jpg',
  size: 10,
  taken: DateTime(2025, 5, day, 12),
  isVideo: false,
  album: album,
);

FolderPair get pair => FolderPair(
  id: 'p',
  account: 'a|b',
  name: 'p',
  folder: const DeviceFolder('t', 'Camera', 'camera'),
  remote: const ['Backup'],
);

PhoneTimeline overlay(PhoneSource source, Map<String, BackupState> states) =>
    PhoneTimeline(
      choices: MemoryPhoneChoiceStore(),
      source: source,
      library: PhoneLibrary(
        source: source,
        pairs: () async => [pair],
        marks: (_) async => [
          for (final e in states.entries)
            FileMark(id: e.key, name: 'x', size: 1, state: e.value),
        ],
      ),
    );

void main() {
  Widget viewer(PhoneTimeline phone) {
    final app = AppController(
      store: MemoryStore(),
      client: SampleLibrary(),
      phoneTimeline: phone,
    )..account = account;
    addTearDown(app.dispose);
    return AssetViewer(files: phone.files, initialIndex: 0, controller: app);
  }

  testWidgets(
    'View all shows only its section and Back preserves the expanded device list',
    (tester) async {
      final phone = overlay(
        _Source([photo('a', 1, album: 'Device shots')]),
        {},
      );
      await phone.load();
      final app =
          AppController(
              store: MemoryStore(),
              client: SampleLibrary(),
              phoneTimeline: phone,
            )
            ..account = account.withPhotoRoot(['Photos'])
            ..timelineIndexAvailable = false;
      await pumpSampleLibrary(tester, controller: app);
      await tester.tap(find.byTooltip('Albums'));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('View all Albums')));
      await tester.pumpAndSettle();
      expect(find.text('Device shots'), findsNothing);
      expect(find.text('Best days'), findsOneWidget);
      await tester.tap(find.byTooltip('Back'));
      await tester.pumpAndSettle();
      final more = find.byKey(const ValueKey('View all On this device'));
      await tester.ensureVisible(more);
      await tester.pumpAndSettle();
      await tester.tap(more);
      await tester.pumpAndSettle();
      expect(find.text('Best days'), findsNothing);
      expect(find.text('Device shots'), findsOneWidget);
      await tester.tap(find.text('Device shots'));
      await tester.pumpAndSettle();
      await tester.tap(find.byTooltip('Back'));
      await tester.pumpAndSettle();
      expect(find.text('Best days'), findsNothing);
      expect(find.text('Device shots'), findsOneWidget);
    },
  );
  testWidgets(
    'viewer pages from phone to cloud without showing cloud actions on a phone original',
    (tester) async {
      final phone = overlay(_Source([photo('local', 1)]), {
        'local': BackupState.waiting,
      });
      await phone.load();
      final c = AppController(
        store: MemoryStore(),
        client: SampleLibrary(),
        phoneTimeline: phone,
      )..account = account;
      addTearDown(c.dispose);
      final files = <CloudFile>[
        phone.files.single,
        sampleFiles().firstWhere((file) => file.isImage),
      ];
      await tester.pumpWidget(
        MaterialApp(
          home: AssetViewer(files: files, initialIndex: 0, controller: c),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.textContaining('Waiting to back up'), findsOneWidget);
      expect(find.byTooltip('Delete'), findsNothing);
      await tester.tap(find.byTooltip('Details'));
      await tester.pumpAndSettle();
      expect(find.text('On this phone · Camera'), findsOneWidget);
      await tester.tapAt(const Offset(10, 10));
      await tester.pumpAndSettle();
      await tester.drag(find.byType(PageView), const Offset(-640, 0));
      await tester.pumpAndSettle();
      expect(find.text(files.last.name), findsOneWidget);
      expect(find.byTooltip('Delete'), findsOneWidget);
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );

  testWidgets('a phone photo shows its thumbnail and says where it stands', (
    tester,
  ) async {
    final source = _Source([photo('a', 1)]);
    final phone = overlay(source, {'a': BackupState.failed});
    await phone.load();
    await tester.pumpWidget(
      MaterialApp(
        home: SizedBox(
          width: 120,
          height: 120,
          child: PhoneTile(
            file: phone.files.single,
            thumbnails: phone.thumbnails!,
          ),
        ),
      ),
    );
    await tester.pump();
    expect(find.byType(Image), findsOneWidget);
    expect(find.bySemanticsLabel('Could not be backed up'), findsOneWidget);
    expect(source.asked, ['a|384']);
  });

  testWidgets('each state has its own mark, and a left-out photo stands out', (
    tester,
  ) async {
    await tester.pumpWidget(
      MaterialApp(
        home: Column(
          children: [for (final state in BackupState.values) PhoneBadge(state)],
        ),
      ),
    );
    for (final state in BackupState.values) {
      expect(find.bySemanticsLabel(PhoneBadge.labelOf(state)), findsOneWidget);
    }
    expect({
      for (final s in BackupState.values) PhoneBadge.labelOf(s),
    }, hasLength(BackupState.values.length));
  });

  testWidgets(
    'the shared viewer offers device actions, respects cancellation and pages normally',
    (tester) async {
      final source = _Source([photo('a', 2), photo('b', 1)]);
      final phone = overlay(source, {'a': BackupState.waiting});
      await phone.load();
      await tester.pumpWidget(MaterialApp(home: viewer(phone)));
      await tester.pump();
      expect(find.text('a.jpg'), findsOneWidget);
      expect(find.textContaining('Waiting to back up'), findsWidgets);
      expect(find.byTooltip('Share original'), findsOneWidget);
      expect(find.byTooltip('Back up this album'), findsOneWidget);
      await tester.tap(find.byTooltip('Add favorite'));
      await tester.pumpAndSettle();
      expect(source.asked, contains('favorite:a:true'));
      expect(find.byTooltip('Remove favorite'), findsOneWidget);
      await tester.tap(find.byTooltip('Move to phone trash'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Keep'));
      await tester.pumpAndSettle();
      expect(source.asked, isNot(contains('trash:a')));
      await tester.drag(find.byType(PageView), const Offset(-700, 0));
      await tester.pumpAndSettle();
      expect(find.text('b.jpg'), findsOneWidget);
      expect(find.textContaining('Not backed up'), findsWidgets);
    },
  );

  group('the viewer shows a photo in full clarity', () {
    Future<PhoneTimeline> opened(WidgetTester tester, _Source source) async {
      final phone = overlay(source, {});
      await phone.load();
      await tester.pumpWidget(MaterialApp(home: viewer(phone)));
      await tester.pump();
      return phone;
    }

    List<Image> images(WidgetTester tester) =>
        tester.widgetList<Image>(find.byType(Image)).toList();

    testWidgets('the thumbnail first, then the photo itself over it', (
      tester,
    ) async {
      final photoItself = MemoryImage(_png);
      final source = _Source([photo('a', 1)])..full = photoItself;
      await opened(tester, source);
      expect(images(tester).map((i) => i.image.runtimeType), [MemoryImage]);
      expect(
        source.images,
        0,
        reason: 'not asked for a photo only flicked past',
      );
      await tester.pump(const Duration(milliseconds: 300));
      await tester.pump();
      final shown = images(tester);
      expect(shown.map((i) => i.image.runtimeType), [MemoryImage, ResizeImage]);
      // Drawn from the photo itself, at a size that is sharp however far it is
      // zoomed, and never larger than the phone can hold.
      final resize = shown.last.image as ResizeImage;
      expect(resize.imageProvider, same(photoItself));
      expect(resize.width, 4096);
      expect(resize.height, 4096);
      expect(source.asked, ['a|2048']);
    });

    testWidgets('the thumbnail stays when the phone cannot give the photo', (
      tester,
    ) async {
      final source = _Source([photo('a', 1)]);
      await opened(tester, source);
      await tester.pump(const Duration(milliseconds: 300));
      await tester.pump();
      expect(source.images, 1);
      expect(images(tester).map((i) => i.image.runtimeType), [MemoryImage]);
    });

    testWidgets('leaving before the photo is asked for makes no request', (
      tester,
    ) async {
      final source = _Source([photo('a', 1)]);
      await opened(tester, source);
      await tester.pumpWidget(const MaterialApp(home: SizedBox()));
      await tester.pump(const Duration(milliseconds: 300));
      expect(source.images, 0);
    });

    testWidgets('double-tapping zooms in and back out', (tester) async {
      final source = _Source([photo('a', 1)]);
      await opened(tester, source);
      double scale() => tester
          .widget<InteractiveViewer>(find.byType(InteractiveViewer))
          .transformationController!
          .value
          .getMaxScaleOnAxis();
      expect(scale(), 1);
      final center = tester.getCenter(find.byType(InteractiveViewer));
      await tester.tapAt(center);
      await tester.pump(const Duration(milliseconds: 50));
      await tester.tapAt(center);
      await tester.pumpAndSettle();
      expect(scale(), greaterThan(2));
      await tester.tapAt(center);
      await tester.pump(const Duration(milliseconds: 50));
      await tester.tapAt(center);
      await tester.pumpAndSettle();
      expect(scale(), closeTo(1, 0.01));
    });

    testWidgets('pinching zooms', (tester) async {
      final source = _Source([photo('a', 1)]);
      await opened(tester, source);
      final center = tester.getCenter(find.byType(InteractiveViewer));
      final one = await tester.startGesture(
        center - const Offset(30, 0),
        pointer: 1,
      );
      final two = await tester.startGesture(
        center + const Offset(30, 0),
        pointer: 2,
      );
      await tester.pump();
      await one.moveBy(const Offset(-60, 0));
      await two.moveBy(const Offset(60, 0));
      await tester.pump();
      await one.up();
      await two.up();
      await tester.pumpAndSettle();
      await tester.pump(const Duration(milliseconds: 300));
      expect(
        tester
            .widget<InteractiveViewer>(find.byType(InteractiveViewer))
            .transformationController!
            .value
            .getMaxScaleOnAxis(),
        greaterThan(1.2),
      );
    });

    testWidgets('a tap hides the header and another brings it back', (
      tester,
    ) async {
      final source = _Source([photo('a', 1)]);
      await opened(tester, source);
      expect(find.text('a.jpg'), findsOneWidget);
      await tester.tap(find.byType(InteractiveViewer));
      await tester.pumpAndSettle(const Duration(milliseconds: 400));
      expect(find.text('a.jpg'), findsNothing);
      await tester.tap(find.byType(InteractiveViewer));
      await tester.pumpAndSettle(const Duration(milliseconds: 400));
      expect(find.text('a.jpg'), findsOneWidget);
    });
  });

  group('the controller', () {
    late AppController controller;
    setUp(() {
      controller = AppController(
        store: MemoryStore(),
        client: NextcloudClient(
          transport: MockClient((_) async => http.Response('', 404)),
        ),
        phoneTimeline: overlay(_Source([photo('a', 3), photo('b', 2)]), {
          'b': BackupState.backedUp,
        }),
      )..account = account;
      addTearDown(controller.dispose);
    });

    test(
      'lists the phone photos with the cloud ones in the Timeline only',
      () async {
        await controller.refreshPhone();
        expect(controller.timelineItems.map((f) => f.name), ['a.jpg']);
        expect(
          controller.items,
          isEmpty,
          reason: 'the cloud list is untouched',
        );
        controller.target = DriveTarget(const []);
        expect(controller.timelineItems, isEmpty);
        expect(controller.indexedDays, isEmpty);
      },
    );

    test('tells its listeners when the phone shows something new', () async {
      var notified = 0;
      controller.addListener(() => notified++);
      await controller.refreshPhone();
      expect(notified, 1);
      await controller.refreshPhone();
      expect(notified, 1, reason: 'nothing changed');
    });

    test('an album only on the phone shows its photos alone', () async {
      await controller.refreshPhone();
      await controller.openPhoneAlbum('Camera');
      expect(controller.destination, Destination.albums);
      expect(controller.directory, ['Camera']);
      expect(controller.timelineItems.map((f) => f.name), ['a.jpg']);
      // Its own days, not whatever the last view loaded.
      expect(controller.indexedDays.map((d) => d.count), [1]);
      expect(
        controller.loading,
        isFalse,
        reason: 'nothing to load from the server',
      );
    });

    test(
      'a Smart album gets the phone photos of the same album laid in',
      () async {
        await controller.refreshPhone();
        controller.target = SmartAlbumTarget(const ['Photos', 'Camera']);
        expect(controller.timelineItems.map((f) => f.name), ['a.jpg']);
        controller.target = SmartAlbumTarget(const ['Photos', 'camera']);
        expect(controller.timelineItems.map((f) => f.name), [
          'a.jpg',
        ], reason: 'the name matches whatever its case');
        controller.target = SmartAlbumTarget(const ['Photos', 'Trips']);
        expect(controller.timelineItems, isEmpty);
      },
    );

    test('reads the phone with nobody signed in, so its photos show', () async {
      controller.account = null;
      await controller.refreshPhone();
      expect(controller.timelineItems, isNotEmpty);
    });
  });

  test('the banner counts the photos in each state', () {
    expect(
      NotBackedUpBanner.summary({
        BackupState.waiting: 12,
        BackupState.leftOut: 3,
        BackupState.failed: 1,
      }),
      '12 waiting to back up · 1 could not be backed up · 3 left out',
    );
    expect(NotBackedUpBanner.summary({BackupState.leftOut: 2}), '2 left out');
    expect(NotBackedUpBanner.summary(const {}), '');
  });
}
