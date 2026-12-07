import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart'
    show AppLifecycleListener, AppLifecycleState;
import 'package:supabase_flutter/supabase_flutter.dart' as sb;
import 'package:url_launcher/url_launcher.dart' as launcher;

import 'apple_id_token_source.dart';
import 'forge_auth_result.dart';
import 'forge_session.dart';
import 'google_id_token_source.dart';

/// Session state, sign-in, linking and sign-out, in plain types. Apps wrap
/// [changes] in their state layer (a Riverpod `StreamProvider`, say) and
/// never touch Supabase.
///
/// Every call returns a [ForgeAuthResult] and never throws. The production
/// implementation is [SupabaseForgeAuth]; `package:forge_core/testing.dart`
/// has a fake for app tests.
abstract class ForgeAuth {
  /// The state right now.
  ForgeAuthState get current;

  /// Emits [current] first, then every change. A broadcast stream: listen
  /// from as many places as you like. It never emits an error: failures
  /// (a rejected OAuth redirect, a failed token refresh) are reported by the
  /// call that caused them, or not at all, so a listener needs no `onError`.
  Stream<ForgeAuthState> get changes;

  /// Native Google sign-in: the account picker, then the ID token exchanged
  /// with Supabase. Never throws; every outcome is a [ForgeAuthResult].
  Future<ForgeAuthResult> signInWithGoogle();

  /// Sign in with Apple. On iOS and macOS it is Apple's native sheet and
  /// the identity token exchanged with Supabase, like Google. Elsewhere
  /// (Android) it is Supabase's OAuth flow in a browser tab, and the call
  /// waits for the outcome: [ForgeAuthSuccess] once the redirect has
  /// brought the session back, [ForgeAuthCancelled] when the user returns
  /// to the app without signing in. Needs `FORGE_APPLE_SIGN_IN` (otherwise
  /// [ForgeAuthError.misconfigured] before any UI). Never throws.
  Future<ForgeAuthResult> signInWithApple();

  /// Creates an email/password account. With confirmation required (every
  /// tkforgeworks project) the result is [ForgeAuthEmailSent] and the
  /// session arrives through [changes] once the link is opened on this
  /// device; an existing address is [ForgeAuthError.emailTaken].
  Future<ForgeAuthResult> signUpWithEmail(String email, String password);

  /// Email/password sign-in. An unconfirmed account is
  /// [ForgeAuthError.emailNotConfirmed]: offer [resendConfirmation].
  Future<ForgeAuthResult> signInWithEmail(String email, String password);

  /// Sends the confirmation mail again.
  Future<ForgeAuthResult> resendConfirmation(String email);

  /// Sends a password-reset link. Opening it on this device signs the user
  /// in with a [ForgeAuthEvent.passwordRecovery] state; the app then shows
  /// its set-password screen and calls [updatePassword].
  Future<ForgeAuthResult> sendPasswordReset(String email);

  /// Sets a new password for the signed-in user (after a reset link, or to
  /// add a password to a Google-only account; [setPassword] is the same
  /// call under the name the account page uses).
  Future<ForgeAuthResult> updatePassword(String newPassword);

  /// Adds email/password sign-in to a Google-only account. The account's
  /// email is already known, so this is [updatePassword].
  Future<ForgeAuthResult> setPassword(String password);

  /// Attaches the Google account the user picks to the signed-in account,
  /// natively. [ForgeAuthError.identityAlreadyLinked] when that Google
  /// account belongs to someone else; needs "Allow manual linking" on the
  /// Supabase project. On success [changes] emits `userUpdated` with the
  /// new identity list.
  Future<ForgeAuthResult> linkGoogle();

  /// Attaches the user's Apple ID to the signed-in account: natively on iOS
  /// and macOS, through Supabase's OAuth flow elsewhere (awaited the same
  /// way as [signInWithApple]). Same preconditions and errors as
  /// [linkGoogle]; on success [changes] emits the new identity list.
  Future<ForgeAuthResult> linkApple();

  /// Removes one sign-in method. Refused as [ForgeAuthError.lastSignInMethod]
  /// when it is the only one, before any request.
  Future<ForgeAuthResult> unlinkIdentity(ForgeIdentity identity);

