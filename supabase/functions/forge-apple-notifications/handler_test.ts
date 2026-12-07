import { assertEquals } from "jsr:@std/assert@1";
import {
  createLocalJWKSet,
  exportJWK,
  generateKeyPair,
  SignJWT,
} from "jsr:@panva/jose@6.3.0";
import { createNotificationHandler } from "./handler.ts";

const USER = "00000000-0000-4000-8000-0000000000a1";
const NOW = new Date("2026-12-07T12:00:00Z");

// Apple signs with RS256 keys published at /auth/keys; a local pair and a
// local JWKS stand in for them.
const apple = await generateKeyPair("RS256");
const impostor = await generateKeyPair("RS256");
const jwk = {
  ...(await exportJWK(apple.publicKey)),
  kid: "apple-kid",
  alg: "RS256",
};
const keys = createLocalJWKSet({ keys: [jwk] });

async function payload(
  events: Record<string, unknown>,
  opts: { aud?: string; iss?: string; key?: CryptoKey; iat?: Date } = {},
) {
  return await new SignJWT({ events: JSON.stringify(events) })
    .setProtectedHeader({ alg: "RS256", kid: "apple-kid" })
    .setIssuer(opts.iss ?? "https://appleid.apple.com")
    .setAudience(opts.aud ?? "com.example.app")
    .setIssuedAt(opts.iat ?? NOW)
    .setJti("jti-1")
    .sign(opts.key ?? apple.privateKey);
}

function setup(known: Record<string, string> = { "apple-sub": USER }) {
  const actions: string[] = [];
  const handler = createNotificationHandler({
    keys,
    audiences: ["com.example.app", "com.example.app.signin"],
    now: () => NOW,
    userForAppleSub: (sub) => Promise.resolve(known[sub] ?? null),
    signOutEverywhere: (id) => {
      actions.push(`signOut ${id}`);
      return Promise.resolve();
    },
    deleteAppleToken: (id) => {
      actions.push(`forgetToken ${id}`);
      return Promise.resolve();
    },
    flagForDeletion: (id) => {
      actions.push(`flag ${id}`);
      return Promise.resolve();
    },
  });
  const send = (body: unknown) =>
    handler(
      new Request("http://localhost/forge-apple-notifications", {
        method: "POST",
        headers: { "content-type": "application/json" },
        body: JSON.stringify(body),
      }),
    );
  return { send, actions };
}

const event = (type: string, sub = "apple-sub") => ({
  type,
  sub,
  event_time: NOW.getTime(),
});

Deno.test("consent-revoked signs the user out and forgets the token", async () => {
  const { send, actions } = setup();
  const res = await send({ payload: await payload(event("consent-revoked")) });
  assertEquals(res.status, 200);
  assertEquals(await res.json(), { ok: true, handled: true });
  assertEquals(actions, [`signOut ${USER}`, `forgetToken ${USER}`]);
});

Deno.test("account-delete flags the account for the purge", async () => {
  const { send, actions } = setup();
  const res = await send({
    payload: await payload(event("account-delete"), {
      aud: "com.example.app.signin",
    }),
  });
  assertEquals(res.status, 200);
  assertEquals(actions, [`flag ${USER}`]);
});

Deno.test("email-disabled and email-enabled change nothing", async () => {
  for (const type of ["email-disabled", "email-enabled"]) {
    const { send, actions } = setup();
    const res = await send({ payload: await payload(event(type)) });
    assertEquals(res.status, 200, type);
    assertEquals(await res.json(), { ok: true, handled: false });
    assertEquals(actions, []);
  }
});

Deno.test("an unknown Apple user is a 200 with no side effects", async () => {
  const { send, actions } = setup({});
  const res = await send({ payload: await payload(event("account-delete")) });
  assertEquals(res.status, 200);
  assertEquals(await res.json(), { ok: true, handled: false });
  assertEquals(actions, []);
});

Deno.test("a bad signature, wrong aud, wrong iss or stale iat is 400, nothing done", async () => {
  const cases = {
    signature: await payload(event("account-delete"), {
      key: impostor.privateKey,
    }),
    aud: await payload(event("account-delete"), { aud: "com.other.app" }),
    iss: await payload(event("account-delete"), {
      iss: "https://evil.example",
    }),
    iat: await payload(event("account-delete"), {
      iat: new Date(NOW.getTime() - 3 * 24 * 3600 * 1000),
    }),
  };
  for (const [name, jws] of Object.entries(cases)) {
    const { send, actions } = setup();
    const res = await send({ payload: jws });
    assertEquals(res.status, 400, name);
    assertEquals(actions, [], name);
  }
});

Deno.test("no payload, or no event subject, is 400", async () => {
  const { send, actions } = setup();
  assertEquals((await send({})).status, 400);
  assertEquals(
    (await send({ payload: await payload({ type: "account-delete" }) })).status,
    400,
  );
  assertEquals(actions, []);
});

Deno.test("a database failure is 500 so Apple retries", async () => {
  const handler = createNotificationHandler({
    keys,
    audiences: ["com.example.app"],
    now: () => NOW,
    userForAppleSub: () => Promise.reject(new Error("db down")),
    signOutEverywhere: () => Promise.resolve(),
    deleteAppleToken: () => Promise.resolve(),
    flagForDeletion: () => Promise.resolve(),
  });
  const res = await handler(
    new Request("http://localhost/", {
      method: "POST",
      body: JSON.stringify({ payload: await payload(event("account-delete")) }),
    }),
  );
  assertEquals(res.status, 500);
});

Deno.test("no audiences configured: 503", async () => {
  const handler = createNotificationHandler({
    keys,
    audiences: [],
    userForAppleSub: () => Promise.resolve(null),
    signOutEverywhere: () => Promise.resolve(),
    deleteAppleToken: () => Promise.resolve(),
    flagForDeletion: () => Promise.resolve(),
  });
  const res = await handler(
    new Request("http://localhost/", { method: "POST", body: "{}" }),
  );
  assertEquals(res.status, 503);
});
