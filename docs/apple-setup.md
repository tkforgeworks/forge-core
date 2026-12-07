# Sign in with Apple: Apple Developer and Supabase setup

What an app on `forge_core` needs before `signInWithApple()` works. Once per
app, except the client secret, which expires (see "Rotating the client
secret"). Companion to `google-cloud-setup.md` and `email-setup.md`.

Two flows share one Supabase provider:

- **Native (iOS, macOS):** the Authentication Services sheet returns an ID
  token whose audience is the app's **bundle ID**; `forge_core` exchanges it
  with `signInWithIdToken`. No secret is involved.
- **OAuth (Android, web):** the browser goes to Apple through Supabase, with
  the **Services ID** as the client and a **client secret** (a JWT signed
  with the Sign in with Apple key) proving it. Apple sends the user back to
  Supabase's callback, and Supabase back to the app's redirect URL.

## Values you will collect

Keep them together in one 1Password item per app ("<App> · Sign in with
Apple"); only the `.p8` key and the client secret are secret.

| Value | Where it comes from | Used by |
|---|---|---|
| Team ID (10 chars) | Apple Developer → Membership details | client secret |
| Bundle ID | App ID you register (below) | iOS app, Supabase Client IDs |
| Services ID | Services ID you register (below) | Supabase Client IDs, client secret |
| Key ID (10 chars) | the key you create (below) | client secret |
| `.p8` private key | downloaded **once** when the key is created | client secret |
| Client secret (JWT) | `scripts/apple-client-secret.mjs` | Supabase Apple provider |
| Secret expiry date | printed by the script | the rotation reminder |

The Team ID, Key ID, `.p8`, bundle ID and Services ID are also the five
Edge Function secrets for token revocation and notifications (FC-15, see
"Revocation and notifications" below).

## Apple Developer portal

Certificates, Identifiers & Profiles, signed in to the **organization**
team (TK ForgeWorks), not a personal team.

1. **Team ID.** Membership details. Check the entity name is the
   organization: an app registered under a personal team cannot move later
   without a transfer.
2. **App ID.** Identifiers → + → App IDs → App. Explicit bundle ID in
   reverse-DNS form. Bundle IDs allow only letters, digits, `-` and `.`, so
   an Android application id with an underscore cannot be reused verbatim
   (drop the underscore, as the mail redirect scheme did). Capabilities:
   - **Sign in with Apple**: on, "Enable as a primary App ID".
   - **Associated Domains**: on (Universal Links for the auth mail).
   - Nothing else until the app needs it.
3. **Services ID** (only for the OAuth flow, i.e. Android and web).
   Identifiers → + → Services IDs. Identifier: the bundle ID plus a suffix,
   e.g. `<bundle id>.signin` (it must differ from the bundle ID; it is never
   shown to users). Description: the app's name, since Apple shows it on the
   consent screen. Then tick **Sign in with Apple** → Configure:
   - Primary App ID: the App ID from step 2.
   - Domains and Subdomains: `<project-ref>.supabase.co` (no scheme).
   - Return URLs: `https://<project-ref>.supabase.co/auth/v1/callback`.
4. **Key.** Keys → +. Name it after the app, tick **Sign in with Apple** →
   Configure → primary App ID from step 2. Register, note the **Key ID** and
   **download the `.p8`**: Apple offers the download once. Attach the file
   to the 1Password item and delete the local copy. An account may have
   only a couple of Sign in with Apple keys, so reuse this one for rotation;
   only revoke it if it leaks (that breaks every client secret signed with
   it).
5. **Private email relay.** Users who choose "Hide My Email" get an
   `@privaterelay.appleid.com` address, and Apple drops mail to it from
   senders that are not registered. Services → **Sign in with Apple for
   Email Communication** → Configure → add each sender the project uses:
   the Supabase Auth SMTP sender and the Edge Functions' `FORGE_MAIL_FROM`
   (for tkforgeworks apps both are `accounts@tkforgeworks.com`), and the
   domain. Apple requires SPF to pass for registered senders; Resend's DNS
   records cover it. Check by sending a mail to a relay address after the
   first Apple sign-in (Account → Set a password sends one, as does
   deletion).
6. **Server-to-server notifications.** On the App ID (Sign in with Apple →
   Edit, "Server-to-Server Notification Endpoint"), enter
   `https://<project-ref>.supabase.co/functions/v1/forge-apple-notifications`.
   Register it only **after** that function is deployed with its secrets
   (next sections): Apple retries failed deliveries, but there is no point
   collecting failures. Supabase's own guide says to leave the field blank
   because Supabase does not process these events; `forge_core` does.

## Supabase

Authentication → Sign In / Providers → **Apple**:

- Enabled.
- **Client IDs**: the Services ID **first**, then the bundle ID,
  comma-separated. The first is the OAuth client; every entry is accepted
  as an ID token audience, which is what lets the native iOS token in.
- **Secret Key (for OAuth)**: the JWT from the script (next section).
- Leave the callback URL as shown; it must match the Services ID's Return
  URL.

Also check, both already needed by Google and the mail flows:

- Authentication → URL Configuration → Redirect URLs lists the app's
  redirect exactly as the app passes it (`authRedirectUrl`). The OAuth flow
  returns there too, so no new entry is needed.
- "Allow manual linking" is on: `linkApple()` needs it like `linkGoogle()`.

## The app's build define

Apple sign-in is offered only when the build says so:
`FORGE_APPLE_SIGN_IN=true` beside the other `FORGE_*` defines (the local
define file and the release pipeline's `DART_DEFINES_JSON`). Without it,
`ForgeSupabaseConfig.hasApple` is false and `signInWithApple()` reports
`misconfigured`, so apps hide the button. iOS also needs the Sign in with
Apple entitlement in the Xcode project.

## Making and rotating the client secret

Apple limits the secret to six months. When it lapses, **OAuth sign-in
(Android, web) stops working**; iOS native sign-in is unaffected, which makes
the outage easy to miss. Make a new one every five months.

```sh
op read "op://<vault>/<App> · Sign in with Apple/<key file>.p8" \
  | node scripts/apple-client-secret.mjs \
      --team-id <Team ID> --key-id <Key ID> --services-id <Services ID>
```

The JWT is printed on stdout and the expiry date on stderr (180 days by
default, `--days` to shorten). Paste the JWT into the Supabase Apple
provider's Secret Key, save, store it and the new expiry date in the
1Password item, and set a calendar reminder a month before the expiry.
Then sign in with Apple on an Android build to confirm.

## Revocation and notifications (FC-15)

Apple guideline 5.1.1(v): deleting an account created with Sign in with
Apple must revoke the user's Apple tokens. Supabase does not do it, so
`forge_core` keeps one revocable token per user and the purge revokes it.

- **Capture.** After every Apple sign-in or link the app calls the
  `forge-apple-token` Edge Function with the user's session. On iOS it
  sends the authorization code from the native sheet; the function redeems
  it at Apple with the **bundle ID** for a refresh token. On Android
  GoTrue has already redeemed the code with the **Services ID** and handed
  Apple's refresh token to the app once, as the session's provider refresh
  token; the app forwards it and the function checks it is live at Apple
  before keeping it. Either way it lands in Vault as
  `forge_user_<user_id>_apple` (`{token, tokenType, clientId}`), replaced on
  every sign-in. A token whose Apple user is not the caller's is refused.
- **Revocation.** `forge-purge` reads that secret before deleting the
  user and calls Apple's revoke endpoint with the client id it was issued
  to. See `deletion.md`.
- **Notifications.** `forge-apple-notifications` verifies Apple's signed
  payload (Apple's published keys, issuer, audience = bundle ID or Services
  ID, issued within a day). `consent-revoked` (the user removed the app
  under their Apple ID's "Sign in with Apple") signs them out everywhere
  and drops the stored token; the account stays. `account-delete` (the
  Apple ID was deleted) flags the account for the normal purge.
  `email-disabled` / `email-enabled` are logged only.

The functions mint their own five-minute client secrets from the `.p8`, so
they never depend on the six-month OAuth secret above. Order, once per
project:

1. Apply the migration `*_forge_apple.sql` (`supabase-deploy.md`, step 2).
2. Set the five function secrets (values from the 1Password item; the key
   goes in from `op read`, never through a file on disk):

   ```sh
   REF=<project-ref>
   supabase secrets set \
     APPLE_TEAM_ID=<Team ID> \
     APPLE_KEY_ID=<Key ID> \
     APPLE_BUNDLE_ID=<Bundle ID> \
     APPLE_SERVICES_ID=<Services ID> \
     "APPLE_PRIVATE_KEY=$(op read "op://<vault>/<App> · Sign in with Apple/<key file>.p8")" \
     --project-ref "$REF"
   ```

3. Deploy the functions. `forge-apple-token` keeps JWT verification (its
   caller is a signed-in user); the other two run without it:

   ```sh
   supabase functions deploy forge-apple-token --project-ref "$REF" --use-api
   supabase functions deploy forge-apple-notifications --project-ref "$REF" --use-api --no-verify-jwt
   supabase functions deploy forge-purge --project-ref "$REF" --use-api --no-verify-jwt
   ```

4. Register the notification endpoint on the App ID (portal step 6).
5. Ship an app build on the forge_core version that calls
   `forge-apple-token`. Accounts that signed in with Apple before it have
   no stored token; the next Apple sign-in stores one.

## Verifying the setup

- Portal: the App ID shows Sign in with Apple (primary) and Associated
  Domains; the Services ID shows the Supabase domain and return URL; the key
  lists Sign in with Apple; Email Communication lists the senders with a
  passing SPF check.
- Supabase: the Apple provider is enabled with two Client IDs and a secret.
  Decode the secret's payload (the middle part, base64url) and check `sub`
  is the Services ID, `iss` the Team ID and `exp` in the future.
- Device: Android build with the define → "Continue with Apple" opens
  Apple's page in the browser, returns to the app signed in, and the
  Supabase user lists an `apple` identity. iOS: the native sheet, same
  result.
- Revocation: after an Apple sign-in, `select name from vault.secrets where
  name like 'forge_user_%_apple'` lists the user (the value is never
  printed); `supabase/smoke/apple.sql` runs clean (it rolls back). Delete a
  throwaway Apple account in the app: the purge's response shows no
  failures, and the app is gone from that Apple ID's Settings → Sign in with
  Apple list.
- Notifications: in Settings → Apple ID → Sign in with Apple, "Stop using
  Apple ID" for the app; the function's log shows `consent-revoked handled`
  and the app's sessions end at the next refresh.