  /// Ends the session on this device, or on every device with [everywhere]
  /// (account deletion uses that). Never touches the app's own storage.
  Future<void> signOut({bool everywhere = false});

  /// Completes a confirmation or reset mail link that opened the app
  /// (FC-13): the templates link to the app's redirect URL with
  /// `token_hash` and `type`, and this verifies the token with the server.
  /// Null when [link] carries no token (a link this package did not make);
  /// otherwise the result, which on success also reaches [changes] as
  /// `signedIn` or `passwordRecovery`, and on failure as
  /// [ForgeAuthEvent.mailLinkFailed]. The production implementation calls
  /// this itself for every incoming link, so apps only need it in tests or
  /// when they route links by hand.
  Future<ForgeAuthResult?> handleLink(Uri link);
}

/// The token a mail link carries, when it is one of ours (FC-13):
/// `?token_hash=…&type=signup|recovery|email_change|magiclink|…`, appended
/// to the app's redirect URL by `supabase/templates/*.html`.
@immutable
class ForgeMailLink {
  const ForgeMailLink({required this.tokenHash, required this.type});

  /// Null when [uri] has no token hash and type.
  static ForgeMailLink? parse(Uri uri) {
    final tokenHash = uri.queryParameters['token_hash'];
    final type = uri.queryParameters['type'];
    if (tokenHash == null ||
        tokenHash.isEmpty ||
        type == null ||
        type.isEmpty) {
      return null;
    }
    return ForgeMailLink(tokenHash: tokenHash, type: type);
  }

  final String tokenHash;

  /// Supabase's verification type, as the template wrote it.
  final String type;

  /// A password-reset link: verifying it yields `passwordRecovery`.
  bool get isPasswordReset => type == 'recovery';

  @override
  bool operator ==(Object other) =>
      other is ForgeMailLink &&
      other.tokenHash == tokenHash &&
      other.type == type;

  @override
  int get hashCode => Object.hash(tokenHash, type);

  @override
  String toString() => 'ForgeMailLink($type)';
}

/// [ForgeAuth] over a Supabase client. [google] is null when the build has
/// no web client ID, in which case [signInWithGoogle] and [linkGoogle]
/// report [ForgeAuthError.misconfigured]; [apple] likewise for the Apple
/// calls on every platform (Android never asks it for a token, but its
/// presence is what turns Apple on). [emailRedirectUrl] is where
/// confirmation and reset mails, and Apple's OAuth flow, send the user back
/// to (the app's redirect URL).
class SupabaseForgeAuth implements ForgeAuth {
  /// [links] is the stream of URIs that open the app (app_links'
  /// `uriLinkStream`, which on mobile includes the one the app was launched
  /// with); every mail link on it is completed with [handleLink].
  ///
  /// Apple's OAuth flow (everywhere but iOS and macOS) relies on
  /// supabase_flutter's own deep-link handling to exchange the redirect's
  /// `code` for a session (`Supabase.initialize`, as [ForgeCore.initialize]
  /// does); an OAuth redirect on [links] only tells this class the outcome
  /// is on its way. The remaining parameters are seams for tests:
  /// [platform] picks the native or the OAuth path (default: the running
  /// platform), [lifecycle] reports the app returning to the foreground,
  /// [launchUrl] opens the provider's page, [oauthGrace] is how long a
  /// return to the app may precede the redirect before the attempt counts
  /// as cancelled, and [oauthCallbackTimeout] bounds the wait for a session
  /// once the redirect has arrived.
  ///
  /// [storeAppleToken] hands the server what it needs to revoke the user's
  /// Apple tokens when the account is deleted (FC-15): after every
  /// successful Apple sign-in or link it gets
  /// `{clientKind: native, authorizationCode}` (iOS, macOS) or
  /// `{clientKind: oauth, refreshToken}` (the session's provider refresh
  /// token, elsewhere). [ForgeCore] wires it to the `forge-apple-token` Edge
  /// Function. Best effort and not awaited: a failure is logged by type and
  /// never fails the sign-in.
  SupabaseForgeAuth(
    this._auth, {
    this._google,
    this._apple,
    String emailRedirectUrl = '',
    Stream<Uri>? links,
    TargetPlatform? platform,
    Stream<AppLifecycleState>? lifecycle,
    Future<bool> Function(Uri url)? launchUrl,
    this._oauthGrace = const Duration(seconds: 2),
    this._oauthCallbackTimeout = const Duration(seconds: 30),
    this._storeAppleToken,
  }) : assert(
         isValidRedirectUrl(emailRedirectUrl),
         'emailRedirectUrl "$emailRedirectUrl" is not a valid URL. A scheme '
         'may only contain letters, digits, "+", "-" and ".", so an '
         'application id with an underscore cannot be used as is: drop '
         'the underscore (com.example.myapp://auth-callback).',
       ),
       _redirect = emailRedirectUrl.isEmpty ? null : emailRedirectUrl,
       _nativeApple = platform != null
           ? _isApplePlatform(platform)
           : !kIsWeb && _isApplePlatform(defaultTargetPlatform),
       _lifecycle = lifecycle ?? _bindingLifecycle(),
       _launch = launchUrl ?? _launchInBrowser {
    _links = links?.listen((uri) {
      _oauthLink?.call(uri);
      unawaited(handleLink(uri));
    });
  }

