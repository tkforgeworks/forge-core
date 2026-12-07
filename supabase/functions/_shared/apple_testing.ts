// forge_core: test helpers for the Apple functions (imported by *_test.ts
// only). A throwaway P-256 key stands in for the .p8, and a scripted fetch
// stands in for Apple, so no test touches the network.
import type { AppleConfig, Fetch } from "./apple.ts";

export async function testAppleKeys(): Promise<{
  config: AppleConfig;
  publicKey: CryptoKey;
}> {
  const pair = await crypto.subtle.generateKey(
    { name: "ECDSA", namedCurve: "P-256" },
    true,
    ["sign", "verify"],
  ) as CryptoKeyPair;
  const pkcs8 = new Uint8Array(
    await crypto.subtle.exportKey("pkcs8", pair.privateKey),
  );
  let bin = "";
  for (const b of pkcs8) bin += String.fromCharCode(b);
  const pem = `-----BEGIN PRIVATE KEY-----\n${
    btoa(bin).replace(/(.{64})/g, "$1\n")
  }\n-----END PRIVATE KEY-----\n`;
  return {
    config: {
      teamId: "TEAM123456",
      keyId: "KEY1234567",
      privateKey: pem,
      bundleId: "com.example.app",
      servicesId: "com.example.app.signin",
    },
    publicKey: pair.publicKey,
  };
}

export interface Call {
  url: string;
  form: URLSearchParams;
}

/// A fetch that records each call and answers with [reply].
export function scriptedFetch(
  reply: (call: Call) => Response | Promise<Response>,
): { fetch: Fetch; calls: Call[] } {
  const calls: Call[] = [];
  const fn: Fetch = async (input, init) => {
    const call = {
      url: String(input),
      form: new URLSearchParams(String(init?.body ?? "")),
    };
    calls.push(call);
    return await reply(call);
  };
  return { fetch: fn, calls };
}

export const jsonResponse = (status: number, body: unknown) =>
  new Response(JSON.stringify(body), {
    status,
    headers: { "content-type": "application/json" },
  });

/// An unsigned JWT-shaped string whose payload is [claims] (what Apple's
/// token endpoint returns as id_token, as far as these tests care).
export function fakeIdToken(claims: Record<string, unknown>): string {
  const enc = (v: unknown) =>
    btoa(JSON.stringify(v)).replace(/\+/g, "-").replace(/\//g, "_").replace(
      /=+$/,
      "",
    );
  return `${enc({ alg: "none" })}.${enc(claims)}.sig`;
}

export function decodeJwtPart(jwt: string, index: 0 | 1) {
  const part = jwt.split(".")[index].replace(/-/g, "+").replace(/_/g, "/");
  return JSON.parse(atob(part + "=".repeat((4 - part.length % 4) % 4)));
}
