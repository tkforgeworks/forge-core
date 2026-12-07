// forge_core: Edge Function entry for forge-apple-token (see handler.ts).
// Deploy WITH JWT verification: the caller is a signed-in user.
import { createClient } from "jsr:@supabase/supabase-js@2";
import { adminKey, appleConfigFromEnv } from "../_shared/apple.ts";
import { createTokenHandler } from "./handler.ts";

const supabase = createClient(Deno.env.get("SUPABASE_URL")!, adminKey(), {
  auth: { persistSession: false, autoRefreshToken: false },
});

Deno.serve(createTokenHandler({
  apple: appleConfigFromEnv(),
  fetch,
  async getCaller(jwt) {
    const { data, error } = await supabase.auth.getUser(jwt);
    if (error || !data.user) return null;
    const appleSubjects = (data.user.identities ?? [])
      .filter((i) => i.provider === "apple")
      .map((i) => String(i.identity_data?.sub ?? i.id));
    return { id: data.user.id, appleSubjects };
  },
  async store(userId, tokenJson) {
    const { error } = await supabase.rpc("forge_store_apple_token", {
      target_user: userId,
      token_json: tokenJson,
    });
    if (error) throw new Error(error.message);
  },
}));