  static bool _isApplePlatform(TargetPlatform platform) =>
      platform == TargetPlatform.iOS || platform == TargetPlatform.macOS;

  /// The app's lifecycle as a stream, one [AppLifecycleListener] per
  /// listener.
  static Stream<AppLifecycleState> _bindingLifecycle() => Stream.multi((c) {
    final listener = AppLifecycleListener(onStateChange: c.add);
    c.onCancel = listener.dispose;
  });

  /// What supabase_flutter's `signInWithOAuth` does for every provider but
  /// Google on Android: a Custom Tab (Android) or the browser.
  static Future<bool> _launchInBrowser(Uri url) => launcher.launchUrl(url);

  /// Whether [uri] is an OAuth redirect: a PKCE `code`, or the `error`
  /// GoTrue appends when the provider or the link failed (the parameters
  /// supabase_flutter looks for).
  static bool isOAuthCallback(Uri uri) {
    final fragment = Uri.splitQueryString(uri.fragment);
    bool has(String key) =>
        uri.queryParameters.containsKey(key) || fragment.containsKey(key);
    return has('code') ||
        has('access_token') ||
        has('error') ||
        has('error_code') ||
        has('error_description');
  }

  /// Whether [url] can serve as the mails' redirect: empty (the project's
  /// Site URL), or a URL both Dart and GoTrue can parse. GoTrue silently
  /// falls back to the Site URL for a redirect it cannot parse, even when
  /// the allow list names it, and an Android application id with an
  /// underscore (`com.example.my_app`) is exactly that: `_` is not a scheme
  /// character.
  static bool isValidRedirectUrl(String url) {
    if (url.isEmpty) return true;
    final parsed = Uri.tryParse(url);
    return parsed != null && parsed.hasScheme && parsed.host.isNotEmpty;
  }

  final sb.GoTrueClient _auth;
  final GoogleIdTokenSource? _google;
  final AppleIdTokenSource? _apple;
  final String? _redirect;
  final bool _nativeApple;
  final Stream<AppLifecycleState> _lifecycle;
  final Future<bool> Function(Uri url) _launch;
  final Duration _oauthGrace;
  final Duration _oauthCallbackTimeout;
  final Future<void> Function(Map<String, String> body)? _storeAppleToken;
  StreamSubscription<Uri>? _links;

  /// Set while an Apple OAuth attempt waits, to hear its redirect arrive.
  void Function(Uri uri)? _oauthLink;

  /// States this class adds to Supabase's own: mail links that failed.
  final _extra = StreamController<ForgeAuthState>.broadcast();

  @override
  ForgeAuthState get current => ForgeAuthState(
    event: ForgeAuthEvent.initial,
    session: _session(_auth.currentUser),
  );

