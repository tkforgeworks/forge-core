# Supabase files shipped with forge_core

What an app copies into its own `supabase/` folder at the forge_core tag it
pins (`dart run forge_core:sync_supabase`, which also writes
`supabase/forge_core.lock`) and deploys per `docs/supabase-deploy.md`.
Policy lives here; apps never edit the copies, and `forgeSupabaseDrift()`
from `package:forge_core/sync_check.dart` in each app's tests fails if they
differ.

| Folder | Contents |
| --- | --- |
| `migrations/` | `*_forge_accounts.sql` (the `accounts` table, trigger, `forge_account_active()`, `set_username()`, `request_account_deletion()`), `*_forge_purge.sql` (purge trigger + `pg_cron` retry via `pg_net`), `*_forge_web_deletion.sql` (`forge_private.deletion_tokens`, `forge_create_deletion_token()`, `forge_confirm_deletion()`, nightly prune), `*_forge_apple.sql` (Apple token in Vault: `forge_store_apple_token()`, `forge_read_apple_token()`, `forge_delete_apple_token()`, `forge_delete_user_secrets()`; `forge_user_for_apple_sub()`, `forge_sign_out_user()`, `forge_flag_account_deletion()`; all service-role only) |
| `functions/` | Edge Functions: `forge-purge` (shared token in `FORGE_PURGE_TOKEN` and Vault; revokes a stored Apple token first), `forge-delete-request` (website → token + Resend mail), `forge-delete-confirm` (link → flag), `forge-apple-notifications` (Apple's server notifications), all with `--no-verify-jwt`; `forge-apple-token` (the app hands over an Apple code or refresh token) **with** JWT verification. `_shared/mail.ts` renders and sends the mail; `_shared/apple.ts` mints Apple client secrets and wraps Apple's token and revoke calls. Logic sits in each function's `handler.ts` with Deno tests beside it (`*_test.ts`, run with `deno test`); `index.ts` only wires it to the project |
| `templates/` | The auth email templates, pasted into the dashboard |
| `smoke/` | SQL smoke tests that run against a project and roll back (`apple.sql` for the Apple migration); not synced into apps |

Migration files carry a timestamp prefix so the CLI orders them with an
app's own; an app's `entries` migration (from `templates/entries.sql`,
FC-8) comes after them.
