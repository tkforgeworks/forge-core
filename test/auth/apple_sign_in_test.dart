import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart' show AppLifecycleState;
import 'package:flutter_test/flutter_test.dart';
import 'package:forge_core/forge_core.dart';
import 'package:forge_core/src/auth/apple_id_token_source.dart';
import 'package:forge_core/src/auth/forge_auth.dart';
import 'package:forge_core/src/auth/google_id_token_source.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:sign_in_with_apple/sign_in_with_apple.dart';
import 'package:supabase_flutter/supabase_flutter.dart' as sb;

const _redirect = 'https://example.com/apps/demo/auth/';

/// A token source a test scripts: hand back a token, or throw.
class _FakeApple implements AppleIdTokenSource {
  _FakeApple({this.token, this.failure});
  final AppleIdToken? token;
  final AppleIdTokenException? failure;
  var calls = 0;

  @override
  Future<AppleIdToken> idToken() async {
    calls++;
    if (failure != null) throw failure!;
    return token!;
  }
}

class _FakeGoogleSource implements GoogleIdTokenSource {
  @override
  Future<GoogleIdToken> idToken() async => const GoogleIdToken('google.id');

  @override
  Future<void> signOut() async {}
}

const _token = AppleIdToken(
  'apple.id.token',
  rawNonce: 'raw-nonce',
  authorizationCode: 'auth-code',
);

class _MemoryStorage extends sb.GotrueAsyncStorage {
  final _items = <String, String>{};

  @override
  Future<String?> getItem({required String key}) async => _items[key];

  @override
  Future<void> setItem({required String key, required String value}) async =>
      _items[key] = value;

  @override
  Future<void> removeItem({required String key}) async => _items.remove(key);
}

Map<String, dynamic> _identity(String provider, {String? email}) => {
  'id': 'id-$provider',
  'user_id': 'user-1',
  'identity_id': 'link-$provider',
  'provider': provider,
  'identity_data': {'email': ?email},
};

Map<String, dynamic> _user(List<Map<String, dynamic>> identities) => {
  'id': 'user-1',
  'aud': 'authenticated',
  'app_metadata': <String, dynamic>{},
  'user_metadata': <String, dynamic>{},
  'created_at': '2026-10-01T08:30:00Z',
  'email': 'tim@privaterelay.appleid.com',
  'email_confirmed_at': '2026-10-18T12:00:00Z',
  'identities': identities,
};

Map<String, dynamic> _session(List<Map<String, dynamic>> identities) => {
  'access_token': 'access',
  'token_type': 'bearer',
  'expires_in': 3600,
  'refresh_token': 'refresh',
  'user': _user(identities),
};

final _appleOnly = [_identity('apple', email: 'tim@privaterelay.appleid.com')];
final _emailOnly = [_identity('email', email: 'tim@example.com')];
final _emailAndApple = [..._emailOnly, ..._appleOnly];

const _appleAuthorizeUrl = 'https://appleid.apple.com/auth/authorize?x=1';

