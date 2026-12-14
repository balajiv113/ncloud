import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:crypto/crypto.dart' show sha256;

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:material_ui/material_ui.dart';
import 'package:ncloud/app/app_controller.dart';
import 'package:ncloud/app/provider_factory.dart';
import 'package:ncloud/core/cloud/cloud_backend.dart';
import 'package:ncloud/main.dart';
import 'package:ncloud/providers/librephotos/librephotos_backend.dart';
import 'package:ncloud/providers/librephotos/librephotos_client.dart';
import '../../app_test.dart' show MemoryStore;

String token(int owner, {int expiry = 4102444800}) =>
    'test.${base64Url.encode(utf8.encode(jsonEncode({'user_id': '$owner', 'exp': expiry})))}.test';
http.Response reply(Object data) => http.Response(
  jsonEncode(data),
  200,
  headers: {'content-type': 'application/json'},
);
LibrePhotosAccount user({int expiry = 4102444800}) => LibrePhotosAccount(
  server: Uri.parse('https://photos.test/sub'),
  userId: '7',
  displayName: 'A',
  access: token(7, expiry: expiry),
  refresh: 'fixture',
);

void main() {
  const config = {
    'enabled': true,
    'providers': [
      {
        'id': 'company',
        'name': 'Company SSO',
        'login_url': '/accounts/oidc/company/login/',
      },
    ],
  };
  testWidgets(
    'server first: offer OIDC without asking for the IDP password and reset when the server changes',
    (tester) async {
      final store = MemoryStore();
      final backend = LibrePhotosBackend(
        transport: MockClient((r) async {
          if (r.method == 'OPTIONS') {
            return http.Response('', 200, headers: {'allow': 'POST, OPTIONS'});
          }
          expect(r.method, 'GET');
          expect(r.url.path, '/sub/api/auth/sso/config/');
          return reply(config);
        }),
      );
      final app = AppController(store: store, client: backend);
      await tester.pumpWidget(NcloudApp(controller: app));
      await tester.pumpAndSettle();
      await tester.enterText(
        find.byType(TextField).first,
        'https://photos.test/sub',
      );
      await tester.tap(find.text('Continue'));
      await tester.pumpAndSettle();
      expect(find.text('Continue with Company SSO'), findsOneWidget);
      expect(find.text('Password'), findsNothing);
      await tester.ensureVisible(find.text('Use a local LibrePhotos password'));
      await tester.tap(find.text('Use a local LibrePhotos password'));
      await tester.pumpAndSettle();
      expect(find.text('Password'), findsOneWidget);
      await tester.enterText(
        find.byType(TextField).first,
        'https://other.test',
      );
      await tester.pumpAndSettle();
      expect(find.text('Password'), findsNothing);
      expect(find.text('Continue with Company SSO'), findsNothing);
      await tester.pumpWidget(const SizedBox());
    },
  );

  test('web-only LibrePhotos does not offer an unusable mobile flow', () async {
    final backend = LibrePhotosBackend(
      transport: MockClient(
        (r) async =>
            r.method == 'OPTIONS' ? http.Response('', 404) : reply(config),
      ),
    );
    addTearDown(backend.close);
    final options = await backend.signInOptions(user().server);
    expect(options.webOnly, isTrue);
    expect(options.providers, isEmpty);
  });

  test(
    'mobile SSO binds the browser return to the original server and PKCE attempt',
    () async {
      var exchanges = 0;
      String? challenge;
      final server = user().server;
      final backend = LibrePhotosBackend(
        transport: MockClient((r) async {
          expect(r.url.origin, server.origin);
          if (r.url.path.endsWith('/user/7/')) {
            return reply({'id': 7, 'username': 'alice'});
          }
          expect(r.url.path, '/sub/api/auth/sso/mobile/token/');
          exchanges++;
          final body = jsonDecode(r.body);
          expect(body['code'], 'test-code');
          expect(
            base64Url
                .encode(
                  sha256
                      .convert(ascii.encode(body['code_verifier'] as String))
                      .bytes,
                )
                .replaceAll('=', ''),
            challenge,
          );
          return reply({'access': token(7), 'refresh': 'fixture'});
        }),
      );
      addTearDown(backend.close);
      const provider = (id: 'company', name: 'Company SSO');
      final account = await backend.signInWithSso(server, provider, (
        start,
        scheme,
      ) async {
        expect(start.path, '/sub/api/auth/sso/mobile/start/company/');
        expect(scheme, 'app.ncloud.ncloud');
        challenge = start.queryParameters['code_challenge'];
        expect(challenge, hasLength(43));
        return Uri.parse(
          start.queryParameters['redirect_uri']!,
        ).replace(queryParameters: {'code': 'test-code'});
      }, () => true);
      expect(account!.displayName, 'alice');
      await expectLater(
        backend.signInWithSso(
          server,
          provider,
          (_, _) async => Uri.parse('app.ncloud.ncloud://login/old?code=old'),
          () => true,
        ),
        throwsA(isA<CloudException>()),
      );
      expect(
        await backend.signInWithSso(
          server,
          provider,
          (_, _) async => null,
          () => true,
        ),
        isNull,
      );
      expect(exchanges, 1);
    },
  );
  testWidgets('compact provider list switches logins on a narrow screen', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(320, 680);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      ProviderApp(store: MemoryStore(), initial: CloudService.nextcloud),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text('Change provider'));
    await tester.pumpAndSettle();
    expect(find.text('Choose a provider'), findsOneWidget);
    await tester.tap(find.text('LibrePhotos'));
    await tester.pumpAndSettle();
    expect(find.text('Sign in to LibrePhotos'), findsOneWidget);
    expect(find.text('Change provider'), findsOneWidget);
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox());
  });
  testWidgets(
    'LibrePhotos reconnect is owner-bound; cancel keeps the session and confirmed sign-out clears it',
    (tester) async {
      final temp = (await tester.runAsync(
        () => Directory.systemTemp.createTemp('lp-signout'),
      ))!;
      final messenger = tester.binding.defaultBinaryMessenger;
      const pathChannel = MethodChannel('plugins.flutter.io/path_provider');
      messenger.setMockMethodCallHandler(pathChannel, (_) async => temp.path);
      addTearDown(() {
        messenger.setMockMethodCallHandler(pathChannel, null);
        temp.deleteSync(recursive: true);
      });
      final initial = user().encode();
      final store = MemoryStore()..value = initial;
      var revoked = false;
      final backend = LibrePhotosBackend(
        store: store,
        transport: MockClient((r) async {
          final path = r.url.path;
          if (path.endsWith('/sso/config/')) {
            return reply({'enabled': false, 'providers': []});
          }
          if (path.endsWith('/obtain/')) {
            final name = jsonDecode(r.body)['username'];
            final id = name == 'alice' ? 7 : 8;
            return reply({'access': token(id), 'refresh': 'reconnected-$id'});
          }
          if (path.endsWith('/blacklist/')) {
            revoked = jsonDecode(r.body)['refresh'] == 'reconnected-7';
            return reply({});
          }
          if (path.contains('/user/7/')) {
            return reply({'id': 7, 'username': 'alice', 'first_name': 'Alice'});
          }
          if (path.contains('/user/8/')) {
            return reply({'id': 8, 'username': 'bob', 'first_name': 'Bob'});
          }
          return reply({'results': []});
        }),
      );
      final c = AppController(store: store, client: backend);
      await tester.pumpWidget(
        NcloudApp(
          controller: c,
          onSwitch: (_) => fail('unexpected provider switch'),
        ),
      );
      await tester.pumpAndSettle();
      Future<void> tap(Finder item) async {
        await tester.ensureVisible(item);
        await tester.pumpAndSettle();
        await tester.tap(item);
        await tester.pumpAndSettle();
      }

      await tap(find.byTooltip('Settings'));
      await tap(find.text('Reconnect'));
      expect(find.text('Nextcloud'), findsNothing);
      expect(
        tester.widget<TextField>(find.byType(TextField).first).readOnly,
        isTrue,
      );
      for (final name in ['bob', 'alice']) {
        await tester.enterText(find.byType(TextField).at(1), name);
        await tester.enterText(find.byType(TextField).last, 'fixture-pass');
        await tap(find.text('Sign in'));
        if (name == 'bob') {
          expect(
            find.textContaining('same LibrePhotos account'),
            findsOneWidget,
          );
          expect(store.value, initial);
        }
      }
      expect(find.text('Alice'), findsOneWidget);
      expect(jsonDecode(store.value!)['refresh'], 'reconnected-7');
      await tap(find.text('Sign out'));
      await tap(find.text('Cancel'));
      expect(c.connected, isTrue);
      expect(revoked, isFalse);
      await tap(find.text('Sign out'));
      await tester.tap(find.widgetWithText(FilledButton, 'Sign out'));
      await tester.pump();
      await tester.runAsync(() async {
        for (var i = 0; i < 100 && c.connected; i++) {
          await Future<void>.delayed(const Duration(milliseconds: 10));
        }
      });
      await tester.pumpAndSettle();
      expect(revoked, isTrue);
      expect(store.value, isNull);
      expect(c.connected, isFalse);
      expect(find.text('Nextcloud'), findsOneWidget);
      expect(find.text('LibrePhotos'), findsOneWidget);
      expect(find.text('alice'), findsNothing);
      await tester.pumpWidget(const SizedBox());
    },
  );
  testWidgets(
    'a restored LibrePhotos account opens a photo-only library with albums and no second login',
    (tester) async {
      final store = MemoryStore()..value = user().encode();
      final backend = LibrePhotosBackend(
        store: store,
        transport: MockClient((r) async {
          if (r.url.path.endsWith('/albums/auto/list/')) {
            return reply({
              'results': [
                {'title': 'Trip', 'id': 5, 'photo_count': 2},
              ],
            });
          }
          if (r.url.path.endsWith('/albums/user/list/')) {
            return reply({
              'results': [
                {'title': 'Personal', 'id': 7, 'photo_count': 1},
              ],
            });
          }
          return reply({'results': []});
        }),
      );
      final c = AppController(store: store, client: backend);
      await tester.pumpWidget(
        NcloudApp(
          controller: c,
          onSwitch: (_) => fail('cannot switch while signed in'),
        ),
      );
      await tester.pumpAndSettle();
      expect(c.connected, isTrue);
      expect(c.error, isNull);
      expect(find.byTooltip('Drive'), findsNothing);
      expect(find.text('Nextcloud'), findsNothing);
      expect(
        c.nativeAlbums.map((a) => a.name),
        containsAll(['Personal', 'Trip']),
      );
      await tester.tap(find.byTooltip('Settings'));
      await tester.pumpAndSettle();
      expect(find.text('LibrePhotos account'), findsOneWidget);
      expect(find.text('Photo source'), findsNothing);
      await tester.pumpWidget(const SizedBox());
    },
  );
  testWidgets(
    'login switches provider only while disconnected and clears the other login form',
    (tester) async {
      await tester.pumpWidget(
        ProviderApp(store: MemoryStore(), initial: CloudService.nextcloud),
      );
      await tester.pumpAndSettle();
      await tester.enterText(
        find.byType(TextField).first,
        'https://drive.test',
      );
      await tester.ensureVisible(find.text('LibrePhotos'));
      await tester.tap(find.text('LibrePhotos'));
      await tester.pumpAndSettle();
      expect(find.text('Sign in to LibrePhotos'), findsOneWidget);
      expect(find.text('Continue'), findsOneWidget);
      expect(find.text('Password'), findsNothing);
      expect(find.text('Connect server'), findsNothing);
      expect(find.text('https://drive.test'), findsNothing);
      await tester.ensureVisible(find.text('Nextcloud'));
      await tester.tap(find.text('Nextcloud'));
      await tester.pumpAndSettle();
      expect(find.text('Sign in to Nextcloud'), findsOneWidget);
      await tester.pumpWidget(const SizedBox());
    },
  );

  test(
    'sign-in uses the selected subpath and restores only one provider-scoped account',
    () async {
      final store = MemoryStore();
      final backend = LibrePhotosBackend(
        store: store,
        transport: MockClient((r) async {
          if (r.url.path.endsWith('/obtain/')) {
            expect(r.url.path, '/sub/api/auth/token/obtain/');
            expect(jsonDecode(r.body)['username'], 'alice');
            expect(r.headers.containsKey('Authorization'), isFalse);
            return reply({'access': token(7), 'refresh': 'fixture'});
          }
          expect(r.headers['Authorization'], 'Bearer ${token(7)}');
          expect(r.url.path, '/sub/api/user/7/');
          return reply({'id': 7, 'username': 'alice', 'first_name': 'Alice'});
        }),
      );
      addTearDown(backend.close);
      final owner = await backend.authenticate(
        Uri.parse('https://photos.test/sub'),
        'alice',
        'private-password',
      );
      await store.write(owner.encode());
      expect(store.value, isNot(contains('private-password')));
      expect(await savedProvider(store), CloudService.librePhotos);
      final restored = await store.readSession(backend);
      expect(restored!.storageKey, 'librephotos:https://photos.test/sub|7');
      expect(restored.displayName, 'Alice');
      final nc = createCloudBackend();
      addTearDown(nc.close);
      expect(() => nc.restoreAccount(owner.encode()), throwsFormatException);
    },
  );

  test(
    'parallel reads share renewal, persist the rotated login and never send the password again',
    () async {
      final expired = user(expiry: 1);
      final store = MemoryStore()..value = expired.encode();
      int renewals = 0;
      final backend = LibrePhotosBackend(
        store: store,
        transport: MockClient((r) async {
          if (r.url.path.endsWith('/refresh/')) {
            renewals++;
            expect(jsonDecode(r.body), {'refresh': 'fixture'});
            await Future<void>.delayed(Duration.zero);
            return reply({'access': token(7), 'refresh': 'new'});
          }
          expect(r.headers['Authorization'], 'Bearer ${token(7)}');
          return reply({'results': []});
        }),
      );
      addTearDown(backend.close);
      await Future.wait([
        for (int i = 0; i < 5; i++)
          backend.timeline(expired, const TimelineQuery()),
      ]);
      expect(renewals, 1);
      expect(jsonDecode(store.value!)['refresh'], 'new');
      expect(await store.readSession(backend), isA<LibrePhotosAccount>());
    },
  );

  test(
    'day filters and cursors preserve favorites, video and undated groups',
    () async {
      final backend = LibrePhotosBackend(
        transport: MockClient((r) async {
          expect(r.url.queryParameters['favorite'], 'true');
          if (r.url.path.endsWith('/days/')) {
            return reply({
              'results': [
                {'date': '2021-01-02', 'id': 20210102, 'numberOfItems': 2},
                {'date': null, 'id': 1, 'numberOfItems': 1},
              ],
            });
          }
          final unknown = r.url.path.endsWith('/days/1/photos/');
          final last = r.url.queryParameters['after'] == 'cursor';
          return reply({
            'items': [
              {
                'image_hash': unknown
                    ? 'x'
                    : last
                    ? 'b'
                    : 'a',
                'type': last ? 'video' : 'image',
                'rating': 5,
                'size': 17,
              },
            ],
            'next': unknown || last ? null : 'cursor',
          });
        }),
      );
      addTearDown(backend.close);
      final a = user();
      final days = (await backend.timeline(
        a,
        const TimelineQuery(favorites: true),
      ))!.days!;
      final files = (await backend.timeline(
        a,
        TimelineQuery(dayIds: days.map((d) => d.id).toList(), favorites: true),
      ))!.items!;
      expect(files, hasLength(3));
      expect(files[0].timelineDate, DateTime(2021, 1, 2));
      expect(files[1].isVideo, isTrue);
      expect(files[2].timelineDate, isNull);
      expect(files.every((f) => f.favorite), isTrue);
    },
  );

  test(
    'multi-chunk media transfer confirms each offset before completing',
    () async {
      const size = 4 * 1024 * 1024 + 2;
      final progress = <int>[];
      final backend = LibrePhotosBackend(
        transport: MockClient((r) async {
          if (r.url.path.contains('/exists/')) return reply({'exists': false});
          if (r.url.path.endsWith('/upload/')) {
            final part = progress.isEmpty ? 4194304 : size;
            expect(
              r.headers['Content-Range'],
              'bytes ${progress.isEmpty ? 0 : 4194304}-${part - 1}/$size',
            );
            return reply({'upload_id': 'fixture-part', 'offset': part});
          }
          expect(r.url.path, endsWith('/upload/complete/'));
          return reply({'photo_id': 'fixture-photo'});
        }),
      );
      addTearDown(backend.close);
      final result = await backend.importMedia(
        user(),
        'clip.mp4',
        size,
        () => Stream.value(Uint8List(size)),
        progress: progress.add,
        check: () {},
      );
      expect(result.duplicate, isFalse);
      expect(progress, [4194304, size]);
    },
  );
}
