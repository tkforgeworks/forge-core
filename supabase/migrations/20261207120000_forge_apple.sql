-- forge_core: Sign in with Apple, server side (FC-15).
--
-- Apple requires that deleting an account made with Sign in with Apple
-- revokes the user's Apple tokens, and sends server-to-server notifications
-- (consent revoked, Apple ID deleted) that Supabase does not process. The
-- Edge Functions forge-apple-token, forge-purge and forge-apple-notifications
-- do the work; these functions are their only way into the database, and
-- only the project's secret key (service_role) may call them.
--
-- A user's revocable Apple token lives in Vault as one secret named
-- forge_user_<user_id>_apple, JSON {token, tokenType, clientId}, replaced on
-- every sign-in. forge_delete_user_secrets() (which forge-purge calls) sweeps
-- every forge_user_<user_id>_* secret.

-- Stores (or replaces) the user's Apple token JSON.
create or replace function public.forge_store_apple_token(
  target_user uuid,
  token_json text
)
returns void
language plpgsql
security definer
set search_path = ''
as $$
declare
  secret_name text := 'forge_user_' || target_user::text || '_apple';
  existing uuid;
begin
  if target_user is null or coalesce(token_json, '') = '' then
    raise exception 'forge_store_apple_token: user and token are required'
      using errcode = '22004';
  end if;
  if not exists (select 1 from auth.users where id = target_user) then
    raise exception 'forge_store_apple_token: no such user'
      using errcode = '23503';
  end if;
  select id into existing from vault.secrets where name = secret_name limit 1;
  if existing is null then
    perform vault.create_secret(
      token_json,
      secret_name,
      'forge_core: Apple token to revoke on account deletion'
    );
  else
    perform vault.update_secret(existing, token_json);
  end if;
end;
$$;

-- The user's Apple token JSON, or null when none is stored.
create or replace function public.forge_read_apple_token(target_user uuid)
returns text
language sql
stable
security definer
set search_path = ''
as $$
  select decrypted_secret
    from vault.decrypted_secrets
    where name = 'forge_user_' || target_user::text || '_apple'
    limit 1;
$$;

-- Forgets the user's Apple token (consent revoked: it is dead already).
create or replace function public.forge_delete_apple_token(target_user uuid)
returns void
language sql
security definer
set search_path = ''
as $$
  delete from vault.secrets
    where name = 'forge_user_' || target_user::text || '_apple';
$$;

-- Every per-user secret of [target_user] (forge_user_<id>_*). forge-purge
-- calls it after revoking; created here unless an app already defined its
-- own (FC-9 allowed that), which then must sweep the same prefix.
do $outer$
begin
  if not exists (
    select 1 from pg_proc p
      join pg_namespace n on n.oid = p.pronamespace
      where n.nspname = 'public' and p.proname = 'forge_delete_user_secrets'
  ) then
    execute $fn$
      create function public.forge_delete_user_secrets(target_user uuid)
      returns void
      language sql
      security definer
      set search_path = ''
      as $body$
        delete from vault.secrets
          where starts_with(name, 'forge_user_' || target_user::text || '_');
      $body$;
    $fn$;
  end if;
end;
$outer$;

-- The account behind an Apple user id (the `sub` of Apple's tokens and
-- notifications), or null.
create or replace function public.forge_user_for_apple_sub(apple_sub text)
returns uuid
language sql
stable
security definer
set search_path = ''
as $$
  select user_id
    from auth.identities
    where provider = 'apple' and provider_id = apple_sub
    limit 1;
$$;

-- Ends every session of [target_user] (all devices): refresh tokens stop
-- working at once; an access token already issued lives until it expires
-- (one hour at most).
create or replace function public.forge_sign_out_user(target_user uuid)
returns void
language plpgsql
security definer
set search_path = ''
as $$
begin
  delete from auth.refresh_tokens where user_id = target_user::text;
  delete from auth.sessions where user_id = target_user;
end;
$$;

-- Flags [target_user]'s account for the purge, as request_account_deletion()
-- does for the caller. Idempotent: keeps the first timestamp.
create or replace function public.forge_flag_account_deletion(target_user uuid)
returns void
language sql
security definer
set search_path = ''
as $$
  update public.accounts
    set deletion_requested_at = coalesce(deletion_requested_at, now())
    where id = target_user;
$$;

revoke all on function public.forge_store_apple_token(uuid, text) from public, anon, authenticated;
revoke all on function public.forge_read_apple_token(uuid) from public, anon, authenticated;
revoke all on function public.forge_delete_apple_token(uuid) from public, anon, authenticated;
revoke all on function public.forge_delete_user_secrets(uuid) from public, anon, authenticated;
revoke all on function public.forge_user_for_apple_sub(text) from public, anon, authenticated;
revoke all on function public.forge_sign_out_user(uuid) from public, anon, authenticated;
revoke all on function public.forge_flag_account_deletion(uuid) from public, anon, authenticated;
grant execute on function public.forge_store_apple_token(uuid, text) to service_role;
grant execute on function public.forge_read_apple_token(uuid) to service_role;
grant execute on function public.forge_delete_apple_token(uuid) to service_role;
grant execute on function public.forge_delete_user_secrets(uuid) to service_role;
grant execute on function public.forge_user_for_apple_sub(text) to service_role;
grant execute on function public.forge_sign_out_user(uuid) to service_role;
grant execute on function public.forge_flag_account_deletion(uuid) to service_role;
