// forge_core: Sign in with Apple, server side (FC-15). Mints the short-lived
// client secret Apple's REST endpoints want, and wraps the three calls the
// Edge Functions make: redeem an authorization code, validate a refresh
// token, revoke a token. Never logs a token, code or key.
//
// Secrets (Edge Function env): APPLE_TEAM_ID, APPLE_KEY_ID,
// APPLE_PRIVATE_KEY (the .p8 PEM), APPLE_BUNDLE_ID (native iOS client),
// APPLE_SERVICES_ID (OAuth client, Android and web).

export const APPLE_ISSUER = "https://appleid.apple.com";
export const APPLE_TOKEN_URL = "https://appleid.apple.com/auth/token";
export const APPLE_REVOKE_URL = "https://appleid.apple.com/auth/revoke";
export const APPLE_KEYS_URL = "https://appleid.apple.com/auth/keys";

/// How long a minted client secret lives. Apple allows six months; these are
/// used within the second they are made.
const SECRET_TTL_SECONDS = 300;

export interface AppleConfig {
  teamId: string;
  keyId: string;
  privateKey: string;
  bundleId: string;
  servicesId: string;
}

/// Which flow a token came from, which fixes the client it was issued to:
/// the bundle ID for the native iOS sheet, the Services ID for Supabase's
/// OAuth flow.
export type ClientKind = "native" | "oauth";

export type AppleTokenType = "refresh_token" | "access_token";

/// What the Vault secret `forge_user_<user_id>_apple` holds, as JSON.
export interface StoredAppleToken {
  token: string;
  tokenType: AppleTokenType;
  clientId: string;
}

/// An Apple call that did not succeed. [code] is Apple's `error` value when
/// it sent one (`invalid_grant`, `invalid_client`, …).
export class AppleError extends Error {
  constructor(
    message: string,
    readonly status: number,
    readonly code?: string,
  ) {
    super(message);
    this.name = "AppleError";
  }
}

export type Fetch = typeof fetch;

const ENV_NAMES = {
  teamId: "APPLE_TEAM_ID",
  keyId: "APPLE_KEY_ID",
  privateKey: "APPLE_PRIVATE_KEY",
  bundleId: "APPLE_BUNDLE_ID",
  servicesId: "APPLE_SERVICES_ID",
} as const;

/// The config from [get] (default: the Edge Function env), or the names of
/// the secrets that are missing.
export function appleConfigFromEnv(
  get: (name: string) => string | undefined = (n) => Deno.env.get(n),
): { config: AppleConfig } | { missing: string[] } {
  const values: Partial<Record<keyof AppleConfig, string>> = {};
  const missing: string[] = [];
  for (const [key, name] of Object.entries(ENV_NAMES)) {
    const value = (get(name) ?? "").trim();
    if (value) values[key as keyof AppleConfig] = value;
    else missing.push(name);
  }
  return missing.length ? { missing } : { config: values as AppleConfig };
}

export function clientIdFor(config: AppleConfig, kind: ClientKind): string {
  return kind === "native" ? config.bundleId : config.servicesId;
}

/// The Vault secret name for a user's Apple token; `forge_user_<id>_*` is
/// what forge_delete_user_secrets() sweeps.
export function appleSecretName(userId: string): string {
  return `forge_user_${userId}_apple`;
}

