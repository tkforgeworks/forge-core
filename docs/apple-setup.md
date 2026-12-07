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
6. **Server-to-server notifications.** Leave the App ID's notification
   endpoint empty until FC-15 adds the Edge Function that handles them;
   Supabase itself does not process these events.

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