  /// Supabase reports some failures as errors on its auth stream (an
  /// `error=` OAuth redirect, a failed refresh). The awaited calls already
  /// turn those into results, so [changes] drops them rather than putting
  /// every app's stream listener into an error state; they are logged.
  @override
  Stream<ForgeAuthState> get changes async* {
    yield current;
    yield* _merge(
      _auth.onAuthStateChange.map(mapState).handleError(logAuthStreamError),
      _extra.stream,
    );
  }

  /// Logs an auth-stream error by type and codes only: messages can echo
  /// request details, so they stay out of the log.
  static void logAuthStreamError(Object error) {
    final detail = error is sb.AuthException
        ? ' code=${error.code} status=${error.statusCode}'
        : '';
    debugPrint('forge_core: auth stream error ${error.runtimeType}$detail');
  }

  /// Stops watching links. Apps live as long as the process; tests call it.
  Future<void> dispose() async {
    await _links?.cancel();
    await _extra.close();
  }

  @override
  Future<ForgeAuthResult?> handleLink(Uri link) async {
    final mail = ForgeMailLink.parse(link);
    if (mail == null) return null;
    final type = _otpType(mail.type);
    final result = type == null
        ? ForgeAuthFailure(
            ForgeAuthError.unknown,
            'unknown mail link type "${mail.type}"',
          )
        : await _guard(() async {
            final response = await _auth.verifyOTP(
              tokenHash: mail.tokenHash,
              type: type,
            );
            return _success(response.user);
          });
    if (result is ForgeAuthFailure && !_extra.isClosed) {
      _extra.add(
        ForgeAuthState(
          event: ForgeAuthEvent.mailLinkFailed,
          session: current.session,
          error: result.error,
        ),
      );
    }
    return result;
  }

  /// The `type` a template wrote → Supabase's. Null for anything else.
  static sb.OtpType? _otpType(String type) => switch (type) {
    'signup' => sb.OtpType.signup,
    'invite' => sb.OtpType.invite,
    'magiclink' => sb.OtpType.magiclink,
    'recovery' => sb.OtpType.recovery,
    'email_change' => sb.OtpType.emailChange,
    'email' => sb.OtpType.email,
    _ => null,
  };

  static Stream<T> _merge<T>(Stream<T> a, Stream<T> b) {
    late final StreamController<T> out;
    StreamSubscription<T>? subA;
    StreamSubscription<T>? subB;
    out = StreamController<T>(
      onListen: () {
        subA = a.listen(out.add, onError: out.addError);
        subB = b.listen(out.add, onError: out.addError);
      },
      onCancel: () => Future.wait([?subA?.cancel(), ?subB?.cancel()]),
    );
    return out.stream;
  }

  @override
  Future<ForgeAuthResult> signInWithGoogle() async {
    final token = await _googleToken();
    if (token is ForgeAuthResult) return token;
    token as GoogleIdToken;
    return _guard(() async {
      final response = await _auth.signInWithIdToken(
        provider: sb.OAuthProvider.google,
        idToken: token.idToken,
        nonce: token.rawNonce,
      );
      return _success(response.user);
    });
  }

  @override
  Future<ForgeAuthResult> linkGoogle() async {
    if (_auth.currentSession == null) {
      return const ForgeAuthFailure(
        ForgeAuthError.sessionMissing,
        'Sign in before linking another method',
      );
    }
    final token = await _googleToken();
    if (token is ForgeAuthResult) return token;
    token as GoogleIdToken;
    return _guard(() async {
      final response = await _auth.linkIdentityWithIdToken(
        provider: sb.OAuthProvider.google,
        idToken: token.idToken,
        nonce: token.rawNonce,
      );
      return _success(response.user);
    });
  }

  @override
  Future<ForgeAuthResult> signInWithApple() async {
    if (_apple == null) return _appleMisconfigured;
    if (!_nativeApple) return _appleOAuth(link: false);
    final token = await _appleToken();
    if (token is ForgeAuthResult) return token;
    token as AppleIdToken;
    final result = await _guard(() async {
      final response = await _auth.signInWithIdToken(
        provider: sb.OAuthProvider.apple,
        idToken: token.idToken,
        nonce: token.rawNonce,
      );
      return _success(response.user);
    });
    if (result is ForgeAuthSuccess) {
      await _saveAppleName(token);
      _handOffNativeCode(token);
    }
    return result;
  }

