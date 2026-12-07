// forge_core: purge every account flagged for deletion (spec: Account
// deletion). Called by the database (pg_net, on request and every 15
// minutes) with a shared token; deployed with --no-verify-jwt because the
// caller is not a user. The loop is in handler.ts; this file wires it to
// the project. Logs ids only, never data.
import { createClient } from "jsr:@supabase/supabase-js@2";
import { adminKey, appleConfigFromEnv } from "../_shared/apple.ts";
import { createPurgeHandler, StepError } from "./handler.ts";

const url = Deno.env.get("SUPABASE_URL")!;
const secretKey = adminKey();
const supabase = createClient(url, secretKey, {
  auth: { persistSession: false, autoRefreshToken: false },
});
type Client = typeof supabase;

/// A database function an app has not installed yet is not a failure.
const missingFunction = (error: { message: string; code?: string }) =>
  /function .* does not exist/i.test(error.message) ||
  error.code === "PGRST202";

Deno.serve(createPurgeHandler({
  purgeToken: Deno.env.get("FORGE_PURGE_TOKEN") ?? "",
  hasSecretKey: secretKey.length > 0,
  apple: appleConfigFromEnv(),
  fetch,
  store: {
    async listFlagged() {
      const { data, error } = await supabase
        .from("accounts")
        .select("id")
        .not("deletion_requested_at", "is", null)
        .limit(100);
      if (error) throw new Error(error.message);
      return (data ?? []).map((row) => row.id as string);
    },
    async readAppleToken(userId) {
      const { data, error } = await supabase.rpc("forge_read_apple_token", {
        target_user: userId,
      });
      if (error) {
        if (missingFunction(error)) return null;
        throw new StepError("apple", error.message);
      }
      return (data as string | null) ?? null;
    },
    deleteStorage: (userId) => deleteStorage(supabase, userId),
    async deleteVaultSecrets(userId) {
      // Secrets an app or forge_core stored per user, named
      // forge_user_<id>_* (the Apple token, FC-15).
      const { error } = await supabase.rpc("forge_delete_user_secrets", {
        target_user: userId,
      });
      if (error && !missingFunction(error)) {
        throw new StepError("vault", error.message);
      }
    },
    async deleteUser(userId) {
      const { error } = await supabase.auth.admin.deleteUser(userId);
      if (error) throw new StepError("auth", error.message);
    },
  },
}));

// Every object under <user_id>/ in every bucket, walking folders.
async function deleteStorage(client: Client, userId: string) {
  const { data: buckets, error } = await client.storage.listBuckets();
  if (error) throw new StepError("storage.listBuckets", error.message);
  for (const bucket of buckets ?? []) {
    const paths = await listAll(client, bucket.name, userId);
    for (let i = 0; i < paths.length; i += 100) {
      const { error: rmError } = await client.storage
        .from(bucket.name)
        .remove(paths.slice(i, i + 100));
      if (rmError) {
        throw new StepError(`storage.remove:${bucket.name}`, rmError.message);
      }
    }
  }
}

async function listAll(
  client: Client,
  bucket: string,
  prefix: string,
): Promise<string[]> {
  const out: string[] = [];
  let offset = 0;
  const limit = 1000;
  while (true) {
    const { data, error } = await client.storage
      .from(bucket)
      .list(prefix, { limit, offset });
    if (error) throw new StepError(`storage.list:${bucket}`, error.message);
    for (const item of data ?? []) {
      const path = `${prefix}/${item.name}`;
      // Folders come back without an id; recurse into them.
      if (item.id === null || item.id === undefined) {
        out.push(...(await listAll(client, bucket, path)));
      } else {
        out.push(path);
      }
    }
    if ((data?.length ?? 0) < limit) return out;
    offset += limit;
  }
}
