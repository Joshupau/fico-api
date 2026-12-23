-- One account, one device on the Map. Numbered 0094 because 0093 is live friendships.
--
-- The app opens a private Supabase Realtime channel named 'me:<account id>' that only that account can
-- listen to or send on. When the Map opens on a device it says so there, and the account's other
-- devices that have the Map open step off (fico hooks/use-one-map-device.ts). Nothing is stored and
-- nobody else can join the channel. Policies on realtime.messages are added to the ones from 0090.

do $$
begin
  if to_regclass('realtime.messages') is not null then
    execute 'drop policy if exists own_devices_listen on realtime.messages';
    execute 'create policy own_devices_listen on realtime.messages for select to authenticated using (realtime.messages.extension = ''broadcast'' and realtime.topic() = ''me:'' || auth.uid()::text)';
    execute 'drop policy if exists own_devices_send on realtime.messages';
    execute 'create policy own_devices_send on realtime.messages for insert to authenticated with check (realtime.messages.extension = ''broadcast'' and realtime.topic() = ''me:'' || auth.uid()::text)';
  end if;
end;
$$;
