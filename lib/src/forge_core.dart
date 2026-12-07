import 'package:app_links/app_links.dart';
import 'package:supabase_flutter/supabase_flutter.dart' as sb;

import 'account/forge_accounts.dart';
import 'auth/apple_id_token_source.dart';
import 'auth/forge_auth.dart';
import 'auth/google_id_token_source.dart';
import 'config/forge_supabase_config.dart';
import 'data/forge_entries_repository.dart';

/// The app's handle on its Supabase project: one initialised client and the
/// plain-typed services over it. Create it once in `main()` with
/// [ForgeCore.initialize] and hand it to your state layer.
///
/// ```dart
/// const config = ForgeSupabaseConfig.fromEnvironment();
/// final core = config.isConfigured ? await ForgeCore.initialize(config) : null;
/// ```
///
/// A null [ForgeCore] is how an app runs with no backend configured (a
/// build without `--dart-define`s): it keeps working locally and tells the
/// user backup isn't available in this build.
class ForgeCore {
  /// Wraps an already-created client. [initialize] is the usual path; this
  /// one is for tests and for apps that set Supabase up themselves. Pass
  /// [google] to offer Google sign-in and [apple] to offer Sign in with
  /// Apple (tests pass fake sources). Apple's OAuth flow on Android needs
  /// supabase_flutter's deep-link handling (`Supabase.initialize`) to
  /// exchange the redirect for a session.
  ForgeCore.withClient(
    this.client,
    this.config, {
    GoogleIdTokenSource? google,
    AppleIdTokenSource? apple,
    Stream<Uri>? links,
  }) : auth = SupabaseForgeAuth(
         client.auth,
         google: google,
         apple: apple,
         storeAppleToken: apple == null
             ? null
             : (body) => _storeAppleToken(client, body),
         emailRedirectUrl: config.authRedirectUrl,
         links: links,
       ) {
    accounts = SupabaseForgeAccounts(client, auth);
  }

  /// Initialises Supabase for [config] (PKCE auth flow, session persisted on
  /// the device, deep links handled) and returns the handle. Google sign-in
  /// is offered when the config has a web client ID, Sign in with Apple when
  /// it has the Apple flag.
  static Future<ForgeCore> initialize(
    ForgeSupabaseConfig config, {
    bool debug = false,
  }) async {
    assert(config.isConfigured, 'ForgeCore.initialize needs a URL and a key');
    final supabase = await sb.Supabase.initialize(
      url: config.url,
      publishableKey: config.publishableKey,
      debug: debug,
    );
    return ForgeCore.withClient(
      supabase.client,
      config,
      google: config.hasGoogle
          ? PluginGoogleIdTokenSource(serverClientId: config.googleWebClientId)
          : null,
      apple: config.hasApple ? PluginAppleIdTokenSource() : null,
      // Mail links carry their token (FC-13) and SupabaseForgeAuth verifies
      // them. supabase_flutter watches the same stream for OAuth redirects
      // (`code`, or `error`; Apple on Android, FC-14), exchanges the code
      // and reports errors on the auth stream, and ignores mail links;
      // SupabaseForgeAuth leaves those redirects to it, so each link is
      // handled exactly once.
      links: AppLinks().uriLinkStream,
    );
  }

  /// Hands an Apple authorization code or refresh token to the
  /// `forge-apple-token` Edge Function (FC-15), which keeps a revocable
  /// token in Vault for account deletion. The session's access token goes
  /// in explicitly: the client's own header may not have caught up with a
  /// sign-in that finished a moment ago.
  static Future<void> _storeAppleToken(
    sb.SupabaseClient client,
    Map<String, String> body,
  ) async {
    final session = client.auth.currentSession;
    if (session == null) throw StateError('no session');
    await client.functions.invoke(
      'forge-apple-token',
      body: body,
      headers: {'Authorization': 'Bearer ${session.accessToken}'},
    );
  }

  final ForgeSupabaseConfig config;

  /// The raw client, for the few places a package call doesn't cover yet.
  /// Prefer the typed services; nothing in an app should need this long term.
  final sb.SupabaseClient client;

  /// Session state, sign-in and sign-out.
  final ForgeAuth auth;

  /// The signed-in user's account row (username, created date, deletion).
  late final ForgeAccounts accounts;

  /// A typed repository over one `kind` of the app's `entries` table (see
  /// `supabase/templates/entries.sql` and `docs/data-model.md`).
  ForgeEntriesRepository<T> entries<T>({
    required String kind,
    required T Function(Map<String, dynamic> json) fromJson,
    required Map<String, dynamic> Function(T value) toJson,
    String table = 'entries',
  }) => SupabaseForgeEntriesRepository<T>(
    client,
    auth,
    kind: kind,
    fromJson: fromJson,
    toJson: toJson,
    table: table,
  );

  /// Releases the client's resources (tests; apps live as long as the
  /// process).
  Future<void> dispose() => client.dispose();
}