  @override
  Future<ForgeAuthResult> linkApple() async {
    if (_auth.currentSession == null) {
      return const ForgeAuthFailure(
        ForgeAuthError.sessionMissing,
        'Sign in before linking another method',
      );
    }
    if (_apple == null) return _appleMisconfigured;
    if (!_nativeApple) return _appleOAuth(link: true);
    final token = await _appleToken();
    if (token is ForgeAuthResult) return token;
    token as AppleIdToken;
    final result = await _guard(() async {
      final response = await _auth.linkIdentityWithIdToken(
        provider: sb.OAuthProvider.apple,
        idToken: token.idToken,
        nonce: token.rawNonce,
      );
      return _success(response.user);
    });
    if (result is ForgeAuthSuccess) _handOffNativeCode(token);
    return result;
  }

  void _handOffNativeCode(AppleIdToken token) => _handOffAppleToken({
    'clientKind': 'native',
    'authorizationCode': token.authorizationCode,
  });

  /// Sends [body] to [_storeAppleToken] without waiting. Logs the error
  /// type only: the body holds a code or token.
  void _handOffAppleToken(Map<String, String> body) {
    final store = _storeAppleToken;
    if (store == null) return;
    unawaited(() async {
      try {
        await store(body);
      } catch (e) {
        debugPrint(
          'forge_core: storing the Apple token for revocation failed '
          '(${e.runtimeType})',
        );
      }
    }());
  }

  static const _appleMisconfigured = ForgeAuthFailure(
    ForgeAuthError.misconfigured,
    'Sign in with Apple is not configured for this build',
  );

  /// The Apple identity token, or the [ForgeAuthResult] to return instead.
  Future<Object> _appleToken() async {
    try {
      return await _apple!.idToken();
    } on AppleIdTokenException catch (e) {
      return switch (e.code) {
        AppleIdTokenFailure.cancelled => const ForgeAuthCancelled(),
        AppleIdTokenFailure.misconfigured => ForgeAuthFailure(
          ForgeAuthError.misconfigured,
          e.message,
        ),
        // No Apple-specific value: `googleUnavailable` would be a lie and a
        // new enum value would break apps' exhaustive switches.
        AppleIdTokenFailure.unavailable || AppleIdTokenFailure.unknown =>
          ForgeAuthFailure(ForgeAuthError.unknown, e.message),
      };
    }
  }

  /// Apple sends the user's name only on the first native sign-in to the
  /// app and never puts it in the token, so keep it in the user's metadata
  /// while it is here. Best effort: the sign-in has already succeeded.
  Future<void> _saveAppleName(AppleIdToken token) async {
    final given = token.givenName?.trim() ?? '';
    final family = token.familyName?.trim() ?? '';
    if (given.isEmpty && family.isEmpty) return;
    try {
      await _auth.updateUser(
        sb.UserAttributes(
          data: {
            'full_name': [given, family].where((p) => p.isNotEmpty).join(' '),
            if (given.isNotEmpty) 'given_name': given,
            if (family.isNotEmpty) 'family_name': family,
          },
        ),
      );
    } catch (_) {
      // Losing the name is better than failing a sign-in that worked.
    }
  }

