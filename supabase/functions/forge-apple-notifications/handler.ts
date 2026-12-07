// forge_core: Apple's server-to-server notifications for Sign in with Apple
// (FC-15). Apple POSTs {"payload": "<JWS>"} to the endpoint registered on
// the App ID; deployed with --no-verify-jwt because the caller is Apple.
//
// The JWS is verified against Apple's keys (iss https://appleid.apple.com,
// aud the bundle ID or the Services ID, iat within the last day). Its
// `events` claim is a JSON string {type, sub, …}; `sub` is Apple's user id,
// matched to an account through auth.identities.
//
//   consent-revoked  the user stopped using Sign in with Apple for the app:
//                    sign them out everywhere, forget the stored Apple token
//                    (it is dead); the account stays.
//   account-delete   the Apple ID was deleted: flag the account for the
//                    normal purge (the revoke there may 400, which is fine).
//   email-disabled / email-enabled: logged, nothing changes.
//
// Bad signature or claims: 400, no side effects. Unknown user: 200. Apple
// retries on non-2xx, so a database failure answers 500. Logs ids only.
import { jwtVerify, type JWTVerifyGetKey } from "jsr:@panva/jose@6.3.0";
import { APPLE_ISSUER, json } from "../_shared/apple.ts";

export interface NotificationDeps {
  /// Apple's signing keys (createRemoteJWKSet in production).
  keys: JWTVerifyGetKey;
  /// Accepted `aud` values: the bundle ID and the Services ID.
  audiences: string[];
  userForAppleSub(sub: string): Promise<string | null>;
  signOutEverywhere(userId: string): Promise<void>;
  deleteAppleToken(userId: string): Promise<void>;
  flagForDeletion(userId: string): Promise<void>;
  /// Clock for the iat check (tests).
  now?: () => Date;
}

/// How old a notification may be: Apple retries a failed delivery with the
/// same payload for a while.
export const MAX_AGE = "1d";

export function createNotificationHandler(deps: NotificationDeps) {
  return async (req: Request): Promise<Response> => {
    if (req.method !== "POST") return json(405, { error: "method" });
    if (deps.audiences.length === 0) {
      console.error(
        "forge-apple-notifications: APPLE_BUNDLE_ID / APPLE_SERVICES_ID not set",
      );
      return json(503, { error: "apple_not_configured" });
    }

    let payload = "";
    try {
      const body = await req.json();
      payload = typeof body?.payload === "string" ? body.payload : "";
    } catch (_) {
      // falls through to the empty-payload answer
    }
    if (!payload) return json(400, { error: "bad_request" });

    let type = "";
    let sub = "";
    try {
      const { payload: claims } = await jwtVerify(payload, deps.keys, {
        issuer: APPLE_ISSUER,
        audience: deps.audiences,
        maxTokenAge: MAX_AGE,
        currentDate: deps.now?.(),
      });
      const events = typeof claims.events === "string"
        ? JSON.parse(claims.events)
        : claims.events;
      type = typeof events?.type === "string" ? events.type : "";
      sub = typeof events?.sub === "string" ? events.sub : "";
    } catch (e) {
      console.warn(
        `forge-apple-notifications: rejected (${(e as Error).name})`,
      );
      return json(400, { error: "invalid_payload" });
    }
    if (!type || !sub) {
      console.warn("forge-apple-notifications: no event type or subject");
      return json(400, { error: "invalid_payload" });
    }

    try {
      const userId = await deps.userForAppleSub(sub);
      if (!userId) {
        console.log(`forge-apple-notifications: ${type} for an unknown user`);
        return json(200, { ok: true, handled: false });
      }
      switch (type) {
        case "consent-revoked":
          await deps.signOutEverywhere(userId);
          await deps.deleteAppleToken(userId);
          break;
        case "account-delete":
          await deps.flagForDeletion(userId);
          break;
        default:
          // email-disabled, email-enabled, anything new: nothing to do.
          console.log(`forge-apple-notifications: ${type} for ${userId}`);
          return json(200, { ok: true, handled: false });
      }
      console.log(`forge-apple-notifications: ${type} handled for ${userId}`);
      return json(200, { ok: true, handled: true });
    } catch (e) {
      console.error(
        `forge-apple-notifications: ${type} failed: ${(e as Error).name}`,
      );
      return json(500, { error: "failed" });
    }
  };
}