function b64url(bytes: Uint8Array): string {
  let s = "";
  for (const b of bytes) s += String.fromCharCode(b);
  return btoa(s).replace(/\+/g, "-").replace(/\//g, "_").replace(/=+$/, "");
}

const b64urlJson = (value: unknown) =>
  b64url(new TextEncoder().encode(JSON.stringify(value)));

function pemToPkcs8(pem: string): ArrayBuffer {
  const body = pem
    .replace(/-----BEGIN PRIVATE KEY-----/, "")
    .replace(/-----END PRIVATE KEY-----/, "")
    .replace(/\s+/g, "");
  if (!body) throw new Error("APPLE_PRIVATE_KEY is not a PKCS#8 PEM");
  const bin = atob(body);
  const out = new Uint8Array(new ArrayBuffer(bin.length));
  for (let i = 0; i < bin.length; i++) out[i] = bin.charCodeAt(i);
  return out.buffer;
}

/// The client secret for [clientId]: an ES256 JWT signed with the .p8 key,
/// with the claim layout of scripts/apple-client-secret.mjs (iss Team ID,
/// aud Apple, sub the client id) but a five-minute life.
export async function mintClientSecret(
  config: AppleConfig,
  clientId: string,
  nowMs: number = Date.now(),
): Promise<string> {
  const key = await crypto.subtle.importKey(
    "pkcs8",
    pemToPkcs8(config.privateKey),
    { name: "ECDSA", namedCurve: "P-256" },
    false,
    ["sign"],
  );
  const iat = Math.floor(nowMs / 1000);
  const header = { alg: "ES256", kid: config.keyId, typ: "JWT" };
  const payload = {
    iss: config.teamId,
    iat,
    exp: iat + SECRET_TTL_SECONDS,
    aud: APPLE_ISSUER,
    sub: clientId,
  };
  const input = `${b64urlJson(header)}.${b64urlJson(payload)}`;
  // WebCrypto's ECDSA signature is already the raw r||s Apple expects.
  const signature = new Uint8Array(
    await crypto.subtle.sign(
      { name: "ECDSA", hash: "SHA-256" },
      key,
      new TextEncoder().encode(input),
    ),
  );
  return `${input}.${b64url(signature)}`;
}

async function postForm(
  fetchFn: Fetch,
  url: string,
  form: Record<string, string>,
): Promise<Response> {
  try {
    return await fetchFn(url, {
      method: "POST",
      headers: { "content-type": "application/x-www-form-urlencoded" },
      body: new URLSearchParams(form).toString(),
    });
  } catch (e) {
    throw new AppleError(
      `Apple unreachable: ${(e as Error).name}`,
      0,
      "network",
    );
  }
}

async function failure(res: Response, what: string): Promise<AppleError> {
  let code: string | undefined;
  try {
    const body = await res.json();
    if (typeof body?.error === "string") code = body.error;
  } catch (_) {
    // not JSON; the status says enough
  }
  return new AppleError(`${what}: HTTP ${res.status}`, res.status, code);
}

/// The `sub` of an id_token Apple just returned over TLS (no signature
/// check needed: it came straight from Apple's token endpoint).
export function idTokenSubject(idToken: unknown): string | undefined {
  if (typeof idToken !== "string") return undefined;
  const part = idToken.split(".")[1];
  if (!part) return undefined;
  try {
    const padded = part.replace(/-/g, "+").replace(/_/g, "/");
    const json = JSON.parse(
      atob(padded + "=".repeat((4 - padded.length % 4) % 4)),
    );
    return typeof json?.sub === "string" ? json.sub : undefined;
  } catch (_) {
    return undefined;
  }
}

/// Redeems a native authorization code (client: the bundle ID) for a
/// refresh token. Throws AppleError (`invalid_grant` for a used or expired
/// code).
export async function exchangeAuthorizationCode(
  config: AppleConfig,
  code: string,
  fetchFn: Fetch = fetch,
): Promise<{ refreshToken: string; subject?: string }> {
  const clientId = config.bundleId;
  const res = await postForm(fetchFn, APPLE_TOKEN_URL, {
    grant_type: "authorization_code",
    code,
    client_id: clientId,
    client_secret: await mintClientSecret(config, clientId),
  });
  if (!res.ok) throw await failure(res, "code exchange");
  const body = await res.json();
  if (typeof body?.refresh_token !== "string" || !body.refresh_token) {
    throw new AppleError("code exchange: no refresh_token", res.status);
  }
  return {
    refreshToken: body.refresh_token,
    subject: idTokenSubject(body.id_token),
  };
}

/// Checks a refresh token GoTrue obtained in the OAuth flow (client: the
/// Services ID) is live. Returns the id_token's subject when Apple sent one.
/// Throws AppleError (`invalid_grant` for a dead token).
export async function validateRefreshToken(
  config: AppleConfig,
  refreshToken: string,
  fetchFn: Fetch = fetch,
): Promise<{ subject?: string }> {
  const clientId = config.servicesId;
  const res = await postForm(fetchFn, APPLE_TOKEN_URL, {
    grant_type: "refresh_token",
    refresh_token: refreshToken,
    client_id: clientId,
    client_secret: await mintClientSecret(config, clientId),
  });
  if (!res.ok) throw await failure(res, "refresh token check");
  const body = await res.json().catch(() => ({}));
  return { subject: idTokenSubject(body?.id_token) };
}

/// Revokes [stored] with the client it was issued to. "revoked" on 200,
/// "gone" when Apple says `invalid_grant` (already revoked or expired), so
/// a retry is idempotent. Anything else throws AppleError.
export async function revokeToken(
  config: AppleConfig,
  stored: StoredAppleToken,
  fetchFn: Fetch = fetch,
): Promise<"revoked" | "gone"> {
  const res = await postForm(fetchFn, APPLE_REVOKE_URL, {
    client_id: stored.clientId,
    client_secret: await mintClientSecret(config, stored.clientId),
    token: stored.token,
    token_type_hint: stored.tokenType,
  });
  if (res.ok) return "revoked";
  const err = await failure(res, "revoke");
  if (res.status === 400 && err.code === "invalid_grant") return "gone";
  throw err;
}

/// Parses the Vault secret; null for anything that is not a stored token.
export function parseStoredToken(raw: string | null): StoredAppleToken | null {
  if (!raw) return null;
  try {
    const v = JSON.parse(raw);
    if (
      typeof v?.token === "string" && v.token &&
      (v.tokenType === "refresh_token" || v.tokenType === "access_token") &&
      typeof v?.clientId === "string" && v.clientId
    ) {
      return { token: v.token, tokenType: v.tokenType, clientId: v.clientId };
    }
  } catch (_) {
    // fall through
  }
  return null;
}

export function json(status: number, body: unknown): Response {
  return new Response(JSON.stringify(body), {
    status,
    headers: { "content-type": "application/json" },
  });
}

/// The project's secret key: Supabase injects the new keys as a JSON
/// dictionary; the legacy service-role key is the fallback.
export function adminKey(
  get: (name: string) => string | undefined = (n) => Deno.env.get(n),
): string {
  const dict = get("SUPABASE_SECRET_KEYS");
  if (dict) {
    try {
      const parsed = JSON.parse(dict) as Record<string, string> | string[];
      const values = Array.isArray(parsed) ? parsed : Object.values(parsed);
      const first = values.find((v) => typeof v === "string" && v.length > 0);
      if (first) return first;
    } catch (_) {
      // fall through
    }
  }
  return get("SUPABASE_SERVICE_ROLE_KEY") ?? "";
}