  /// Supabase's Apple OAuth flow, awaited: opens the provider page, then
  /// waits for the session the redirect brings back (supabase_flutter
  /// exchanges its `code` and emits `signedIn`; an `error` redirect arrives
  /// as an error on the same stream). Returning to the app with no redirect
  /// within [_oauthGrace] means the user closed the tab: cancelled.
  Future<ForgeAuthResult> _appleOAuth({required bool link}) async {
    if (_redirect == null) {
      // GoTrue would send the browser to the Site URL, a web page, and the
      // app would never hear back.
      return const ForgeAuthFailure(
        ForgeAuthError.misconfigured,
        'Sign in with Apple outside iOS needs the app\'s redirect URL',
      );
    }
    final outcome = Completer<ForgeAuthResult>();
    void finish(ForgeAuthResult result) {
      if (!outcome.isCompleted) outcome.complete(result);
    }

    // The auth stream replays its latest event to every new listener; that
    // one predates this attempt, so nothing counts until the page is open
    // (the replay is delivered in the first microtask after listening,
    // long before the user can finish on Apple's page).
    var armed = false;
    String? providerRefreshToken;
    Timer? timer;
    var redirected = false;
    final states = _auth.onAuthStateChange.listen(
      (state) {
        if (!armed) return;
        final user = state.session?.user;
        if (user == null) return;
        final done = link
            // The link's code exchange emits `signedIn` (a new session for
            // the same user); accept `userUpdated` too.
            ? (state.event == sb.AuthChangeEvent.signedIn ||
                      state.event == sb.AuthChangeEvent.userUpdated) &&
                  (user.identities ?? const []).any(
                    (i) => i.provider == 'apple',
                  )
            : state.event == sb.AuthChangeEvent.signedIn;
        if (done) {
          providerRefreshToken = state.session?.providerRefreshToken;
          finish(_success(user));
        }
      },
      onError: (Object error) {
        if (armed) finish(oauthFailure(error));
      },
    );
    StreamSubscription<AppLifecycleState>? resumes;
    try {
      final response = link
          ? await _auth.getLinkIdentityUrl(
              sb.OAuthProvider.apple,
              redirectTo: _redirect,
            )
          : await _auth.getOAuthSignInUrl(
              provider: sb.OAuthProvider.apple,
              redirectTo: _redirect,
            );
      if (!await _launch(Uri.parse(response.url))) {
        return const ForgeAuthFailure(
          ForgeAuthError.unknown,
          'Could not open the Apple sign-in page',
        );
      }
      armed = true;
      _oauthLink = (uri) {
        if (!isOAuthCallback(uri)) return;
        redirected = true;
        timer?.cancel();
        timer = Timer(
          _oauthCallbackTimeout,
          () => finish(
            const ForgeAuthFailure(
              ForgeAuthError.unknown,
              'No session arrived after the Apple redirect',
            ),
          ),
        );
      };
      resumes = _lifecycle.listen((state) {
        if (state != AppLifecycleState.resumed || redirected) return;
        timer?.cancel();
        timer = Timer(_oauthGrace, () => finish(const ForgeAuthCancelled()));
      });
      final result = await outcome.future;
      if (result is ForgeAuthSuccess) {
        // GoTrue redeemed Apple's code with the Services ID and returns
        // Apple's refresh token once, on this session.
        final refresh = providerRefreshToken;
        if (refresh == null || refresh.isEmpty) {
          debugPrint(
            'forge_core: no Apple refresh token on the session; '
            'nothing to revoke later',
          );
        } else {
          _handOffAppleToken({'clientKind': 'oauth', 'refreshToken': refresh});
        }
      }
      return result;
    } on sb.AuthException catch (e) {
      return ForgeAuthFailure(mapAuthException(e), describe(e));
    } catch (e) {
      // launchUrl throws a PlatformException when nothing can open the URL.
      return ForgeAuthFailure(ForgeAuthError.unknown, '$e');
    } finally {
      timer?.cancel();
      _oauthLink = null;
      await states.cancel();
      await resumes?.cancel();
    }
  }

  /// An error on the auth stream during an OAuth attempt → its result.
  /// supabase_flutter turns an `?error=…&error_code=…` redirect into an
  /// [sb.AuthException] whose `code` is the redirect's `error` and whose
  /// `statusCode` is its `error_code`, so both are consulted. Apple's
  /// "Cancel" on its web page comes back as an error redirect, not a
  /// silent return.
  static ForgeAuthResult oauthFailure(Object error) {
    if (error is! sb.AuthException) {
      return ForgeAuthFailure(ForgeAuthError.unknown, '$error');
    }
    final codes = [error.statusCode, error.code].nonNulls;
    if (codes.any(_oauthCancelCodes.contains)) {
      return const ForgeAuthCancelled();
    }
    var mapped = mapAuthException(error);
    for (final code in codes) {
      if (mapped != ForgeAuthError.unknown) break;
      mapped = mapAuthException(sb.AuthException(error.message, code: code));
    }
    return ForgeAuthFailure(mapped, describe(error));
  }

