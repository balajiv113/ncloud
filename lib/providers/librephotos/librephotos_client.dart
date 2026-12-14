import 'dart:async';
import 'dart:convert';
import 'dart:math';

import 'package:crypto/crypto.dart' show sha256;
import 'package:http/http.dart' as http;

import '../../core/cloud/cloud_backend.dart';
import '../../features/account/session_store.dart';
import '../../models.dart';

typedef Json = Map<String, dynamic>;

/// The password is used for login only. Only the user-scoped credentials
/// returned by LibrePhotos go into the platform's single secure login slot.
class LibrePhotosAccount extends Account {
  LibrePhotosAccount({
    required this.server,
    required this.userId,
    required this.displayName,
    this.loginHint,
    required String access,
    required String refresh,
    this.favoriteRating = 4,
  }) : _access = access,
       _refresh = refresh;
  final Uri server;
  final String userId;
  final int favoriteRating;
  String _access, _refresh;
  @override
  final String displayName;
  @override
  final String? loginHint;
  @override
  String get serverLabel => server.toString();
  @override
  String get storageKey => 'librephotos:$server|$userId';
  @override
  List<String>? get photoRoot => null;
  @override
  Account withPhotoRoot(List<String> path) => this;
  @override
  String encode() => jsonEncode({
    'provider': 'librephotos',
    'server': serverLabel,
    'userId': userId,
    'displayName': displayName,
    if (loginHint != null) 'username': loginHint,
    'access': _access,
    'refresh': _refresh,
    'favoriteRating': favoriteRating,
  });

  factory LibrePhotosAccount.decode(String raw) {
    final data = jsonDecode(raw) as Json;
    if (data['provider'] != 'librephotos') {
      throw const FormatException('Not a LibrePhotos login.');
    }
    final id = data['userId'] as String;
    if (int.tryParse(id) == null ||
        _claims(data['access'] as String)['user_id'].toString() != id) {
      throw const FormatException('Invalid LibrePhotos login.');
    }
    return LibrePhotosAccount(
      server: normalizeServer(data['server'] as String),
      userId: id,
      displayName: data['displayName'] as String,
      loginHint: data['username'] as String?,
      access: data['access'] as String,
      refresh: data['refresh'] as String,
      favoriteRating: data['favoriteRating'] as int? ?? 4,
    );
  }
}

Json _claims(String access) {
  final parts = access.split('.');
  if (parts.length != 3) {
    throw const FormatException('Invalid LibrePhotos login response.');
  }
  return jsonDecode(
        utf8.decode(base64Url.decode(base64Url.normalize(parts[1]))),
      )
      as Json;
}

class LibrePhotosClient {
  LibrePhotosClient({http.Client? transport, this.store})
    : _http = transport ?? http.Client();
  final http.Client _http;
  final SessionStore? store;
  final _renewing = <LibrePhotosAccount, Future<void>>{};
  final _retired = Expando<bool>();
  void close() => _http.close();

  Uri url(Uri server, String path, [Map<String, String>? query]) {
    final segments = path.split('/');
    if (segments.any((s) => s == '.' || s == '..')) {
      throw const FormatException('Invalid media identifier.');
    }
    return server.replace(
      pathSegments: [
        ...server.pathSegments.where((s) => s.isNotEmpty),
        ...segments,
      ],
      queryParameters: query?.isEmpty == true ? null : query,
    );
  }

  Future<LibrePhotosAccount> login(
    Uri server,
    String username,
    String password,
  ) async {
    if (server.scheme != 'https' &&
        !(server.scheme == 'http' && server.host == 'localhost')) {
      throw const FormatException('Use your HTTPS LibrePhotos address.');
    }
    if (username.trim().isEmpty || password.isEmpty) {
      throw const CloudException(
        'Enter your LibrePhotos username and password.',
      );
    }
    final tokens = await _auth(server, 'obtain', {
      'username': username.trim(),
      'password': password,
      'remember_me': true,
      'renewable': true,
    });
    return _profile(server, tokens, username);
  }

  Future<SignInOptions> signInOptions(Uri server) async {
    final config = await _send(
      http.Request('GET', url(server, 'api/auth/sso/config/')),
    );
    if (config.statusCode == 404) {
      await config.stream.drain<void>();
      return const SignInOptions();
    }
    final data = await _decode(config);
    if (data is! Json || data['enabled'] is! bool) {
      throw const CloudException(
        'This address did not return LibrePhotos sign-in options.',
      );
    }
    if (data['enabled'] != true) return const SignInOptions();
    // 1.8 has browser OIDC configuration but no mobile code exchange. Do
    // not offer a browser flow that can only log into the web interface.
    final mobile = await _send(
      http.Request('OPTIONS', url(server, 'api/auth/sso/mobile/token/')),
    );
    final code = mobile.statusCode;
    final allow = mobile.headers['allow'];
    await mobile.stream.drain<void>().timeout(const Duration(seconds: 15));
    if (code == 404 ||
        code == 405 ||
        (allow != null && !allow.contains('POST')) ||
        (mobile.headers['content-type'] ?? '').contains('text/html')) {
      return const SignInOptions(webOnly: true);
    }
    if (code < 200 || code >= 300) {
      throw const CloudException(
        'Could not check LibrePhotos mobile single sign-on.',
      );
    }
    final providers = <SsoProvider>[];
    for (final row
        in (data['providers'] as List? ?? const []).whereType<Json>()) {
      final id = row['id'];
      if (id is! String ||
          id.isEmpty ||
          id.contains('/') ||
          id == '.' ||
          id == '..') {
        continue;
      }
      final name = (row['name'] as String? ?? '').trim();
      providers.add((id: id, name: name.isEmpty ? id : name));
    }
    if (providers.isEmpty) {
      throw const CloudException(
        'The server has SSO enabled but did not list any sign-in providers.',
      );
    }
    return SignInOptions(providers: providers);
  }

