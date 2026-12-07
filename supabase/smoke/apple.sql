-- Smoke test for 20261207120000_forge_apple.sql. Rolls back.
-- (Flagging the account queues a pg_net call to forge-purge; the queue row
-- is rolled back with everything else, so nothing is sent.)
begin;

insert into auth.users (id, instance_id, aud, role, email, encrypted_password, created_at, updated_at,
        confirmation_token, recovery_token, email_change_token_new, email_change, email_change_token_current,
        phone_change, phone_change_token, reauthentication_token, raw_app_meta_data, raw_user_meta_data, is_sso_user, is_anonymous)
values ('00000000-0000-4000-8000-0000000000a5', '00000000-0000-0000-0000-000000000000',
        'authenticated', 'authenticated', 'apple-smoke@privaterelay.appleid.com', '', now(), now(),
        '', '', '', '', '', '', '', '', '{}', '{}', false, false),
       ('00000000-0000-4000-8000-0000000000a6', '00000000-0000-0000-0000-000000000000',
        'authenticated', 'authenticated', 'apple-smoke-other@example.com', '', now(), now(),
        '', '', '', '', '', '', '', '', '{}', '{}', false, false);

insert into auth.identities (provider_id, user_id, identity_data, provider, created_at, updated_at)
values ('apple-smoke-sub', '00000000-0000-4000-8000-0000000000a5',
        '{"sub": "apple-smoke-sub", "email": "apple-smoke@privaterelay.appleid.com"}', 'apple', now(), now());

insert into auth.sessions (id, user_id, created_at, updated_at)
values ('00000000-0000-4000-8000-00000000005e', '00000000-0000-4000-8000-0000000000a5', now(), now());
insert into auth.refresh_tokens (instance_id, token, user_id, revoked, created_at, updated_at, session_id)
values ('00000000-0000-0000-0000-000000000000', 'apple-smoke-refresh', '00000000-0000-4000-8000-0000000000a5',
        false, now(), now(), '00000000-0000-4000-8000-00000000005e');

do $$
declare
  u uuid := '00000000-0000-4000-8000-0000000000a5';
  other uuid := '00000000-0000-4000-8000-0000000000a6';
  first_flag timestamptz;
begin
  -- Nothing stored yet.
  if public.forge_read_apple_token(u) is not null then
    raise exception 'no token should be stored yet';
  end if;

  -- Store, then replace: one secret, the newer value.
  perform public.forge_store_apple_token(u, '{"token":"t1","tokenType":"refresh_token","clientId":"com.example.app"}');
  perform public.forge_store_apple_token(u, '{"token":"t2","tokenType":"refresh_token","clientId":"com.example.app.signin"}');
  if (select count(*) from vault.secrets where name = 'forge_user_' || u::text || '_apple') <> 1 then
    raise exception 'expected exactly one Apple secret';
  end if;
  if (public.forge_read_apple_token(u)::jsonb ->> 'token') <> 't2' then
    raise exception 'the second store should replace the first';
  end if;

  -- Unknown users are refused.
  begin
    perform public.forge_store_apple_token('00000000-0000-4000-8000-000000000000', '{}');
    raise exception 'storing for an unknown user should fail';
  exception when foreign_key_violation then null;
  end;

  -- Apple sub → account.
  if public.forge_user_for_apple_sub('apple-smoke-sub') is distinct from u then
    raise exception 'apple sub should map to the user';
  end if;
  if public.forge_user_for_apple_sub('nobody') is not null then
    raise exception 'unknown sub should map to null';
  end if;

  -- Consent revoked: sessions and refresh tokens gone, token forgotten.
  perform public.forge_sign_out_user(u);
  if exists (select 1 from auth.sessions where user_id = u)
     or exists (select 1 from auth.refresh_tokens where user_id = u::text) then
    raise exception 'sign-out left a session or refresh token';
  end if;
  perform public.forge_delete_apple_token(u);
  if public.forge_read_apple_token(u) is not null then
    raise exception 'token should be forgotten';
  end if;

  -- The purge's sweep: every forge_user_<id>_* secret of this user only.
  perform public.forge_store_apple_token(u, '{"token":"t3","tokenType":"refresh_token","clientId":"c"}');
  perform vault.create_secret('x', 'forge_user_' || u::text || '_other');
  perform public.forge_store_apple_token(other, '{"token":"keep","tokenType":"refresh_token","clientId":"c"}');
  perform public.forge_delete_user_secrets(u);
  if exists (select 1 from vault.secrets where starts_with(name, 'forge_user_' || u::text || '_')) then
    raise exception 'sweep left a secret of the user';
  end if;
  if public.forge_read_apple_token(other) is null then
    raise exception 'sweep removed another user''s secret';
  end if;

  -- Apple account-delete: flag by id, idempotently.
  perform public.forge_flag_account_deletion(u);
  select deletion_requested_at into first_flag from public.accounts where id = u;
  if first_flag is null then
    raise exception 'account not flagged';
  end if;
  perform public.forge_flag_account_deletion(u);
  if (select deletion_requested_at from public.accounts where id = u) <> first_flag then
    raise exception 'flagging again should keep the first timestamp';
  end if;
end $$;

-- None of it is callable as a user.
set local role authenticated;
do $$
begin
  begin
    perform public.forge_read_apple_token('00000000-0000-4000-8000-0000000000a5');
    raise exception 'authenticated should not read Apple tokens';
  exception when insufficient_privilege then null;
  end;
  begin
    perform public.forge_flag_account_deletion('00000000-0000-4000-8000-0000000000a6');
    raise exception 'authenticated should not flag other accounts';
  exception when insufficient_privilege then null;
  end;
end $$;
reset role;

rollback;
