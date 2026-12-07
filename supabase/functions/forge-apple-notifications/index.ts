// forge_core: Edge Function entry for forge-apple-notifications (see
// handler.ts). Deploy with --no-verify-jwt: the caller is Apple.
import { createClient } from "jsr:@supabase/supabase-js@2";
import { createRemoteJWKSet } from "jsr:@panva/jose@6.3.0";
import { adminKey, APPLE_KEYS_URL } from "../_shared/apple.ts";
import { createNotificationHandler } from "./handler.ts";

const supabase = createClient(Deno.env.get("SUPABASE_URL")!, adminKey(), {
  auth: { persistSession: false, autoRefreshToken: false },
});

async function rpc(name: string, args: Record<string, unknown>) {
  const { data, error } = await supabase.rpc(name, args);
  if (error) throw new Error(`${name}: ${error.message}`);
  return data;
}

Deno.serve(createNotificationHandler({
  // Fetched on first use and cached for this instance's life.
  keys: createRemoteJWKSet(new URL(APPLE_KEYS_URL)),
  audiences: [
    Deno.env.get("APPLE_BUNDLE_ID") ?? "",
    Deno.env.get("APPLE_SERVICES_ID") ?? "",
  ].filter((a) => a.trim().length > 0),
  async userForAppleSub(sub) {
    return (await rpc("forge_user_for_apple_sub", { apple_sub: sub })) ?? null;
  },
  async signOutEverywhere(userId) {
    await rpc("forge_sign_out_user", { target_user: userId });
  },
  async deleteAppleToken(userId) {
    await rpc("forge_delete_apple_token", { target_user: userId });
  },
  async flagForDeletion(userId) {
    await rpc("forge_flag_account_deletion", { target_user: userId });
  },
}));
