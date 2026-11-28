import 'package:flutter_test/flutter_test.dart';
import 'package:ncloud/features/backup/model/backup_route.dart';
import 'package:ncloud/features/backup/model/folder_pair.dart';
import 'package:ncloud/features/backup/platform/folder_access.dart';

FolderPair _rule({
  String? source,
  String? target,
  bool toDevice = false,
  String account = 'a|1',
}) => FolderPair(
  id: 'rule',
  account: account,
  sourceAccount: source,
  targetAccount: target,
  toDevice: toDevice,
  name: 'Camera Roll',
  folder: const DeviceFolder('camera', 'Camera', 'camera'),
  remote: const ['Backup'],
);

void main() {
  test('an export archive uploads its media to an account', () {
    final rule = FolderPair(
      id: 'takeout',
      account: 'a|1',
      sourceArchive: '/tmp/takeout.zip',
      name: 'Takeout',
      folder: const DeviceFolder('takeout', 'Takeout', 'takeout'),
      remote: const ['Imports'],
    );
    expect(routeOf(rule), BackupRoute.archiveToAccount);
  });

  test('an export archive to the device is not a route', () {
    final rule = FolderPair(
      id: 'takeout',
      account: 'a|1',
      sourceArchive: '/tmp/takeout.zip',
      toDevice: true,
      name: 'Takeout',
      folder: const DeviceFolder('takeout', 'Takeout', 'takeout'),
      remote: const ['Imports'],
    );
    expect(routeOf(rule), isNull);
  });

  test('a device folder to an account is an upload', () {
    expect(routeOf(_rule(target: 'a|1')), BackupRoute.deviceToAccount);
  });

  test('an account to another account is a transfer', () {
    expect(
      routeOf(_rule(source: 'home|alice', target: 'work|alice')),
      BackupRoute.accountToAccount,
    );
  });

  test('an account to the device is a download', () {
    expect(
      routeOf(
        _rule(source: 'home|alice', toDevice: true, account: 'home|alice'),
      ),
      BackupRoute.accountToDevice,
    );
  });

  test('an account to itself is not a route', () {
    expect(routeOf(_rule(source: 'a|1', target: 'a|1')), isNull);
  });

  test('a device to the device is not a route', () {
    expect(routeOf(_rule(source: null, toDevice: true)), isNull);
  });

  test(
    'rules written before sources existed still upload to their account',
    () {
      final json = _rule(target: 'a|1').toJson()
        ..remove('sourceAccount')
        ..remove('targetAccount');
      final old = FolderPair.fromJson(json);
      expect(old.sourceAccount, isNull);
      expect(old.targetAccount, 'a|1');
      expect(routeOf(old), BackupRoute.deviceToAccount);
    },
  );
}
