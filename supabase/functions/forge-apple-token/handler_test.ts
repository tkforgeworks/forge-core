import { assertEquals } from "jsr:@std/assert@1";
import { createTokenHandler, type TokenDeps } from "./handler.ts";
import {
  type Call,
  fakeIdToken,
  jsonResponse,
  scriptedFetch,
  testAppleKeys,
} from "../_shared/apple_testing.ts";

const USER = "00000000-0000-4000-8000-0000000000a1";

async function setup(
  reply: (call: Call) => Response,
  overrides: Partial<TokenDeps> = {},
) {
  const { config } = await testAppleKeys();
  const apple = scriptedFetch(reply);
  const stored: [string, unknown][] = [];
  const handler = createTokenHandler({
    apple: { config },
    fetch: apple.fetch,
    getCaller: (jwt) =>
      Promise.resolve(
        jwt === "user-jwt" ? { id: USER, appleSubjects: ["apple-sub"] } : null,
      ),
    store: (id, tokenJson) => {
      stored.push([id, JSON.parse(tokenJson)]);
      return Promise.resolve();
    },
    ...overrides,
  });
  return { handler, calls: apple.calls, stored };
}

const post = (body: unknown, jwt = "user-jwt") =>
  new Request("http://localhost/forge-apple-token", {
    method: "POST",
    headers: {
      authorization: `Bearer ${jwt}`,
      "content-type": "application/json",
    },
    body: JSON.stringify(body),
  });

const appleOk = () =>
  jsonResponse(200, {
    refresh_token: "apple-refresh",
    id_token: fakeIdToken({ sub: "apple-sub" }),
  });

Deno.test("native: redeems the code with the bundle ID and stores the refresh token", async () => {
  const { handler, calls, stored } = await setup(appleOk);
  const res = await handler(
    post({ clientKind: "native", authorizationCode: "code-1" }),
  );
  assertEquals(res.status, 200);
  assertEquals(calls.length, 1);
  assertEquals(calls[0].form.get("grant_type"), "authorization_code");
  assertEquals(calls[0].form.get("client_id"), "com.example.app");
  assertEquals(stored, [[USER, {
    token: "apple-refresh",
    tokenType: "refresh_token",
    clientId: "com.example.app",
  }]]);
});

Deno.test("oauth: checks GoTrue's refresh token with the Services ID, then stores it", async () => {
  const { handler, calls, stored } = await setup(() =>
    jsonResponse(200, { id_token: fakeIdToken({ sub: "apple-sub" }) })
  );
  const res = await handler(
    post({ clientKind: "oauth", refreshToken: "gotrue-provider-refresh" }),
  );
  assertEquals(res.status, 200);
  assertEquals(calls[0].form.get("grant_type"), "refresh_token");
  assertEquals(calls[0].form.get("client_id"), "com.example.app.signin");
  assertEquals(stored, [[USER, {
    token: "gotrue-provider-refresh",
    tokenType: "refresh_token",
    clientId: "com.example.app.signin",
  }]]);
});

Deno.test("no valid session: 401 before anything else", async () => {
  const { handler, calls, stored } = await setup(appleOk);
  const res = await handler(
    post({ clientKind: "native", authorizationCode: "c" }, "nope"),
  );
  assertEquals(res.status, 401);
  assertEquals([calls.length, stored.length], [0, 0]);
});

Deno.test("malformed bodies are 400", async () => {
  const { handler, calls } = await setup(appleOk);
  for (
    const body of [
      {},
      { clientKind: "native" },
      { clientKind: "oauth", authorizationCode: "c" },
      { clientKind: "other", refreshToken: "r" },
    ]
  ) {
    assertEquals((await handler(post(body))).status, 400, JSON.stringify(body));
  }
  assertEquals(calls.length, 0);
});

Deno.test("a dead code is 400; Apple down is 502; nothing stored", async () => {
  const { handler, stored } = await setup(() =>
    jsonResponse(400, { error: "invalid_grant" })
  );
  const res = await handler(
    post({ clientKind: "native", authorizationCode: "used" }),
  );
  assertEquals(res.status, 400);
  assertEquals(await res.json(), { error: "invalid_grant" });
  const down = await setup(() => new Response("", { status: 503 }));
  assertEquals(
    (await down.handler(post({ clientKind: "oauth", refreshToken: "r" })))
      .status,
    502,
  );
  assertEquals([stored.length, down.stored.length], [0, 0]);
});

Deno.test("a token for a different Apple user is refused", async () => {
  const { handler, stored } = await setup(() =>
    jsonResponse(200, {
      refresh_token: "r",
      id_token: fakeIdToken({ sub: "someone-else" }),
    })
  );
  const res = await handler(
    post({ clientKind: "native", authorizationCode: "c" }),
  );
  assertEquals(res.status, 400);
  assertEquals(await res.json(), { error: "wrong_user" });
  assertEquals(stored.length, 0);
});

Deno.test("missing Apple secrets: 503, no Apple call", async () => {
  const { handler, calls } = await setup(appleOk, {
    apple: { missing: ["APPLE_PRIVATE_KEY"] },
  });
  const res = await handler(
    post({ clientKind: "native", authorizationCode: "c" }),
  );
  assertEquals(res.status, 503);
  assertEquals(calls.length, 0);
});

Deno.test("a failed Vault write is 500", async () => {
  const { handler } = await setup(appleOk, {
    store: () => Promise.reject(new Error("vault")),
  });
  assertEquals(
    (await handler(post({ clientKind: "native", authorizationCode: "c" })))
      .status,
    500,
  );
});