  static String _randomKey() => base64Url
      .encode(List<int>.generate(32, (_) => _random.nextInt(256)))
      .replaceAll('=', '');
  static final _random = Random.secure();

  Future<LibrePhotosAccount?> signInWithSso(
    Uri server,
    SsoProvider provider,
    OpenAuthBrowser open,
    bool Function() current,
  ) async {
    if (!current()) return null;
    // LibrePhotos handles OIDC with its configured identity provider. Only
    // the initiating app has the PKCE verifier. Bind the callback to this
    // attempt and always redeem against the original HTTPS server.
    final verifier = _randomKey();
    final challenge = base64Url
        .encode(sha256.convert(ascii.encode(verifier)).bytes)
        .replaceAll('=', '');
    final callback = Uri(
      scheme: 'app.ncloud.ncloud',
      host: 'login',
      path: '/${_randomKey()}',
    );
    final login = url(server, 'api/auth/sso/mobile/start/${provider.id}/', {
      'redirect_uri': callback.toString(),
      'code_challenge': challenge,
    });
    final answer = await open(
      login,
      callback.scheme,
    ).timeout(const Duration(minutes: 10));
    if (answer == null || !current()) return null;
    if (answer.scheme != callback.scheme ||
        answer.authority != callback.authority ||
        answer.path != callback.path ||
        answer.hasFragment) {
      throw const CloudException(
        'This sign-in response does not match the current request. Start again.',
      );
    }
    final reason = answer.queryParameters['sso_error'];
    if (reason == 'provider_cancelled') return null;
    if (reason != null) {
      throw CloudException(switch (reason) {
        'public_url_not_configured' =>
          'The LibrePhotos administrator must configure the public server URL.',
        'email_not_verified' =>
          'Verify your email with the sign-in provider first.',
        'signup_disabled' =>
          'Ask the LibrePhotos administrator to create or link your account.',
        _ =>
          'LibrePhotos could not complete single sign-on. Check your account and try again.',
      });
    }
    final code = answer.queryParametersAll['code']?.singleOrNull;
    if (code == null || code.isEmpty) {
      throw const CloudException('No sign-in code was returned. Start again.');
    }
    final response = await _send(
      http.Request('POST', url(server, 'api/auth/sso/mobile/token/'))
        ..headers['Content-Type'] = 'application/json'
        ..body = jsonEncode({
          'code': code,
          'code_verifier': verifier,
          'renewable': true,
        }),
    );
    if (response.statusCode == 400) {
      await response.stream.drain<void>();
      throw const CloudException(
        'The sign-in code expired or was rejected. Start again.',
      );
    }
    final tokens = await _decode(response) as Json;
    if (!current()) return null;
    return _profile(server, tokens, 'LibrePhotos');
  }

  Future<LibrePhotosAccount> _profile(
    Uri server,
    Json tokens,
    String username,
  ) async {
    final access = tokens['access'] as String;
    final id = _claims(access)['user_id'].toString();
    if (int.tryParse(id) == null) {
      throw const FormatException('Missing LibrePhotos user ID.');
    }
    final user = LibrePhotosAccount(
      server: server,
      userId: id,
      displayName: username,
      access: access,
      refresh: tokens['refresh'] as String,
    );
    final profile = await api(user, 'user/$id/') as Json;
    if (profile['id'].toString() != id) {
      throw const CloudException('LibrePhotos returned a different profile.');
    }
    final name = [
      profile['first_name'],
      profile['last_name'],
    ].whereType<String>().join(' ').trim();
    return LibrePhotosAccount(
      server: server,
      userId: id,
      displayName: name.isEmpty
          ? profile['username'] as String? ?? username
          : name,
      loginHint: profile['username'] as String? ?? username,
      access: user._access,
      refresh: user._refresh,
      favoriteRating: profile['favorite_min_rating'] as int? ?? 4,
    );
  }

  Future<Json> _auth(Uri server, String action, Json data) async {
    final request = http.Request('POST', url(server, 'api/auth/token/$action/'))
      ..headers['Content-Type'] = 'application/json'
      ..body = jsonEncode(data);
    final result = await _send(request);
    if (result.statusCode == 400 || result.statusCode == 401) {
      await result.stream.drain<void>();
      throw CloudException(
        action == 'obtain'
            ? 'LibrePhotos did not accept the username or password.'
            : 'Sign in to LibrePhotos again.',
        statusCode: 401,
      );
    }
    return await _decode(result) as Json;
  }

