import 'package:flutter/foundation.dart';

/// Where an app's Supabase project is and how the app talks to it.
///
/// The values are public by design (the publishable key is meant to ship in
/// the app) but are never committed: they arrive as `--dart-define`s read by
/// [ForgeSupabaseConfig.fromEnvironment]. Locally that is a gitignored
/// `--dart-define-from-file` JSON; in release builds the org pipeline passes
/// them from repository secrets. A build without them is still a valid build
/// ([isConfigured] is false) so an app can show "backup isn't available in
/// this build" instead of failing.
@immutable
class ForgeSupabaseConfig {
  const ForgeSupabaseConfig({
    required this.url,
    required this.publishableKey,
    this.googleWebClientId = '',
    this.authRedirectUrl = '',
    this.appleSignIn = false,
  });

  /// Reads [urlDefine], [publishableKeyDefine], [googleWebClientIdDefine]
  /// and [appleSignInDefine] from the build's `--dart-define`s; each is
  /// empty (or false) when absent.
  /// [authRedirectUrl] is app code, not configuration: pass the app's own
  /// custom scheme.
  const ForgeSupabaseConfig.fromEnvironment({this.authRedirectUrl = ''})
    : url = const String.fromEnvironment(urlDefine),
      publishableKey = const String.fromEnvironment(publishableKeyDefine),
      googleWebClientId = const String.fromEnvironment(googleWebClientIdDefine),
      appleSignIn = const bool.fromEnvironment(appleSignInDefine);

  /// `--dart-define` names.
  static const urlDefine = 'FORGE_SUPABASE_URL';
  static const publishableKeyDefine = 'FORGE_SUPABASE_PUBLISHABLE_KEY';
  static const googleWebClientIdDefine = 'FORGE_GOOGLE_WEB_CLIENT_ID';
  static const appleSignInDefine = 'FORGE_APPLE_SIGN_IN';

  /// The project URL, `https://<ref>.supabase.co`.
  final String url;

  /// The project's `sb_publishable_…` key (the legacy `anon` key also works
  /// until Supabase retires it).
  final String publishableKey;

  /// The Google Cloud **Web** OAuth client ID: the Supabase Google provider's
  /// client ID and the `serverClientId` native sign-in asks a token for.
  /// Empty when the app offers no Google sign-in.
  final String googleWebClientId;

  /// Where confirmation and password-reset emails send the user back to:
  /// the app's custom scheme, `<applicationId>://auth-callback`, which must
  /// also be on the Supabase project's redirect allow list and declared as
  /// an `intent-filter` in the Android manifest. Empty means the project's
  /// Site URL (a web page), which no app wants.
  ///
  /// The scheme must be a valid URL scheme (letters, digits, `+`, `-`,
  /// `.`). An application id with an underscore cannot be used verbatim:
  /// `com.example.my_app` becomes `com.example.myapp://auth-callback`.
  /// GoTrue falls back to the Site URL for a redirect it cannot parse,
  /// allow list or not, and Dart's `Uri` rejects it too;
  /// `SupabaseForgeAuth` asserts on it.
  final String authRedirectUrl;

  /// Whether the app offers Sign in with Apple (`FORGE_APPLE_SIGN_IN=true`).
  /// A flag, not an id: the native flow on iOS uses the app's bundle id and
  /// the OAuth flow elsewhere runs through Supabase, whose Apple provider
  /// holds the Services ID and client secret. Both need the provider set up
  /// on the Supabase project first.
  final bool appleSignIn;

  /// True when the app can reach a Supabase project at all.
  bool get isConfigured => url.isNotEmpty && publishableKey.isNotEmpty;

  /// True when Google sign-in can be offered.
  bool get hasGoogle => isConfigured && googleWebClientId.isNotEmpty;

  /// True when Sign in with Apple can be offered.
  bool get hasApple => isConfigured && appleSignIn;

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is ForgeSupabaseConfig &&
          other.url == url &&
          other.publishableKey == publishableKey &&
          other.googleWebClientId == googleWebClientId &&
          other.authRedirectUrl == authRedirectUrl &&
          other.appleSignIn == appleSignIn;

  @override
  int get hashCode => Object.hash(
    url,
    publishableKey,
    googleWebClientId,
    authRedirectUrl,
    appleSignIn,
  );

  /// Never prints the key.
  @override
  String toString() =>
      'ForgeSupabaseConfig(${isConfigured ? url : 'unconfigured'}'
      '${hasGoogle ? ', google' : ''}${hasApple ? ', apple' : ''})';
}
