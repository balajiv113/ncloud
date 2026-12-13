import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:ncloud/features/account/login_screen.dart';
import 'package:ncloud/main.dart';
import 'package:ncloud/features/backup/ui/folder_backup_screen.dart';
import 'package:ncloud/app/app_controller.dart';
import 'package:ncloud/providers/nextcloud/nextcloud_client.dart';

import 'app_test.dart' show MemoryStore;
import 'features/backup/folder_backup_screen_test.dart'
    show PickerAccess, MemoryBackupController, BrowsingCloud;

void main() {
  testWidgets('sign-in controls have names, contrast and touch-sized targets', (
    tester,
  ) async {
    await tester.pumpWidget(
      NcloudApp(
        controller: AppController(
          store: MemoryStore(),
          client: NextcloudClient(),
        ),
      ),
    );
    await tester.pumpAndSettle();
    for (final mode in Brightness.values) {
      tester.platformDispatcher.platformBrightnessTestValue = mode;
      await tester.pumpAndSettle();
      await expectLater(tester, meetsGuideline(labeledTapTargetGuideline));
      await expectLater(tester, meetsGuideline(androidTapTargetGuideline));
      await expectLater(tester, meetsGuideline(textContrastGuideline));
    }
    tester.platformDispatcher.clearPlatformBrightnessTestValue();
  });

  testWidgets('backup setup remains reachable on a narrow phone at 200%', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(320, 640);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final app = AppController(
      store: MemoryStore(),
      client: BrowsingCloud(),
      backupController: MemoryBackupController(picker: PickerAccess()),
    );
    addTearDown(app.dispose);
    await tester.pumpWidget(
      MaterialApp(
        builder: (context, child) => MediaQuery(
          data: MediaQuery.of(
            context,
          ).copyWith(textScaler: TextScaler.linear(2)),
          child: child!,
        ),
        home: FolderBackupScreen(controller: app),
      ),
    );
    await tester.pumpAndSettle();
    await tester.dragUntilVisible(
      find.text('Add backup'),
      find.byType(Scrollable).first,
      const Offset(0, -200),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text('Add backup'));
    await tester.pumpAndSettle();
    expect(find.text('Cloud destination'), findsOneWidget);
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('login remains usable with large text on a narrow phone', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(360, 800);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    await tester.pumpWidget(
      MediaQuery(
        data: const MediaQueryData(textScaler: TextScaler.linear(2)),
        child: MaterialApp(
          home: LoginScreen(
            controller: AppController(
              store: MemoryStore(),
              client: NextcloudClient(),
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(
      MediaQuery.textScalerOf(tester.element(find.byType(Scaffold))).scale(10),
      20,
    );
    await tester.ensureVisible(find.text('Connect server'));
    expect(find.text('Connect server').hitTestable(), findsOneWidget);
    expect(tester.takeException(), isNull);
    await tester.ensureVisible(find.text('Use an app password instead'));
    await tester.tap(find.text('Use an app password instead'));
    await tester.pumpAndSettle();
    await tester.ensureVisible(find.text('Sign in with app password'));
    expect(
      find.text('Sign in with app password').hitTestable(),
      findsOneWidget,
    );
    expect(tester.takeException(), isNull);
  });
}
