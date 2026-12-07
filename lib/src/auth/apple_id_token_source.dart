import 'package:sign_in_with_apple/sign_in_with_apple.dart';

import 'google_id_token_source.dart';

/// Why the device could not produce an Apple identity token.
enum AppleIdTokenFailure { cancelled, unavailable, misconfigured, unknown }

class AppleIdTokenException implements Exception {
  const AppleIdTokenException(this.code, this.message);
  final AppleIdTokenFailure code;
  final String message;

  @override
  String toString() => 'AppleIdTokenException(${code.name}, $message)';
}

/// What a native Sign in with Apple returns: the identity token, the raw
/// nonce whose SHA-256 Apple embedded in it (Supabase checks it), and the
/// parts Apple sends only the first time a user signs in to the app.
class AppleIdToken {
  const AppleIdToken(
    this.idToken, {
    required this.rawNonce,
    required this.authorizationCode,
    this.givenName,
    this.familyName,
  });

  final String idToken;

  /// The nonce before hashing; goes to Supabase.
  final String rawNonce;

  /// The short-lived code Apple's token endpoint exchanges for a refresh
  /// token. Unused on the client: account deletion (FC-15) exchanges it
  /// server-side for the token it must revoke.
  final String authorizationCode;

  /// The user's name, sent by Apple on the first sign-in only (null after
  /// that, or when the user hid it).
  final String? givenName;
  final String? familyName;
}

/// Where Apple identity tokens come from on iOS and macOS. The production
/// source wraps the `sign_in_with_apple` plugin; tests substitute their own.
/// Android and the web use Supabase's OAuth flow instead and never call it.
abstract class AppleIdTokenSource {
  /// Shows Apple's sheet and returns the identity token.
  Future<AppleIdToken> idToken();
}

/// The plugin call [PluginAppleIdTokenSource] makes; a seam for tests.
typedef AppleCredentialRequest =
    Future<AuthorizationCredentialAppleID> Function({
      required List<AppleIDAuthorizationScopes> scopes,
      String? nonce,
    });

/// [AppleIdTokenSource] over `sign_in_with_apple` (AuthenticationServices).
///
/// Nonce policy: a fresh random nonce per attempt. Its SHA-256 hex goes to
/// Apple and comes back in the token's `nonce` claim; the raw value goes to
/// Supabase, which hashes it and compares.
class PluginAppleIdTokenSource implements AppleIdTokenSource {
  PluginAppleIdTokenSource({AppleCredentialRequest? request})
    : _request = request ?? _pluginRequest;

  final AppleCredentialRequest _request;

  static Future<AuthorizationCredentialAppleID> _pluginRequest({
    required List<AppleIDAuthorizationScopes> scopes,
    String? nonce,
  }) => SignInWithApple.getAppleIDCredential(scopes: scopes, nonce: nonce);

  @override
  Future<AppleIdToken> idToken() async {
    final rawNonce = PluginGoogleIdTokenSource.generateNonce();
    final AuthorizationCredentialAppleID credential;
    try {
      credential = await _request(
        scopes: const [
          AppleIDAuthorizationScopes.email,
          AppleIDAuthorizationScopes.fullName,
        ],
        nonce: PluginGoogleIdTokenSource.sha256Hex(rawNonce),
      );
    } on SignInWithAppleException catch (e) {
      throw mapException(e);
    }
    final token = credential.identityToken;
    if (token == null) {
      throw const AppleIdTokenException(
        AppleIdTokenFailure.unknown,
        'Apple returned no identity token',
      );
    }
    return AppleIdToken(
      token,
      rawNonce: rawNonce,
      authorizationCode: credential.authorizationCode,
      givenName: credential.givenName,
      familyName: credential.familyName,
    );
  }

  /// The plugin's errors → ours. `ASAuthorizationError.unknown` (1000) is
  /// `unknown`, not `misconfigured`: iOS reports a missing "Sign in with
  /// Apple" entitlement that way, but also a device with no Apple ID signed
  /// in, and misconfigured copy would tell that user the build is broken.
  /// Nothing the plugin reports maps to [AppleIdTokenFailure.misconfigured];
  /// the value stays for sources that can tell.
  static AppleIdTokenException mapException(SignInWithAppleException e) =>
      switch (e) {
        SignInWithAppleAuthorizationException(:final code, :final message) =>
          AppleIdTokenException(switch (code) {
            AuthorizationErrorCode.canceled => AppleIdTokenFailure.cancelled,
            AuthorizationErrorCode.notHandled ||
            AuthorizationErrorCode.notInteractive =>
              AppleIdTokenFailure.unavailable,
            _ => AppleIdTokenFailure.unknown,
          }, message),
        SignInWithAppleNotSupportedException(:final message) =>
          AppleIdTokenException(AppleIdTokenFailure.unavailable, message),
        SignInWithAppleCredentialsException(:final message) =>
          AppleIdTokenException(AppleIdTokenFailure.unknown, message),
        _ => AppleIdTokenException(AppleIdTokenFailure.unknown, e.toString()),
      };
}
