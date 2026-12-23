-- Push notifications for friends: a chat message (0084) or a live battle challenge (0082) reaches the
-- friend's phone right away, even with Fico closed. Sent by the social-push Edge Function, which
-- this calls through pg_net the moment the row is written (no schedule, so no delay).
--
-- Not sent to: the sender, anyone who muted or blocked the sender, and anyone who has Fico open on
-- screen right now (the app shows its own pop-up then). The app says it's open with social_here()
-- every 20 seconds while visible, and social_away() when it goes to the background.
--
-- Uses the same Vault secrets as the reminders (0056): project_url and cron_secret. Without them,
-- or without pg_net, nothing is sent and nothing fails.

create table if not exists public.social_presence (
  user_id uuid primary key references public.profiles(id) on delete cascade,
  open_until timestamptz not null
);
alter table public.social_presence enable row level security;
-- No policies: only the functions below touch it.

-- The app is on screen (call every 20 s while visible).
create or replace function public.social_here()
returns void
language sql
security definer
set search_path = public
as $$
  insert into public.social_presence (user_id, open_until)
  select auth.uid(), now() + interval '35 seconds'
  where auth.uid() is not null
  on conflict (user_id) do update set open_until = excluded.open_until
$$;

-- The app went to the background or closed.
create or replace function public.social_away()
returns void
language sql
security definer
set search_path = public
as $$
  delete from public.social_presence where user_id = auth.uid()
$$;

-- Send a push to these people about something from `sender`. Other features can call this from
-- their own triggers (plan chat does). url: where a tap opens. tag: one notification per tag on
-- the phone, so a busy chat stacks instead of piling up.
create or replace function public.social_push(recipients uuid[], sender uuid, title text, body text, url text, tag text)
returns void
language plpgsql
security definer
set search_path = public, extensions, vault
as $$
declare
  base text;
  secret text;
  targets uuid[];
begin
  select array_agg(distinct r) into targets
  from unnest(recipients) r
  where r is not null
    and r is distinct from sender
    and not exists (select 1 from public.social_blocks b where b.owner_id = r and b.other_id = sender)
    and not exists (select 1 from public.social_blocks b where b.owner_id = sender and b.other_id = r and b.kind = 'block')
    and not exists (select 1 from public.social_presence p where p.user_id = r and p.open_until > now())
    and exists (select 1 from public.push_subscriptions s where s.owner_id = r);
  if targets is null then return; end if;

  begin
    base := (select decrypted_secret from vault.decrypted_secrets where name = 'project_url');
    secret := (select decrypted_secret from vault.decrypted_secrets where name = 'cron_secret');
    if base is null or secret is null then return; end if;
    perform net.http_post(
      url := rtrim(base, '/') || '/functions/v1/social-push',
      headers := jsonb_build_object('Content-Type', 'application/json', 'x-cron-secret', secret),
      body := jsonb_build_object(
        'recipients', to_jsonb(targets),
        'title', left(coalesce(title, 'Fico'), 80),
        'body', left(coalesce(body, ''), 160),
        'url', coalesce(url, '/pet/friends'),
        'tag', coalesce(tag, 'fico-friends')
      )
    );
  exception when others then
    -- Never let a notification problem stop the message or challenge itself.
    raise warning 'social_push: %', sqlerrm;
  end;
end;
$$;

-- A chat message: tell the other friend. Battle chat is skipped by the "app open" rule.
create or replace function public.social_push_message()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
declare
  them uuid;
  who text;
begin
  select case when f.requester_id = new.sender_id then f.addressee_id else f.requester_id end into them
  from public.friendships f where f.id = new.friendship_id;
  select username into who from public.profiles where id = new.sender_id;
  perform public.social_push(array[them], new.sender_id, '@' || coalesce(who, 'friend'), new.body,
    '/pet/chat?f=' || new.friendship_id, 'chat-' || new.friendship_id);
  return null;
end;
$$;
drop trigger if exists friend_messages_push on public.friend_messages;
create trigger friend_messages_push
  after insert on public.friend_messages
  for each row execute function public.social_push_message();

-- A live battle challenge: tell the friend who is challenged.
create or replace function public.social_push_challenge()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
declare
  pet jsonb := new.challenger_pet;
begin
  if new.status <> 'pending' then return null; end if;
  perform public.social_push(array[new.defender_id], new.challenger_id,
    '@' || coalesce(pet ->> 'username', 'A friend') || ' challenges you!',
    coalesce(nullif(pet ->> 'name', ''), 'Their pet') || ', Lv ' || coalesce(pet ->> 'level', '1')
      || ', wants a live battle. You have 2 minutes to accept.',
    '/pet/friends?challenge=' || new.id, 'pvp-' || new.id);
  return null;
end;
$$;
drop trigger if exists pvp_matches_push on public.pvp_matches;
create trigger pvp_matches_push
  after insert on public.pvp_matches
  for each row execute function public.social_push_challenge();

revoke all on function public.social_push(uuid[], uuid, text, text, text, text) from public, anon, authenticated;
revoke all on function public.social_push_message() from public, anon, authenticated;
revoke all on function public.social_push_challenge() from public, anon, authenticated;
revoke all on function public.social_here() from public, anon;
revoke all on function public.social_away() from public, anon;
grant execute on function public.social_here() to authenticated;
grant execute on function public.social_away() to authenticated;
