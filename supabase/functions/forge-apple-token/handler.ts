// forge_core: capture a revocable Apple token after Sign in with Apple
// (FC-15). The app calls this right after an Apple sign-in or link, with the
// user's own session (deployed WITH JWT verification):
//
//   native (iOS):    {clientKind: "native", authorizationCode}
//                    → redeemed at Apple with the bundle ID for a refresh token
//   OAuth (Android): {clientKind: "oauth", refreshToken}
//                    → GoTrue already redeemed the code (with the Services ID)
//                      and returned Apple's refresh token as the session's
//                      provider_refresh_token; checked live at Apple here
//
// The token is stored in Vault as forge_user_<user_id>_apple so forge-purge
// can revoke it when the account is deleted. When Apple's id_token names a
// different Apple user than the caller's Apple identity, nothing is stored.
// Logs the user id and outcome only.
import {
  AppleConfig,
  AppleError,
  appleSecretName,
  ClientKind,
  exchangeAuthorizationCode,
  Fetch,
  json,
  StoredAppleToken,
  validateRefreshToken,
} from "../_shared/apple.ts";

/// The caller as the function needs it: their user id and the Apple user
/// ids (`sub`) of their Apple identities.
export interface Caller {
  id: string;
  appleSubjects: string[];
}

export interface TokenDeps {
  apple: { config: AppleConfig } | { missing: string[] };
  /// The user behind a bearer token, or null when it is not a valid session.
  getCaller(jwt: string): Promise<Caller | null>;
  /// Writes the Vault secret (forge_store_apple_token).
  store(userId: string, tokenJson: string): Promise<void>;
  fetch: Fetch;
}

export function createTokenHandler(deps: TokenDeps) {
  return async (req: Request): Promise<Response> => {
    if (req.method !== "POST") return json(405, { error: "method" });
    const jwt = (req.headers.get("authorization") ?? "").replace(
      /^Bearer\s+/i,
      "",
    );
    const caller = jwt ? await deps.getCaller(jwt) : null;
    if (!caller) return json(401, { error: "unauthorized" });

    let body: Record<string, unknown>;
    try {
      body = await req.json();
    } catch (_) {
      return json(400, { error: "bad_json" });
    }
    const kind = body?.clientKind as ClientKind;
    const code = typeof body?.authorizationCode === "string"
      ? body.authorizationCode
      : "";
    const refresh = typeof body?.refreshToken === "string"
      ? body.refreshToken
      : "";
    if (
      !(kind === "native" && code) && !(kind === "oauth" && refresh)
    ) {
      return json(400, { error: "bad_request" });
    }

    if ("missing" in deps.apple) {
      console.error(
        `forge-apple-token: missing secrets ${deps.apple.missing.join(", ")}`,
      );
      return json(503, { error: "apple_not_configured" });
    }
    const config = deps.apple.config;

    let stored: StoredAppleToken;
    let subject: string | undefined;
    try {
      if (kind === "native") {
        const r = await exchangeAuthorizationCode(config, code, deps.fetch);
        stored = {
          token: r.refreshToken,
          tokenType: "refresh_token",
          clientId: config.bundleId,
        };
        subject = r.subject;
      } else {
        const r = await validateRefreshToken(config, refresh, deps.fetch);
        stored = {
          token: refresh,
          tokenType: "refresh_token",
          clientId: config.servicesId,
        };
        subject = r.subject;
      }
    } catch (e) {
      const err = e as AppleError;
      console.warn(
        `forge-apple-token: ${caller.id} ${kind} rejected by Apple ` +
          `(${err.status ?? "?"} ${err.code ?? "error"})`,
      );
      // A dead code or token is the client's problem; anything else is ours
      // or Apple's.
      return err.status === 400
        ? json(400, { error: err.code ?? "apple_rejected" })
        : json(502, { error: "apple_unavailable" });
    }

    if (subject && !caller.appleSubjects.includes(subject)) {
      console.warn(
        `forge-apple-token: ${caller.id} sent a token for another Apple user`,
      );
      return json(400, { error: "wrong_user" });
    }

    try {
      await deps.store(caller.id, JSON.stringify(stored));
    } catch (e) {
      console.error(
        `forge-apple-token: storing for ${caller.id} failed: ${
          (e as Error).name
        }`,
      );
      return json(500, { error: "store_failed" });
    }
    console.log(
      `forge-apple-token: stored ${appleSecretName(caller.id)} (${kind})`,
    );
    return json(200, { ok: true });
  };
}
