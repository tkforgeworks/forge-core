// forge_core: the purge loop (spec: Account deletion), separated from the
// Supabase wiring in index.ts so it can be tested. For each flagged account:
// revoke the user's Apple token if one is stored (FC-15), delete the user's
// Storage objects, the user's Vault secrets, then the auth user, which
// cascades to accounts and the app's tables. A failing step leaves the
// account flagged; pg_cron calls again in 15 minutes. Logs ids only.
import {
  AppleConfig,
  AppleError,
  Fetch,
  json,
  parseStoredToken,
  revokeToken,
} from "../_shared/apple.ts";

export interface PurgeStore {
  /// Up to 100 flagged account ids.
  listFlagged(): Promise<string[]>;
  /// The raw forge_user_<id>_apple secret, or null.
  readAppleToken(userId: string): Promise<string | null>;
  deleteStorage(userId: string): Promise<void>;
  deleteVaultSecrets(userId: string): Promise<void>;
  deleteUser(userId: string): Promise<void>;
}

export interface PurgeDeps {
  purgeToken: string;
  /// False when the project's secret key is missing.
  hasSecretKey: boolean;
  store: PurgeStore;
  apple: { config: AppleConfig } | { missing: string[] };
  fetch: Fetch;
}

export class StepError extends Error {
  constructor(readonly step: string, message: string) {
    super(message);
    this.name = "StepError";
  }
}

/// Wraps [body]'s failure as a [StepError] for [step] unless it already is.
async function step<T>(name: string, body: () => Promise<T>): Promise<T> {
  try {
    return await body();
  } catch (e) {
    if (e instanceof StepError) throw e;
    throw new StepError(name, (e as Error).message);
  }
}

/// Revokes the user's stored Apple token. No secret: nothing to do, and no
/// Apple call. Revoked, or already gone (`invalid_grant`): done. Anything
/// else throws a StepError("apple") so the retry covers it, including the
/// Apple secrets being missing while a token exists.
export async function revokeApple(
  userId: string,
  deps: Pick<PurgeDeps, "store" | "apple" | "fetch">,
): Promise<"none" | "revoked" | "gone"> {
  const raw = await step("apple", () => deps.store.readAppleToken(userId));
  if (raw === null) return "none";
  const stored = parseStoredToken(raw);
  if (!stored) {
    // Nothing usable to revoke; forge_delete_user_secrets drops it next.
    console.warn(`forge-purge: ${userId} has an unreadable Apple secret`);
    return "none";
  }
  if ("missing" in deps.apple) {
    throw new StepError(
      "apple",
      `Apple token stored but secrets missing: ${
        deps.apple.missing.join(", ")
      }`,
    );
  }
  try {
    return await revokeToken(deps.apple.config, stored, deps.fetch);
  } catch (e) {
    const err = e as AppleError;
    throw new StepError(
      "apple",
      `revoke failed (${err.status ?? "?"} ${err.code ?? "error"})`,
    );
  }
}

function unauthorized(reason: string) {
  console.warn(`forge-purge: ${reason}`);
  return json(401, { error: "unauthorized" });
}

export function createPurgeHandler(deps: PurgeDeps) {
  return async (req: Request): Promise<Response> => {
    if (!deps.purgeToken) return unauthorized("FORGE_PURGE_TOKEN is not set");
    const auth = req.headers.get("authorization") ?? "";
    if (auth !== `Bearer ${deps.purgeToken}`) return unauthorized("bad token");
    if (!deps.hasSecretKey) return json(500, { error: "no secret key" });

    let flagged: string[];
    try {
      flagged = await deps.store.listFlagged();
    } catch (e) {
      const message = (e as Error).message;
      console.error(`forge-purge: listing flagged accounts failed: ${message}`);
      return json(500, { error: message });
    }

    const purged: string[] = [];
    const failed: { id: string; step: string; message: string }[] = [];
    for (const id of flagged) {
      try {
        const apple = await revokeApple(id, deps);
        if (apple !== "none") console.log(`forge-purge: ${id} apple ${apple}`);
        await step("storage", () => deps.store.deleteStorage(id));
        await step("vault", () => deps.store.deleteVaultSecrets(id));
        await step("auth", () => deps.store.deleteUser(id));
        purged.push(id);
        console.log(`forge-purge: purged ${id}`);
      } catch (e) {
        const err = e as StepError;
        const at = err.step ?? "unknown";
        failed.push({ id, step: at, message: err.message });
        console.error(`forge-purge: ${id} failed at ${at}: ${err.message}`);
      }
    }

    return json(failed.length === 0 ? 200 : 207, {
      purged: purged.length,
      failed,
    });
  };
}