  /// What a user backing out of the provider's page is reported as:
  /// OAuth's `access_denied`, and Apple's own `user_cancelled_authorize`
  /// should GoTrue pass it through.
  static const _oauthCancelCodes = {
    'access_denied',
    'user_cancelled_authorize',
  };

  @override
  Future<ForgeAuthResult> unlinkIdentity(ForgeIdentity identity) =>
      _guard(() async {
        if (_auth.currentSession == null) {
          return const ForgeAuthFailure(
            ForgeAuthError.sessionMissing,
            'Sign in before unlinking a method',
          );
        }
        final identities =
            _auth.currentUser?.identities ?? await _auth.getUserIdentities();
        if (identities.length <= 1) {
          return const ForgeAuthFailure(
            ForgeAuthError.lastSignInMethod,
            'That is the only way to sign in to this account',
          );
        }
        final target = identities.where(
          (i) => i.identityId == identity.identityId,
        );
        if (target.isEmpty) {
          return const ForgeAuthFailure(
            ForgeAuthError.unknown,
            'That sign-in method is not on this account',
          );
        }
        await _auth.unlinkIdentity(target.first);
        final refreshed = await _auth.getUser();
        return _success(refreshed.user);
      });

  /// The Google ID token, or the [ForgeAuthResult] to return instead.
  Future<Object> _googleToken() async {
    final google = _google;
    if (google == null) {
      return const ForgeAuthFailure(
        ForgeAuthError.misconfigured,
        'Google sign-in is not configured for this build',
      );
    }
    try {
      return await google.idToken();
    } on GoogleIdTokenException catch (e) {
      return switch (e.code) {
        GoogleIdTokenFailure.cancelled => const ForgeAuthCancelled(),
        GoogleIdTokenFailure.noAccount => ForgeAuthFailure(
          ForgeAuthError.noGoogleAccount,
          e.message,
        ),
        GoogleIdTokenFailure.unavailable => ForgeAuthFailure(
          ForgeAuthError.googleUnavailable,
          e.message,
        ),
        GoogleIdTokenFailure.misconfigured => ForgeAuthFailure(
          ForgeAuthError.misconfigured,
          e.message,
        ),
        GoogleIdTokenFailure.unknown => ForgeAuthFailure(
          ForgeAuthError.unknown,
          e.message,
        ),
      };
    }
  }

  @override
  Future<ForgeAuthResult> signUpWithEmail(String email, String password) =>
      _guard(() async {
        final response = await _auth.signUp(
          email: email.trim(),
          password: password,
          emailRedirectTo: _redirect,
        );
        if (response.session == null) {
          return ForgeAuthEmailSent(
            email.trim(),
            ForgeMailPurpose.confirmation,
          );
        }
        return _success(response.user);
      });

  @override
  Future<ForgeAuthResult> signInWithEmail(String email, String password) =>
      _guard(() async {
        final response = await _auth.signInWithPassword(
          email: email.trim(),
          password: password,
        );
        return _success(response.user);
      });

  @override
  Future<ForgeAuthResult> resendConfirmation(String email) => _guard(() async {
    await _auth.resend(
      email: email.trim(),
      type: sb.OtpType.signup,
      emailRedirectTo: _redirect,
    );
    return ForgeAuthEmailSent(email.trim(), ForgeMailPurpose.confirmation);
  });

  @override
  Future<ForgeAuthResult> sendPasswordReset(String email) => _guard(() async {
    await _auth.resetPasswordForEmail(email.trim(), redirectTo: _redirect);
    return ForgeAuthEmailSent(email.trim(), ForgeMailPurpose.passwordReset);
  });

  @override
  Future<ForgeAuthResult> updatePassword(String newPassword) =>
      _guard(() async {
        final response = await _auth.updateUser(
          sb.UserAttributes(password: newPassword),
        );
        return _success(response.user);
      });

