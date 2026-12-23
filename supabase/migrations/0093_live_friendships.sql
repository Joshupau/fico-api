-- 0093: friend requests update live on both phones.
-- Adding, accepting, declining, cancelling and removing a friend already go through the social_*
-- functions; this only lets Supabase Realtime tell the app when a friendships row changes, so the
-- Friends page refreshes without a pull-to-refresh. RLS (friendships_select_own) decides who gets
-- inserts and updates: only the two people in the friendship. A delete carries only the row id.

do $$
begin
  if exists (select 1 from pg_publication where pubname = 'supabase_realtime')
     and not exists (select 1 from pg_publication_tables where pubname = 'supabase_realtime' and schemaname = 'public' and tablename = 'friendships') then
    alter publication supabase_realtime add table public.friendships;
  end if;
end;
$$;