void main() {
  group('PluginAppleIdTokenSource', () {
    test(
      'sends Apple the SHA-256 of a fresh nonce and returns the raw one',
      () async {
        final sentNonces = <String?>[];
        List<AppleIDAuthorizationScopes>? sentScopes;
        final source = PluginAppleIdTokenSource(
          request: ({required scopes, nonce}) async {
            sentScopes = scopes;
            sentNonces.add(nonce);
            return const AuthorizationCredentialAppleID(
              userIdentifier: 'apple-user',
              givenName: 'Tim',
              familyName: 'K',
              authorizationCode: 'auth-code',
              email: null,
              identityToken: 'apple.id.token',
              state: null,
            );
          },
        );
        final first = await source.idToken();
        final second = await source.idToken();
        expect(first.idToken, 'apple.id.token');
        expect(first.authorizationCode, 'auth-code');
        expect(first.givenName, 'Tim');
        expect(first.familyName, 'K');
        expect(
          sentNonces.first,
          PluginGoogleIdTokenSource.sha256Hex(first.rawNonce),
        );
        expect(sentNonces.first, isNot(first.rawNonce));
        expect(first.rawNonce, isNot(second.rawNonce)); // one per attempt
        expect(sentScopes, [
          AppleIDAuthorizationScopes.email,
          AppleIDAuthorizationScopes.fullName,
        ]);
      },
    );

    test('no identity token is an unknown failure', () async {
      final source = PluginAppleIdTokenSource(
        request: ({required scopes, nonce}) async =>
            const AuthorizationCredentialAppleID(
              userIdentifier: null,
              givenName: null,
              familyName: null,
              authorizationCode: 'auth-code',
              email: null,
              identityToken: null,
              state: null,
            ),
      );
      await expectLater(
        source.idToken(),
        throwsA(
          isA<AppleIdTokenException>().having(
            (e) => e.code,
            'code',
            AppleIdTokenFailure.unknown,
          ),
        ),
      );
    });

    test('plugin errors are mapped', () async {
      AppleIdTokenFailure map(SignInWithAppleException e) =>
          PluginAppleIdTokenSource.mapException(e).code;
      SignInWithAppleException auth(AuthorizationErrorCode code) =>
          SignInWithAppleAuthorizationException(code: code, message: 'm');

      expect(
        map(auth(AuthorizationErrorCode.canceled)),
        AppleIdTokenFailure.cancelled,
      );
      expect(
        map(auth(AuthorizationErrorCode.notHandled)),
        AppleIdTokenFailure.unavailable,
      );
      expect(
        map(auth(AuthorizationErrorCode.notInteractive)),
        AppleIdTokenFailure.unavailable,
      );
      expect(
        // 1000: a missing entitlement, or simply no Apple ID on the device.
        map(auth(AuthorizationErrorCode.unknown)),
        AppleIdTokenFailure.unknown,
      );
      expect(
        map(auth(AuthorizationErrorCode.failed)),
        AppleIdTokenFailure.unknown,
      );
      expect(
        map(auth(AuthorizationErrorCode.invalidResponse)),
        AppleIdTokenFailure.unknown,
      );
      expect(
        map(const SignInWithAppleNotSupportedException(message: 'no')),
        AppleIdTokenFailure.unavailable,
      );
      expect(
        map(const SignInWithAppleCredentialsException(message: 'no')),
        AppleIdTokenFailure.unknown,
      );

      final source = PluginAppleIdTokenSource(
        request: ({required scopes, nonce}) async =>
            throw auth(AuthorizationErrorCode.canceled),
      );
      await expectLater(
        source.idToken(),
        throwsA(
          isA<AppleIdTokenException>().having(
            (e) => e.code,
            'code',
            AppleIdTokenFailure.cancelled,
          ),
        ),
      );
    });
  });

  late List<http.Request> requests;
  setUp(() => requests = []);

  sb.GoTrueClient client((int, Object) Function(http.Request r) handler) =>
      sb.GoTrueClient(
        url: 'https://abc.supabase.co/auth/v1',
        autoRefreshToken: false,
        asyncStorage: _MemoryStorage(),
        httpClient: MockClient((request) async {
          requests.add(request);
          final (status, body) = handler(request);
          return http.Response(
            jsonEncode(body),
            status,
            headers: {'content-type': 'application/json'},
          );
        }),
      );

  Map<String, dynamic> body(http.Request r) =>
      jsonDecode(r.body) as Map<String, dynamic>;

  group('native (iOS and macOS)', () {
    SupabaseForgeAuth auth(
      (int, Object) Function(http.Request r) handler, {
      AppleIdTokenSource? apple,
      TargetPlatform platform = TargetPlatform.iOS,
    }) {
      final a = SupabaseForgeAuth(
        client(handler),
        apple: apple,
        platform: platform,
        launchUrl: (_) async => fail('the native path opens no browser'),
      );
      addTearDown(a.dispose);
      return a;
    }

    (int, Object) ok(http.Request r) => switch (r.method) {
      'PUT' => (200, _user(_appleOnly)),
      _ => (200, _session(_appleOnly)),
    };

    test('exchanges the identity token and raw nonce for a session', () async {
      final a = auth(ok, apple: _FakeApple(token: _token));
      final result = await a.signInWithApple();
      expect(result, isA<ForgeAuthSuccess>());
      expect(
        (result as ForgeAuthSuccess).session.has(ForgeIdentityProvider.apple),
        isTrue,
      );
      final r = requests.single;
      expect(r.url.path, endsWith('/token'));
      expect(r.url.queryParameters['grant_type'], 'id_token');
      expect(body(r)['provider'], 'apple');
      expect(body(r)['id_token'], 'apple.id.token');
      expect(body(r)['nonce'], 'raw-nonce');
      expect(a.current.isSignedIn, isTrue);
    });

    test('macOS takes the native path too', () async {
      final a = auth(
        ok,
        apple: _FakeApple(token: _token),
        platform: TargetPlatform.macOS,
      );
      expect(await a.signInWithApple(), isA<ForgeAuthSuccess>());
      expect(requests.single.url.queryParameters['grant_type'], 'id_token');
    });

    test('saves the name Apple sends on the first sign-in', () async {
      final a = auth(
        ok,
        apple: _FakeApple(
          token: const AppleIdToken(
            'apple.id.token',
            rawNonce: 'raw-nonce',
            authorizationCode: 'auth-code',
            givenName: ' Tim ',
            familyName: 'Klimpel',
          ),
        ),
      );
      expect(await a.signInWithApple(), isA<ForgeAuthSuccess>());
      final put = requests.last;
      expect(put.method, 'PUT');
      expect(put.url.path, endsWith('/user'));
      expect(put.headers['Authorization'], 'Bearer access');
      expect(body(put)['data'], {
        'full_name': 'Tim Klimpel',
        'given_name': 'Tim',
        'family_name': 'Klimpel',
      });
    });

    test('only the name parts Apple sent are saved', () async {
      final a = auth(
        ok,
        apple: _FakeApple(
          token: const AppleIdToken(
            't',
            rawNonce: 'n',
            authorizationCode: 'c',
            givenName: 'Tim',
            familyName: '',
          ),
        ),
      );
      await a.signInWithApple();
      expect(body(requests.last)['data'], {
        'full_name': 'Tim',
        'given_name': 'Tim',
      });
    });

    test('a failed name update still signs in', () async {
      final a = auth(
        (r) => r.method == 'PUT'
            ? (500, {'error_code': 'unexpected_failure', 'msg': 'boom'})
            : (200, _session(_appleOnly)),
        apple: _FakeApple(
          token: const AppleIdToken(
            't',
            rawNonce: 'n',
            authorizationCode: 'c',
            givenName: 'Tim',
            familyName: 'Klimpel',
          ),
        ),
      );
      expect(await a.signInWithApple(), isA<ForgeAuthSuccess>());
      expect(requests.map((r) => r.method), ['POST', 'PUT']);
      expect(a.current.isSignedIn, isTrue);
    });

    test('no name (every later sign-in) means no update', () async {
      final a = auth(ok, apple: _FakeApple(token: _token));
      await a.signInWithApple();
      expect(requests.map((r) => r.method), ['POST']);
    });

    test('a cancelled sheet is a cancellation, before any request', () async {
      final a = auth(
        ok,
        apple: _FakeApple(
          failure: const AppleIdTokenException(
            AppleIdTokenFailure.cancelled,
            'canceled',
          ),
        ),
      );
      expect(await a.signInWithApple(), const ForgeAuthCancelled());
      expect(requests, isEmpty);
    });

    test('plugin failures map to existing errors', () async {
      Future<ForgeAuthResult> run(AppleIdTokenFailure code) => auth(
        ok,
        apple: _FakeApple(failure: AppleIdTokenException(code, code.name)),
      ).signInWithApple();
      expect(
        await run(AppleIdTokenFailure.misconfigured),
        const ForgeAuthFailure(ForgeAuthError.misconfigured, 'misconfigured'),
      );
      expect(
        await run(AppleIdTokenFailure.unavailable),
        const ForgeAuthFailure(ForgeAuthError.unknown, 'unavailable'),
      );
      expect(
        await run(AppleIdTokenFailure.unknown),
        const ForgeAuthFailure(ForgeAuthError.unknown, 'unknown'),
      );
      expect(requests, isEmpty);
    });

    test('a backend rejection is a failure with the backend message', () async {
      final a = auth(
        (_) => (400, {'error_code': 'bad_id_token', 'msg': 'Bad ID token'}),
        apple: _FakeApple(token: _token),
      );
      final result = await a.signInWithApple();
      expect((result as ForgeAuthFailure).error, ForgeAuthError.unknown);
      expect(result.message, contains('Bad ID token'));
    });

    test('Apple off in the build is misconfigured, before any UI', () async {
      final a = auth(ok);
      expect(
        ((await a.signInWithApple()) as ForgeAuthFailure).error,
        ForgeAuthError.misconfigured,
      );
      expect(requests, isEmpty);
    });

    group('linkApple', () {
      (int, Object) Function(http.Request) linking((int, Object) link) =>
          (r) => r.url.queryParameters['grant_type'] == 'password'
          ? (200, _session(_emailOnly))
          : link;

      test('needs a session first, before showing any sheet', () async {
        final apple = _FakeApple(token: _token);
        final r = await auth(ok, apple: apple).linkApple();
        expect((r as ForgeAuthFailure).error, ForgeAuthError.sessionMissing);
        expect(apple.calls, 0);
        expect(requests, isEmpty);
      });

      test('posts the identity token as a link on the session', () async {
        final a = auth(
          linking((200, _session(_emailAndApple))),
          apple: _FakeApple(token: _token),
        );
        await a.signInWithEmail('tim@example.com', 'hunter22');
        final r = await a.linkApple();
        expect(
          (r as ForgeAuthSuccess).session.has(ForgeIdentityProvider.apple),
          isTrue,
        );
        final link = requests.last;
        expect(link.url.queryParameters['grant_type'], 'id_token');
        expect(link.headers['Authorization'], 'Bearer access');
        expect(body(link)['link_identity'], isTrue);
        expect(body(link)['provider'], 'apple');
        expect(body(link)['nonce'], 'raw-nonce');
      });

      test('an Apple ID that belongs to someone else', () async {
        final a = auth(
          linking((400, {'error_code': 'identity_already_exists', 'msg': 'x'})),
          apple: _FakeApple(token: _token),
        );
        await a.signInWithEmail('tim@example.com', 'hunter22');
        expect(
          ((await a.linkApple()) as ForgeAuthFailure).error,
          ForgeAuthError.identityAlreadyLinked,
        );
      });

      test('Apple off is misconfigured', () async {
        final a = auth(linking((200, _session(_emailAndApple))));
        await a.signInWithEmail('tim@example.com', 'hunter22');
        expect(
          ((await a.linkApple()) as ForgeAuthFailure).error,
          ForgeAuthError.misconfigured,
        );
      });
    });
  });

  group('OAuth (Android)', () {
    late sb.GoTrueClient gotrue;
    late StreamController<AppLifecycleState> lifecycle;
    late StreamController<Uri> links;
    late List<Uri> launched;
    late bool launchResult;

    setUp(() {
      lifecycle = StreamController<AppLifecycleState>.broadcast();
      links = StreamController<Uri>.broadcast();
      launched = [];
      launchResult = true;
      addTearDown(lifecycle.close);
      addTearDown(links.close);
    });

    SupabaseForgeAuth auth(
      (int, Object) Function(http.Request r) handler, {
      AppleIdTokenSource? apple,
      String redirect = _redirect,
    }) {
      gotrue = client(handler);
      final a = SupabaseForgeAuth(
        gotrue,
        apple: apple ?? _FakeApple(),
        emailRedirectUrl: redirect,
        links: links.stream,
        platform: TargetPlatform.android,
        lifecycle: lifecycle.stream,
        launchUrl: (url) async {
          launched.add(url);
          return launchResult;
        },
        oauthGrace: const Duration(milliseconds: 20),
      );
      addTearDown(a.dispose);
      return a;
    }

    (int, Object) ok(http.Request r) =>
        switch (r.url.queryParameters['grant_type']) {
          'password' => (200, _session(_emailOnly)),
          'pkce' => (200, _session(_emailAndApple)),
          _ when r.url.path.endsWith('/user/identities/authorize') => (
            200,
            {'url': _appleAuthorizeUrl},
          ),
          _ => (200, _session(_appleOnly)),
        };

    /// The browser tab is open and the attempt is listening.
    Future<void> opened() async {
      while (launched.isEmpty) {
        await Future<void>.delayed(Duration.zero);
      }
      await pumpEventQueue();
    }

    /// What supabase_flutter does with a redirect that opens the app: the
    /// same link reaches [links], it exchanges the code (or reports the
    /// error on the auth stream), and the app comes back to the foreground.
    Future<void> redirect(String query) async {
      final uri = Uri.parse('$_redirect?$query');
      links.add(uri);
      lifecycle.add(AppLifecycleState.resumed);
      try {
        await gotrue.getSessionFromUrl(uri);
      } on sb.AuthException catch (e, st) {
        // ignore: invalid_use_of_internal_member
        gotrue.notifyException(e, st);
      }
    }

    test('opens Supabase\'s Apple page and waits for the session', () async {
      final a = auth(ok);
      final pending = a.signInWithApple();
      await opened();
      final url = launched.single;
      expect(url.path, endsWith('/auth/v1/authorize'));
      expect(url.queryParameters['provider'], 'apple');
      expect(url.queryParameters['redirect_to'], _redirect);
      expect(url.queryParameters['flow_type'], 'pkce');
      expect(url.queryParameters['code_challenge'], isNotEmpty);
      expect(requests, isEmpty);

      await redirect('code=abc');
      final result = await pending;
      expect(
        (result as ForgeAuthSuccess).session.has(ForgeIdentityProvider.apple),
        isTrue,
      );
      final exchange = requests.single;
      expect(exchange.url.queryParameters['grant_type'], 'pkce');
      expect(body(exchange)['auth_code'], 'abc');
      expect(body(exchange)['code_verifier'], isNotEmpty);
      expect(a.current.isSignedIn, isTrue);
    });

    test('returning to the app without a redirect is a cancellation', () async {
      final a = auth(ok);
      final pending = a.signInWithApple();
      await opened();
      lifecycle.add(AppLifecycleState.inactive);
      lifecycle.add(AppLifecycleState.resumed);
      expect(await pending, const ForgeAuthCancelled());
      expect(a.current.isSignedIn, isFalse);
    });

    test('a redirect that lands after the resume still counts', () async {
      final a = auth(ok);
      final pending = a.signInWithApple();
      await opened();
      lifecycle.add(AppLifecycleState.resumed);
      final uri = Uri.parse('$_redirect?code=abc');
      links.add(uri);
      // Slower than the grace period: the redirect stopped the clock.
      await Future<void>.delayed(const Duration(milliseconds: 60));
      await gotrue.getSessionFromUrl(uri);
      expect(await pending, isA<ForgeAuthSuccess>());
    });

    test('the state from before the attempt is not its outcome', () async {
      final a = auth(ok);
      await a.signInWithEmail('tim@example.com', 'hunter22');
      // The auth stream replays that signedIn to every new listener.
      final pending = a.signInWithApple();
      await opened();
      lifecycle.add(AppLifecycleState.resumed);
      expect(await pending, const ForgeAuthCancelled());
    });

    test('an error redirect is a failure with its description', () async {
      final a = auth(ok);
      final pending = a.signInWithApple();
      await opened();
      await redirect(
        'error=server_error&error_code=unexpected_failure'
        '&error_description=Unable+to+exchange+external+code',
      );
      expect(
        await pending,
        const ForgeAuthFailure(
          ForgeAuthError.unknown,
          'Unable to exchange external code',
        ),
      );
    });

    test('cancelling on Apple\'s page comes back as a cancellation', () async {
      for (final error in ['access_denied', 'user_cancelled_authorize']) {
        final a = auth(ok);
        final pending = a.signInWithApple();
        await opened();
        await redirect('error=$error&error_description=cancelled');
        expect(await pending, const ForgeAuthCancelled(), reason: error);
        launched.clear();
      }
    });

    test('a known error_code maps to its error', () async {
      expect(
        SupabaseForgeAuth.oauthFailure(
          const sb.AuthException(
            'Unverified email with apple',
            code: 'server_error',
            statusCode: 'provider_disabled',
          ),
        ),
        const ForgeAuthFailure(
          ForgeAuthError.misconfigured,
          'Unverified email with apple',
        ),
      );
      expect(
        SupabaseForgeAuth.oauthFailure(
          sb.AuthRetryableFetchException(message: 'offline'),
        ),
        const ForgeAuthFailure(ForgeAuthError.network, 'offline'),
      );
    });

    test('Apple off, or no redirect URL, is misconfigured', () async {
      final off = SupabaseForgeAuth(
        client(ok),
        platform: TargetPlatform.android,
        emailRedirectUrl: _redirect,
        lifecycle: lifecycle.stream,
        launchUrl: (url) async => fail('nothing to open'),
      );
      expect(
        ((await off.signInWithApple()) as ForgeAuthFailure).error,
        ForgeAuthError.misconfigured,
      );
      final noRedirect = auth(ok, redirect: '');
      expect(
        ((await noRedirect.signInWithApple()) as ForgeAuthFailure).error,
        ForgeAuthError.misconfigured,
      );
      expect(launched, isEmpty);
      expect(requests, isEmpty);
    });

    test('a browser that will not open is a failure', () async {
      launchResult = false;
      final result = await auth(ok).signInWithApple();
      expect((result as ForgeAuthFailure).error, ForgeAuthError.unknown);
    });

    group('linkApple', () {
      test('needs a session first, before opening anything', () async {
        final r = await auth(ok).linkApple();
        expect((r as ForgeAuthFailure).error, ForgeAuthError.sessionMissing);
        expect(launched, isEmpty);
        expect(requests, isEmpty);
      });

      test(
        'asks Supabase for the link URL and waits for the identity',
        () async {
          final a = auth(ok);
          await a.signInWithEmail('tim@example.com', 'hunter22');
          requests.clear();
          final pending = a.linkApple();
          await opened();
          final authorize = requests.single;
          expect(authorize.method, 'GET');
          expect(authorize.url.path, endsWith('/user/identities/authorize'));
          expect(authorize.url.queryParameters['provider'], 'apple');
          expect(authorize.url.queryParameters['redirect_to'], _redirect);
          expect(authorize.url.queryParameters['skip_http_redirect'], 'true');
          expect(authorize.headers['Authorization'], 'Bearer access');
          expect(launched.single, Uri.parse(_appleAuthorizeUrl));

          await redirect('code=xyz');
          final r = await pending;
          final session = (r as ForgeAuthSuccess).session;
          expect(session.has(ForgeIdentityProvider.apple), isTrue);
          expect(session.has(ForgeIdentityProvider.email), isTrue);
        },
      );

      test('an Apple ID that belongs to someone else', () async {
        final a = auth(ok);
        await a.signInWithEmail('tim@example.com', 'hunter22');
        final pending = a.linkApple();
        await opened();
        await redirect(
          'error=server_error&error_code=identity_already_exists'
          '&error_description=Identity+is+already+linked+to+another+user',
        );
        expect(
          await pending,
          const ForgeAuthFailure(
            ForgeAuthError.identityAlreadyLinked,
            'Identity is already linked to another user',
          ),
        );
      });

      test('returning without a redirect is a cancellation', () async {
        final a = auth(ok);
        await a.signInWithEmail('tim@example.com', 'hunter22');
        final pending = a.linkApple();
        await opened();
        lifecycle.add(AppLifecycleState.resumed);
        expect(await pending, const ForgeAuthCancelled());
      });

      test('Apple off is misconfigured', () async {
        final off = SupabaseForgeAuth(
          client(ok),
          platform: TargetPlatform.android,
          emailRedirectUrl: _redirect,
          lifecycle: lifecycle.stream,
          launchUrl: (url) async => fail('nothing to open'),
        );
        await off.signInWithEmail('tim@example.com', 'hunter22');
        expect(
          ((await off.linkApple()) as ForgeAuthFailure).error,
          ForgeAuthError.misconfigured,
        );
      });
    });
  });

  group('Apple token hand-off for revocation (FC-15)', () {
    late List<Map<String, String>> handed;
    late List<String?> logs;
    late StreamController<AppLifecycleState> lifecycle;
    late StreamController<Uri> links;
    late sb.GoTrueClient gotrue;
    late List<Uri> launched;
    Object? storeFailure;

    setUp(() {
      handed = [];
      logs = [];
      launched = [];
      storeFailure = null;
      lifecycle = StreamController<AppLifecycleState>.broadcast();
      links = StreamController<Uri>.broadcast();
      addTearDown(lifecycle.close);
      addTearDown(links.close);
      final print = debugPrint;
      debugPrint = (message, {wrapWidth}) => logs.add(message);
      addTearDown(() => debugPrint = print);
    });

    /// [providerRefresh] is what GoTrue's PKCE exchange returns as
    /// `provider_refresh_token` (Apple's refresh token).
    (int, Object) handler(http.Request r, {String? providerRefresh}) =>
        switch (r.url.queryParameters['grant_type']) {
          'password' => (200, _session(_emailOnly)),
          'pkce' => (
            200,
            {
              ..._session(_emailAndApple),
              'provider_token': 'apple-access',
              'provider_refresh_token': ?providerRefresh,
            },
          ),
          _ when r.url.path.endsWith('/user/identities/authorize') => (
            200,
            {'url': _appleAuthorizeUrl},
          ),
          _ => (200, _session(_appleOnly)),
        };

    SupabaseForgeAuth auth({
      TargetPlatform platform = TargetPlatform.iOS,
      AppleIdTokenSource? apple,
      String? providerRefresh = 'apple-refresh',
    }) {
      gotrue = client((r) => handler(r, providerRefresh: providerRefresh));
      final a = SupabaseForgeAuth(
        gotrue,
        google: _FakeGoogleSource(),
        apple: apple ?? _FakeApple(token: _token),
        emailRedirectUrl: _redirect,
        links: links.stream,
        platform: platform,
        lifecycle: lifecycle.stream,
        launchUrl: (url) async {
          launched.add(url);
          return true;
        },
        storeAppleToken: (body) async {
          handed.add(body);
          if (storeFailure != null) throw storeFailure!;
        },
      );
      addTearDown(a.dispose);
      return a;
    }

    Future<ForgeAuthResult> viaOAuth(
      SupabaseForgeAuth a,
      Future<ForgeAuthResult> Function() start,
    ) async {
      final pending = start();
      while (launched.isEmpty) {
        await Future<void>.delayed(Duration.zero);
      }
      await pumpEventQueue();
      final uri = Uri.parse('$_redirect?code=abc');
      links.add(uri);
      await gotrue.getSessionFromUrl(uri);
      final result = await pending;
      await pumpEventQueue();
      return result;
    }

    test('native sign-in hands over the authorization code', () async {
      expect(await auth().signInWithApple(), isA<ForgeAuthSuccess>());
      await pumpEventQueue();
      expect(handed, [
        {'clientKind': 'native', 'authorizationCode': 'auth-code'},
      ]);
    });

    test('native linking hands it over too', () async {
      final a = auth();
      await a.signInWithEmail('tim@example.com', 'hunter22');
      expect(await a.linkApple(), isA<ForgeAuthSuccess>());
      await pumpEventQueue();
      expect(handed, [
        {'clientKind': 'native', 'authorizationCode': 'auth-code'},
      ]);
    });

    test(
      'OAuth sign-in hands over the session\'s provider refresh token',
      () async {
        final a = auth(platform: TargetPlatform.android);
        expect(await viaOAuth(a, a.signInWithApple), isA<ForgeAuthSuccess>());
        expect(handed, [
          {'clientKind': 'oauth', 'refreshToken': 'apple-refresh'},
        ]);
      },
    );

    test('OAuth linking hands it over too', () async {
      final a = auth(platform: TargetPlatform.android);
      await a.signInWithEmail('tim@example.com', 'hunter22');
      expect(await viaOAuth(a, a.linkApple), isA<ForgeAuthSuccess>());
      expect(handed, [
        {'clientKind': 'oauth', 'refreshToken': 'apple-refresh'},
      ]);
    });

    test('no provider refresh token: nothing handed over, logged', () async {
      final a = auth(platform: TargetPlatform.android, providerRefresh: null);
      expect(await viaOAuth(a, a.signInWithApple), isA<ForgeAuthSuccess>());
      expect(handed, isEmpty);
      expect(logs.single, contains('no Apple refresh token'));
    });

    test(
      'a failed hand-off never fails the sign-in; logs the type only',
      () async {
        storeFailure = StateError('server said auth-code was bad');
        expect(await auth().signInWithApple(), isA<ForgeAuthSuccess>());
        await pumpEventQueue();
        expect(handed, hasLength(1));
        expect(logs, [
          'forge_core: storing the Apple token for revocation failed '
              '(StateError)',
        ]);
      },
    );

    test('not for Google, email, or an Apple attempt that failed', () async {
      final a = auth(
        apple: _FakeApple(
          failure: const AppleIdTokenException(
            AppleIdTokenFailure.cancelled,
            'canceled',
          ),
        ),
      );
      await a.signInWithEmail('tim@example.com', 'hunter22');
      await a.signInWithGoogle();
      expect(await a.signInWithApple(), const ForgeAuthCancelled());
      expect(await a.linkApple(), const ForgeAuthCancelled());
      await pumpEventQueue();
      expect(handed, isEmpty);
    });
  });

  test('changes drops auth-stream errors and keeps going', () async {
    final gotrue = client((_) => (200, _session(_emailOnly)));
    final a = SupabaseForgeAuth(gotrue);
    addTearDown(a.dispose);
    final states = <ForgeAuthState>[];
    final errors = <Object>[];
    final logs = <String?>[];
    final print = debugPrint;
    debugPrint = (message, {wrapWidth}) => logs.add(message);
    addTearDown(() => debugPrint = print);
    final sub = a.changes.listen(states.add, onError: errors.add);
    addTearDown(sub.cancel);
    await pumpEventQueue();

    // What supabase_flutter does with an `error=` redirect.
    // ignore: invalid_use_of_internal_member
    gotrue.notifyException(
      const sb.AuthException(
        'secret-looking message',
        code: 'server_error',
        statusCode: 'identity_already_exists',
      ),
    );
    await pumpEventQueue();
    await a.signInWithEmail('tim@example.com', 'hunter22');
    await pumpEventQueue();

    expect(errors, isEmpty);
    expect(states.map((s) => s.event), [
      ForgeAuthEvent.initial,
      ForgeAuthEvent.signedIn,
    ]);
    expect(logs, [
      'forge_core: auth stream error AuthException '
          'code=server_error status=identity_already_exists',
    ]);
  });

  test('Supabase\'s "apple" identities are Apple', () {
    expect(
      ForgeIdentityProvider.fromName('apple'),
      ForgeIdentityProvider.apple,
    );
    expect(
      ForgeIdentityProvider.fromName('Apple'),
      ForgeIdentityProvider.apple,
    );
  });

  test('isOAuthCallback spots codes and errors, not mail links', () {
    bool callback(String query) =>
        SupabaseForgeAuth.isOAuthCallback(Uri.parse('$_redirect?$query'));
    expect(callback('code=abc'), isTrue);
    expect(callback('error=access_denied'), isTrue);
    expect(callback('error_description=x'), isTrue);
    expect(callback('token_hash=t&type=signup'), isFalse);
    expect(
      SupabaseForgeAuth.isOAuthCallback(Uri.parse('$_redirect#error=x')),
      isTrue,
    );
  });
}