  @override
  Future<ForgeAuthResult> setPassword(String password) =>
      updatePassword(password);

  /// Runs a Supabase call and turns its exceptions into results.
  Future<ForgeAuthResult> _guard(
    Future<ForgeAuthResult> Function() body,
  ) async {
    try {
      return await body();
    } on sb.AuthException catch (e) {
      return ForgeAuthFailure(mapAuthException(e), describe(e));
    }
  }

  static ForgeAuthResult _success(sb.User? user) => user == null
      ? const ForgeAuthFailure(
          ForgeAuthError.unknown,
          'Supabase returned no user',
        )
      : ForgeAuthSuccess(ForgeSession.fromSupabase(user));

  /// The server's message, with weak-password reasons appended so the UI
  /// can say why.
  static String describe(sb.AuthException e) =>
      e is sb.AuthWeakPasswordException && e.reasons.isNotEmpty
      ? '${e.message} (${e.reasons.join(', ')})'
      : e.message;

  @override
  Future<void> signOut({bool everywhere = false}) async {
    await _auth.signOut(
      scope: everywhere ? sb.SignOutScope.global : sb.SignOutScope.local,
    );
    await _google?.signOut();
  }

  /// Supabase's state → ours. Pure, so it can be tested without a client.
  static ForgeAuthState mapState(sb.AuthState state) => ForgeAuthState(
    event: mapEvent(state.event),
    session: _session(state.session?.user),
  );

  static ForgeAuthEvent mapEvent(sb.AuthChangeEvent event) => switch (event) {
    sb.AuthChangeEvent.initialSession => ForgeAuthEvent.initial,
    sb.AuthChangeEvent.signedIn => ForgeAuthEvent.signedIn,
    sb.AuthChangeEvent.signedOut => ForgeAuthEvent.signedOut,
    sb.AuthChangeEvent.tokenRefreshed => ForgeAuthEvent.tokenRefreshed,
    sb.AuthChangeEvent.userUpdated => ForgeAuthEvent.userUpdated,
    sb.AuthChangeEvent.passwordRecovery => ForgeAuthEvent.passwordRecovery,
    _ => ForgeAuthEvent.other,
  };

  /// A Supabase auth error → ours, by exception type first and then by the
  /// server's error code
  /// (https://supabase.com/docs/guides/auth/debugging/error-codes).
  static ForgeAuthError mapAuthException(sb.AuthException e) {
    if (e is sb.AuthRetryableFetchException) return ForgeAuthError.network;
    if (e is sb.AuthWeakPasswordException) return ForgeAuthError.weakPassword;
    if (e is sb.AuthSessionMissingException) {
      return ForgeAuthError.sessionMissing;
    }
    return switch (e.code) {
      'invalid_credentials' => ForgeAuthError.invalidCredentials,
      'email_not_confirmed' => ForgeAuthError.emailNotConfirmed,
      'user_already_exists' || 'email_exists' => ForgeAuthError.emailTaken,
      'weak_password' => ForgeAuthError.weakPassword,
      'validation_failed' ||
      'email_address_invalid' => ForgeAuthError.invalidEmail,
      'over_email_send_rate_limit' ||
      'over_request_rate_limit' => ForgeAuthError.rateLimited,
      'otp_expired' ||
      'flow_state_expired' ||
      'flow_state_not_found' ||
      'bad_code_verifier' => ForgeAuthError.linkExpired,
      'same_password' => ForgeAuthError.samePassword,
      'session_missing' ||
      'session_not_found' ||
      'session_expired' => ForgeAuthError.sessionMissing,
      'identity_already_exists' => ForgeAuthError.identityAlreadyLinked,
      'single_identity_not_deletable' ||
      'email_conflict_identity_not_deletable' =>
        ForgeAuthError.lastSignInMethod,
      'signup_disabled' ||
      'email_provider_disabled' ||
      'provider_disabled' ||
      'manual_linking_disabled' => ForgeAuthError.misconfigured,
      _ => ForgeAuthError.unknown,
    };
  }

  static ForgeSession? _session(sb.User? user) =>
      user == null ? null : ForgeSession.fromSupabase(user);
}
