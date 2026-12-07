import { assertEquals } from "jsr:@std/assert@1";
import { createPurgeHandler, type PurgeDeps, revokeApple } from "./handler.ts";
import {
  type Call,
  jsonResponse,
  scriptedFetch,
  testAppleKeys,
} from "../_shared/apple_testing.ts";

const A = "00000000-0000-4000-8000-0000000000a1";
const B = "00000000-0000-4000-8000-0000000000b2";

const nativeToken = JSON.stringify({
  token: "apple-refresh",
  tokenType: "refresh_token",
  clientId: "com.example.app",
});

async function setup(
  opts: {
    flagged?: string[];
    appleTokens?: Record<string, string>;
    reply?: (call: Call) => Response;
    apple?: PurgeDeps["apple"];
  } = {},
) {
  const { config } = await testAppleKeys();
  const apple = scriptedFetch(opts.reply ?? (() => jsonResponse(200, {})));
  const steps: string[] = [];
  const store = {
    listFlagged: () => Promise.resolve(opts.flagged ?? [A]),
    readAppleToken: (id: string) =>
      Promise.resolve(opts.appleTokens?.[id] ?? null),
    deleteStorage: (id: string) => {
      steps.push(`storage ${id}`);
      return Promise.resolve();
    },
    deleteVaultSecrets: (id: string) => {
      steps.push(`vault ${id}`);
      return Promise.resolve();
    },
    deleteUser: (id: string) => {
      steps.push(`auth ${id}`);
      return Promise.resolve();
    },
  };
  const handler = createPurgeHandler({
    purgeToken: "purge-secret",
    hasSecretKey: true,
    store,
    apple: opts.apple ?? { config },
    fetch: apple.fetch,
  });
  const call = () =>
    handler(
      new Request("http://localhost/forge-purge", {
        method: "POST",
        headers: { authorization: "Bearer purge-secret" },
      }),
    );
  return { call, calls: apple.calls, steps, store };
}

Deno.test("a user with no Apple token: no Apple call, purged as before", async () => {
  const { call, calls, steps } = await setup();
  const res = await call();
  assertEquals(res.status, 200);
  assertEquals(await res.json(), { purged: 1, failed: [] });
  assertEquals(calls.length, 0);
  assertEquals(steps, [`storage ${A}`, `vault ${A}`, `auth ${A}`]);
});

Deno.test("revokes with the stored client id before deleting the user", async () => {
  const { call, calls, steps } = await setup({
    appleTokens: { [A]: nativeToken },
  });
  assertEquals((await call()).status, 200);
  assertEquals(calls.length, 1);
  assertEquals(calls[0].url, "https://appleid.apple.com/auth/revoke");
  assertEquals(calls[0].form.get("client_id"), "com.example.app");
  assertEquals(calls[0].form.get("token"), "apple-refresh");
  assertEquals(calls[0].form.get("token_type_hint"), "refresh_token");
  assertEquals(steps, [`storage ${A}`, `vault ${A}`, `auth ${A}`]);
});

Deno.test("invalid_grant (already revoked) is not a failure", async () => {
  const { call, steps } = await setup({
    appleTokens: { [A]: nativeToken },
    reply: () => jsonResponse(400, { error: "invalid_grant" }),
  });
  assertEquals((await call()).status, 200);
  assertEquals(steps.at(-1), `auth ${A}`);
});

Deno.test("Apple 5xx or offline: step apple, user kept for the retry", async () => {
  for (
    const reply of [
      () => new Response("", { status: 503 }),
      () => {
        throw new TypeError("offline");
      },
      () => jsonResponse(400, { error: "invalid_client" }),
    ]
  ) {
    const { call, steps } = await setup({
      flagged: [A, B],
      appleTokens: { [A]: nativeToken },
      reply,
    });
    const res = await call();
    assertEquals(res.status, 207);
    const body = await res.json();
    assertEquals(body.purged, 1);
    assertEquals(body.failed.length, 1);
    assertEquals([body.failed[0].id, body.failed[0].step], [A, "apple"]);
    assertEquals(JSON.stringify(body).includes("apple-refresh"), false);
    // A is untouched; B (no Apple token) still goes.
    assertEquals(steps, [`storage ${B}`, `vault ${B}`, `auth ${B}`]);
  }
});

Deno.test("Apple secrets missing while a user has a token: step apple, not skipped", async () => {
  const { call, calls, steps } = await setup({
    appleTokens: { [A]: nativeToken },
    apple: { missing: ["APPLE_PRIVATE_KEY"] },
  });
  const res = await call();
  assertEquals(res.status, 207);
  assertEquals((await res.json()).failed[0].step, "apple");
  assertEquals([calls.length, steps.length], [0, 0]);
});

Deno.test("Apple secrets missing but no token: purge goes ahead", async () => {
  const { call } = await setup({ apple: { missing: ["APPLE_KEY_ID"] } });
  assertEquals((await call()).status, 200);
});

Deno.test("revokeApple: unreadable secret is skipped, a read failure is step apple", async () => {
  const { store } = await setup();
  const { config } = await testAppleKeys();
  const apple = scriptedFetch(() => jsonResponse(200, {}));
  assertEquals(
    await revokeApple(A, {
      store: { ...store, readAppleToken: () => Promise.resolve("garbage") },
      apple: { config },
      fetch: apple.fetch,
    }),
    "none",
  );
  assertEquals(apple.calls.length, 0);
  try {
    await revokeApple(A, {
      store: {
        ...store,
        readAppleToken: () => Promise.reject(new Error("db")),
      },
      apple: { config },
      fetch: apple.fetch,
    });
    throw new Error("should have thrown");
  } catch (e) {
    assertEquals((e as { step?: string }).step, "apple");
  }
});

Deno.test("the shared token is still required", async () => {
  const { config } = await testAppleKeys();
  const handler = createPurgeHandler({
    purgeToken: "purge-secret",
    hasSecretKey: true,
    store: {} as PurgeDeps["store"],
    apple: { config },
    fetch: scriptedFetch(() => jsonResponse(200, {})).fetch,
  });
  const res = await handler(
    new Request("http://localhost/forge-purge", {
      method: "POST",
      headers: { authorization: "Bearer wrong" },
    }),
  );
  assertEquals(res.status, 401);
});