  Future<void> _renew(LibrePhotosAccount user) =>
      _renewing[user] ??= _refresh(user).whenComplete(() {
        _renewing.remove(user);
      });
  Future<void> _refresh(LibrePhotosAccount user) async {
    final response = await _auth(user.server, 'refresh', {
      'refresh': user._refresh,
    });
    final access = response['access'] as String;
    if (_retired[user] == true ||
        _claims(access)['user_id'].toString() != user.userId) {
      throw const CloudException('The signed-in account changed.');
    }
    final before = user.encode();
    user._access = access;
    user._refresh = response['refresh'] as String? ?? user._refresh;
    if (store != null &&
        await store!.read() == before &&
        _retired[user] != true) {
      await store!.write(user.encode());
    }
  }

  Future<void> signOut(LibrePhotosAccount user) async {
    _retired[user] = true;
    try {
      await _renewing[user];
    } on Object {
      /* Still clear the device session. */
    }
    try {
      await _auth(user.server, 'blacklist', {
        'refresh': user._refresh,
      }).timeout(const Duration(seconds: 5));
    } on Object {
      /* Offline sign-out must remain possible. */
    }
  }

  Future<Map<String, String>> headers(LibrePhotosAccount user) async {
    if (_retired[user] == true) throw const CloudException('Sign in again.');
    final expires = _claims(user._access)['exp'] as int?;
    if (expires != null &&
        expires <= DateTime.now().millisecondsSinceEpoch ~/ 1000 + 30) {
      await _renew(user);
    }
    return {'Authorization': 'Bearer ${user._access}'};
  }

  Future<http.StreamedResponse> _send(http.BaseRequest request) async {
    request.followRedirects = false;
    try {
      return await _http.send(request).timeout(const Duration(seconds: 60));
    } on TimeoutException {
      throw const CloudException('LibrePhotos timed out.', retryable: true);
    } on http.ClientException {
      throw const CloudException(
        'Cannot reach LibrePhotos. Check your server address and network.',
        retryable: true,
      );
    }
  }

  Future<http.StreamedResponse> send(
    LibrePhotosAccount user,
    http.BaseRequest Function() make,
  ) async {
    final auth = await headers(user);
    var response = await _send(make()..headers.addAll(auth));
    if (response.statusCode == 401) {
      await response.stream.drain<void>();
      if (auth['Authorization'] == 'Bearer ${user._access}') await _renew(user);
      response = await _send(make()..headers.addAll(await headers(user)));
    }
    await _check(response);
    return response;
  }

  Future<void> _check(http.StreamedResponse response) async {
    final code = response.statusCode;
    if (code >= 200 && code < 300) return;
    await response.stream.drain<void>().timeout(const Duration(seconds: 30));
    throw CloudException(
      switch (code) {
        401 => 'Reconnect your LibrePhotos account.',
        403 =>
          'LibrePhotos denied this action. Check account permissions and server settings.',
        404 => 'LibrePhotos could not find this item or endpoint.',
        301 ||
        302 ||
        307 ||
        308 => 'Use the final HTTPS address of your LibrePhotos server.',
        _ => 'LibrePhotos returned HTTP $code.',
      },
      statusCode: code,
      retryable: code >= 500 || code == 429,
    );
  }

  Future<dynamic> _decode(http.StreamedResponse response) async {
    await _check(response);
    final body = await response.stream.bytesToString().timeout(
      const Duration(seconds: 60),
    );
    return body.isEmpty ? <String, dynamic>{} : jsonDecode(body);
  }

  Future<dynamic> api(
    LibrePhotosAccount user,
    String path, {
    Map<String, String>? query,
    String method = 'GET',
    Json? body,
  }) async {
    final response = await send(user, () {
      final req = http.Request(method, url(user.server, 'api/$path', query));
      if (body != null) {
        req.headers['Content-Type'] = 'application/json';
        req.body = jsonEncode(body);
      }
      return req;
    });
    return _decode(response);
  }

  Future<Json> form(
    LibrePhotosAccount user,
    String path,
    Map<String, String> fields, {
    List<int>? chunk,
    String? name,
    int offset = 0,
    int size = 0,
  }) async {
    final response = await send(user, () {
      final req = http.MultipartRequest('POST', url(user.server, 'api/$path'))
        ..fields.addAll(fields);
      if (chunk != null) {
        req.headers['Content-Range'] =
            'bytes $offset-${offset + chunk.length - 1}/$size';
        req.files.add(
          http.MultipartFile.fromBytes('file', chunk, filename: name),
        );
      }
      return req;
    });
    return await _decode(response) as Json;
  }

  Future<http.StreamedResponse> media(
    LibrePhotosAccount user,
    String path, {
    bool original = false,
  }) => send(
    user,
    () => http.Request(
      'GET',
      url(user.server, 'media/$path', original ? {'original': '1'} : null),
    ),
  );
}
