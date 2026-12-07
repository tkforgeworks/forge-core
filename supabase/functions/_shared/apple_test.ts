import { assert, assertEquals, assertRejects } from "jsr:@std/assert@1";
import {
  appleConfigFromEnv,
  AppleError,
  appleSecretName,
  clientIdFor,
  exchangeAuthorizationCode,
  idTokenSubject,
  mintClientSecret,
  parseStoredToken,
  revokeToken,
  validateRefreshToken,
} from "./apple.ts";
import {
  decodeJwtPart,
  fakeIdToken,
  jsonResponse,
  scriptedFetch,
  testAppleKeys,
} from "./apple_testing.ts";

function b64urlToBytes(s: string): Uint8Array<ArrayBuffer> {
  const b = s.replace(/-/g, "+").replace(/_/g, "/");
  const bin = atob(b + "=".repeat((4 - b.length % 4) % 4));
  const out = new Uint8Array(new ArrayBuffer(bin.length));
  for (let i = 0; i < bin.length; i++) out[i] = bin.charCodeAt(i);
  return out;
}

Deno.test("mintClientSecret: ES256 JWT with Apple's claims, verifiable", async () => {
  const { config, publicKey } = await testAppleKeys();
  const now = Date.UTC(2026, 11, 7, 12, 0, 0);
  const jwt = await mintClientSecret(config, config.servicesId, now);
  const [h, p, s] = jwt.split(".");
  assertEquals(decodeJwtPart(jwt, 0), {
    alg: "ES256",
    kid: "KEY1234567",
    typ: "JWT",
  });
  assertEquals(decodeJwtPart(jwt, 1), {
    iss: "TEAM123456",
    iat: now / 1000,
    exp: now / 1000 + 300,
    aud: "https://appleid.apple.com",
    sub: "com.example.app.signin",
  });
  const signature = b64urlToBytes(s);
  assertEquals(signature.length, 64); // raw r||s, not DER
  assert(
    await crypto.subtle.verify(
      { name: "ECDSA", hash: "SHA-256" },
      publicKey,
      signature,
      new TextEncoder().encode(`${h}.${p}`),
    ),
  );
});

Deno.test("the client id follows the flow the token came from", async () => {
  const { config } = await testAppleKeys();
  assertEquals(clientIdFor(config, "native"), "com.example.app");
  assertEquals(clientIdFor(config, "oauth"), "com.example.app.signin");
  const native = await mintClientSecret(config, clientIdFor(config, "native"));
  assertEquals(decodeJwtPart(native, 1).sub, "com.example.app");
});

Deno.test("appleConfigFromEnv names every missing secret", () => {
  const env: Record<string, string> = {
    APPLE_TEAM_ID: "T",
    APPLE_KEY_ID: "K",
    APPLE_PRIVATE_KEY: " ",
  };
  assertEquals(appleConfigFromEnv((n) => env[n]), {
    missing: ["APPLE_PRIVATE_KEY", "APPLE_BUNDLE_ID", "APPLE_SERVICES_ID"],
  });
  env.APPLE_PRIVATE_KEY = "pem";
  env.APPLE_BUNDLE_ID = "b";
  env.APPLE_SERVICES_ID = "s";
  assert("config" in appleConfigFromEnv((n) => env[n]));
});

Deno.test("exchangeAuthorizationCode redeems with the bundle ID", async () => {
  const { config } = await testAppleKeys();
  const apple = scriptedFetch(() =>
    jsonResponse(200, {
      access_token: "a",
      refresh_token: "r-native",
      id_token: fakeIdToken({ sub: "apple-sub" }),
    })
  );
  const r = await exchangeAuthorizationCode(config, "the-code", apple.fetch);
  assertEquals(r, { refreshToken: "r-native", subject: "apple-sub" });
  const call = apple.calls[0];
  assertEquals(call.url, "https://appleid.apple.com/auth/token");
  assertEquals(call.form.get("grant_type"), "authorization_code");
  assertEquals(call.form.get("code"), "the-code");
  assertEquals(call.form.get("client_id"), "com.example.app");
  assertEquals(
    decodeJwtPart(call.form.get("client_secret")!, 1).sub,
    "com.example.app",
  );
});

Deno.test("a used code is an AppleError with Apple's code", async () => {
  const { config } = await testAppleKeys();
  const apple = scriptedFetch(() =>
    jsonResponse(400, { error: "invalid_grant" })
  );
  const err = await assertRejects(
    () => exchangeAuthorizationCode(config, "c", apple.fetch),
    AppleError,
  );
  assertEquals([err.status, err.code], [400, "invalid_grant"]);
});

Deno.test("validateRefreshToken checks with the Services ID", async () => {
  const { config } = await testAppleKeys();
  const apple = scriptedFetch(() =>
    jsonResponse(200, { id_token: fakeIdToken({ sub: "s1" }) })
  );
  assertEquals(
    await validateRefreshToken(config, "r-oauth", apple.fetch),
    { subject: "s1" },
  );
  const form = apple.calls[0].form;
  assertEquals(form.get("grant_type"), "refresh_token");
  assertEquals(form.get("refresh_token"), "r-oauth");
  assertEquals(form.get("client_id"), "com.example.app.signin");
});

Deno.test("revokeToken: 200 revoked, invalid_grant gone, else throws", async () => {
  const { config } = await testAppleKeys();
  const stored = {
    token: "r",
    tokenType: "refresh_token" as const,
    clientId: "com.example.app",
  };
  let reply = jsonResponse(200, {});
  const apple = scriptedFetch(() => reply);
  assertEquals(await revokeToken(config, stored, apple.fetch), "revoked");
  const form = apple.calls[0].form;
  assertEquals(apple.calls[0].url, "https://appleid.apple.com/auth/revoke");
  assertEquals(form.get("client_id"), "com.example.app");
  assertEquals(form.get("token"), "r");
  assertEquals(form.get("token_type_hint"), "refresh_token");
  assertEquals(
    decodeJwtPart(form.get("client_secret")!, 1).sub,
    "com.example.app",
  );

  reply = jsonResponse(400, { error: "invalid_grant" });
  assertEquals(await revokeToken(config, stored, apple.fetch), "gone");

  reply = jsonResponse(400, { error: "invalid_client" });
  await assertRejects(
    () => revokeToken(config, stored, apple.fetch),
    AppleError,
  );
  reply = new Response("down", { status: 503 });
  await assertRejects(
    () => revokeToken(config, stored, apple.fetch),
    AppleError,
  );
  const offline = scriptedFetch(() => {
    throw new TypeError("connection refused");
  });
  const err = await assertRejects(
    () => revokeToken(config, stored, offline.fetch),
    AppleError,
  );
  assertEquals(err.code, "network");
});

Deno.test("stored tokens and helpers", () => {
  assertEquals(appleSecretName("u1"), "forge_user_u1_apple");
  assertEquals(
    parseStoredToken(
      '{"token":"t","tokenType":"refresh_token","clientId":"c"}',
    ),
    { token: "t", tokenType: "refresh_token", clientId: "c" },
  );
  assertEquals(parseStoredToken(null), null);
  assertEquals(parseStoredToken("not json"), null);
  assertEquals(
    parseStoredToken('{"token":"t","tokenType":"x","clientId":"c"}'),
    null,
  );
  assertEquals(idTokenSubject(fakeIdToken({ sub: "abc" })), "abc");
  assertEquals(idTokenSubject("garbage"), undefined);
  assertEquals(idTokenSubject(undefined), undefined);
});
