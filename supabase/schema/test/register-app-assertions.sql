-- COPY of register-app/supabase/test/assertions.sql (github.com/dr-redragon/register-app).
-- The app's own schema tests, run here against the shared backend to prove the
-- app still works on it. Update this copy whenever the app's file changes.
--
-- Assertions for supabase/migrations/20261116000000_register_schema.sql.
-- Run by scripts/verify-schema.sh against a throwaway database. Each block
-- becomes a user the way PostgREST does: the `authenticated` role plus a uid.
\set ON_ERROR_STOP 1

insert into auth.users (id, email, raw_user_meta_data) values
  ('00000000-0000-0000-0000-00000000000a', 'Alice@Example.org', '{"full_name":"Alice Mary Owner"}'),
  ('00000000-0000-0000-0000-00000000000b', 'bob@example.org',   '{"given_name":"Bob","family_name":"Editor"}'),
  ('00000000-0000-0000-0000-00000000000c', 'carol@example.org', '{}'),
  ('00000000-0000-0000-0000-00000000000d', 'dave@example.org',  '{"name":"Dave"}');

create or replace function pg_temp.fails(_sql text, _like text) returns void language plpgsql as $$
begin
  begin
    execute _sql;
  exception when others then
    if sqlerrm not ilike '%' || _like || '%' then
      raise exception 'expected an error like "%", got "%"', _like, sqlerrm;
    end if;
    return;
  end;
  raise exception 'expected "%" to fail', _sql;
end $$;

-- profiles are filled from whatever the provider sent
do $$ begin
  assert (select first_name || '|' || last_name from public.profiles
           where user_id = '00000000-0000-0000-0000-00000000000a') = 'Alice|Mary Owner';
  assert (select email from public.profiles where user_id = '00000000-0000-0000-0000-00000000000a') = 'alice@example.org';
  assert (select last_name from public.profiles where user_id = '00000000-0000-0000-0000-00000000000b') = 'Editor';
  assert (select first_name from public.profiles where user_id = '00000000-0000-0000-0000-00000000000c') is null;
end $$;

-- ------------------------------------------------------------- the plan --
begin;
set local role authenticated;
set local test.uid = '00000000-0000-0000-0000-00000000000a';
do $$
declare _r jsonb; _id uuid; _v bigint;
begin
  -- free: a regular register is refused, an event register is not
  perform pg_temp.fails($q$select public.create_register(_name => 'ENT teaching', _kind => 'regular')$q$, 'needs a subscription');
  assert (public.my_plan()->>'subscribed')::boolean = false;

  _r := public.create_register(_name => '  Spring Conference 2027 ', _kind => 'event', _organisation => 'Northern Society');
  _id := (_r->>'id')::uuid;
  assert _r->>'slug' ~ '^spring-conference-2027-[0-9a-f]{6}$', _r->>'slug';
  assert (select count(*) from public.register_directory()) = 1;
  assert (select entitled and i_am_owner and kind = 'event' from public.register_directory());

  -- one day: fine
  _v := public.save_register(_id, '{"trainees":[],"sessions":[
      {"id":"s1","month":"2027-03","date":"2027-03-10","title":"Day 1"}]}'::jsonb, 1);
  assert _v = 2;

  -- a second day: an event is one day
  perform pg_temp.fails(format($q$select public.save_register(%L, '{"sessions":[
      {"id":"s1","month":"2027-03","date":"2027-03-10","title":"a"},
      {"id":"s2","month":"2027-03","date":"2027-03-11","title":"b"}]}'::jsonb, 2)$q$, _id),
    'An event is a single day');

  -- a draft costs nothing: the allowance is untouched
  assert (public.my_plan()->'events'->>'used')::int = 0;
  assert (select published_at is null from public.register_directory() where id = _id);
  perform pg_temp.fails(format($q$select public.register_claim_event_publication(%L, auth.uid())$q$, _id), 'permission denied');

  -- a stale version is a conflict, not an overwrite
  perform pg_temp.fails(format($q$select public.save_register(%L, '{}'::jsonb, 1)$q$, _id), 'saved by somebody else');

  -- service-role-only functions are not callable from the browser
  perform pg_temp.fails($q$select public.register_record_checkin(gen_random_uuid(), 'x', '')$q$, 'permission denied');
  perform pg_temp.fails($q$select public.claim_register_invites(); insert into public.subscriptions (user_id, status)
      values ('00000000-0000-0000-0000-00000000000a', 'comp')$q$, 'permission denied');
end $$;
commit;

-- the webhook's write: Alice subscribes
insert into public.subscriptions (user_id, status, stripe_subscription_id)
values ('00000000-0000-0000-0000-00000000000a', 'active', 'sub_test');

begin;
set local role authenticated;
set local test.uid = '00000000-0000-0000-0000-00000000000a';
do $$
declare _r jsonb; _id uuid; _inv jsonb; _inv2 jsonb;
begin
  assert (public.my_plan()->>'subscribed')::boolean;
  _r := public.create_register(_name => 'ENT regional teaching', _kind => 'regular');
  _id := (_r->>'id')::uuid;

  -- a regular register runs all year
  perform public.save_register(_id, '{"trainees":[{"id":"t1","name":"T One"}],"sessions":[
      {"id":"s1","month":"2026-09","date":"2026-09-10","title":"a"},
      {"id":"s2","month":"2027-04","date":"2027-04-10","title":"b"}],"attendance":{}}'::jsonb, 1);

  -- invitations
  perform pg_temp.fails(format($q$select public.invite_to_register(%L, 'not-an-address')$q$, _id), 'email address');
  perform pg_temp.fails(format($q$select public.invite_to_register(%L, 'alice@example.org')$q$, _id), 'already has access');
  _inv  := public.invite_to_register(_id, ' Bob@Example.org ');
  _inv2 := public.invite_to_register(_id, 'bob@example.org');
  assert _inv->>'token' <> _inv2->>'token';
  assert (select count(*) from public.register_invites where register_id = _id) = 1;
  perform public.invite_to_register(_id, 'someone-else@example.org');
  perform set_config('test.reg', _id::text, false);
  perform set_config('test.tok', (select token from public.register_invites
                                   where email = 'someone-else@example.org'), false);
end $$;
commit;

-- Bob signs in with the invited address and finds the register waiting
begin;
set local role authenticated;
set local test.uid = '00000000-0000-0000-0000-00000000000b';
do $$
declare _id uuid := current_setting('test.reg')::uuid;
begin
  assert (select count(*) from public.register_directory()) = 0;
  assert (select count(*) from public.register_stores) = 0, 'RLS hides a register from a non-member';
  assert public.claim_register_invites() = 1;
  assert public.claim_register_invites() = 0;
  assert (select count(*) from public.register_directory()) = 1;
  assert (select not i_am_owner and entitled from public.register_directory());
  -- an editor without a subscription writes to a subscribed owner's register
  perform public.save_register(_id, '{"trainees":[],"sessions":[]}'::jsonb, 2);
  -- but cannot invite, see invitations, or make a regular register of their own
  perform pg_temp.fails(format($q$select public.invite_to_register(%L, 'x@example.org')$q$, _id), 'Only an owner');
  assert (select count(*) from public.register_invites) = 0;
  perform pg_temp.fails($q$select public.create_register(_name => 'Mine', _kind => 'regular')$q$, 'needs a subscription');
  assert (select count(*) from public.register_people(_id)) = 2;
end $$;
commit;

-- Dave was not invited by address, but holds the link (Apple relay address)
begin;
set local role authenticated;
set local test.uid = '00000000-0000-0000-0000-00000000000d';
do $$
declare _r jsonb;
begin
  assert (public.register_invite_preview(current_setting('test.tok'))->>'usable')::boolean;
  perform pg_temp.fails($q$select public.accept_register_invite('nonsense')$q$, 'withdrawn or replaced');
  _r := public.accept_register_invite(current_setting('test.tok'));
  assert _r->>'slug' is not null;
  assert (select count(*) from public.register_directory()) = 1;
end $$;
commit;

-- Roles. Alice makes Dave a viewer and sends Carol an owner invitation.
begin;
set local role authenticated;
set local test.uid = '00000000-0000-0000-0000-00000000000a';
do $$
declare _id uuid := current_setting('test.reg')::uuid; _inv jsonb;
begin
  perform public.set_register_member_role(_id, '00000000-0000-0000-0000-00000000000d', 'viewer');
  _inv := public.invite_to_register(_id, 'carol@example.org', 'owner');
  perform set_config('test.ownertok', _inv->>'token', false);
  -- the certificate design is the owners' to set, and is capped
  update public.registers set certificate_design = '{"template":"modern","accent":"#005eb8"}' where id = _id;
  perform pg_temp.fails(format($q$update public.registers set certificate_design = jsonb_build_object('x', repeat('y', 9000)) where id = %L$q$, _id), 'check constraint');
  perform pg_temp.fails(format($q$update public.registers set kind = 'event' where id = %L$q$, _id), 'permission denied');
end $$;
commit;

-- Dave, now a viewer: reads everything, changes nothing
begin;
set local role authenticated;
set local test.uid = '00000000-0000-0000-0000-00000000000d';
do $$
declare _id uuid := current_setting('test.reg')::uuid;
begin
  assert (select my_role = 'viewer' and not i_am_owner from public.register_directory());
  assert (select data is not null from public.register_stores where register_id = _id);
  assert not public.can_edit_register(auth.uid(), _id);
  perform pg_temp.fails(format($q$select public.save_register(%L, '{"trainees":[]}'::jsonb, 3)$q$, _id), 'view-only');
  -- row-level security makes a non-owner's update match no rows
  update public.registers set name = 'Mine now' where id = _id;
  assert (select name <> 'Mine now' from public.registers where id = _id);
  perform pg_temp.fails(format($q$select public.set_register_member_role(%L, '00000000-0000-0000-0000-00000000000d', 'owner')$q$, _id), 'Only an owner');
  -- an owner invitation cannot be taken by whoever holds the link
  assert (public.register_invite_preview(current_setting('test.ownertok'))->>'wrong_account')::boolean;
end $$;
commit;

begin;
set local role authenticated;
set local test.uid = '00000000-0000-0000-0000-00000000000b';
do $$
declare _id uuid := current_setting('test.reg')::uuid;
begin
  -- Bob (an editor) cannot use Carol's owner link to promote himself: he is
  -- already a member, so it is neither consumed nor applied.
  perform public.accept_register_invite(current_setting('test.ownertok'));
  assert (select my_role = 'editor' from public.register_directory());
  -- a document that is not a register, or is enormous, is refused
  perform pg_temp.fails(format($q$select public.save_register(%L, '[]'::jsonb, 3)$q$, _id), 'not a register');
  perform pg_temp.fails(format($q$select public.save_register(%L, jsonb_build_object('junk',
      (select jsonb_agg(md5(g::text)) from generate_series(1, 200000) g)), 3)$q$, _id), 'too large');
end $$;
commit;

-- A stranger holding the forwarded owner link gets nowhere
insert into auth.users (id, email) values ('00000000-0000-0000-0000-00000000000e', 'eve@example.org');
begin;
set local role authenticated;
set local test.uid = '00000000-0000-0000-0000-00000000000e';
select pg_temp.fails(format('select public.accept_register_invite(%L)', current_setting('test.ownertok')), 'different account');
commit;

-- Carol tries the same link afterwards
begin;
set local role authenticated;
set local test.uid = '00000000-0000-0000-0000-00000000000c';
select pg_temp.fails(format('select public.accept_register_invite(%L)', current_setting('test.tok')), 'already been used');
select pg_temp.fails(format($q$select public.save_register(%L, '{}'::jsonb, 3)$q$, current_setting('test.reg')), 'do not have access');
commit;

-- the subscription lapses: the regular register goes read-only, for everybody
update public.subscriptions set status = 'canceled' where user_id = '00000000-0000-0000-0000-00000000000a';

begin;
set local role authenticated;
set local test.uid = '00000000-0000-0000-0000-00000000000b';
do $$
declare _id uuid := current_setting('test.reg')::uuid;
begin
  assert (select not entitled from public.register_directory());
  assert (select data is not null from public.register_stores where register_id = _id), 'still readable';
  perform pg_temp.fails(format($q$select public.save_register(%L, '{}'::jsonb, 3)$q$, _id), 'read-only');
end $$;
commit;

-- and Alice's free event register is untouched by that
begin;
set local role authenticated;
set local test.uid = '00000000-0000-0000-0000-00000000000a';
do $$
declare _event uuid; _regular uuid := current_setting('test.reg')::uuid;
begin
  select id into _event from public.register_directory() where kind = 'event';
  perform public.save_register(_event, '{"trainees":[],"sessions":[]}'::jsonb, 2);
  -- history is the owner's, and restoring is a write
  assert (select count(*) from public.register_history(_regular)) = 2;
  perform pg_temp.fails(format('select public.restore_register_version(%L, 1)', _regular), 'read-only');
  -- deleting still works on a lapsed plan: archive, then destroy
  perform public.archive_register(_regular);
  assert (select count(*) from public.register_archive()) = 1;
  delete from public.registers where id = _regular;
  assert (select count(*) from public.register_archive()) = 0;
end $$;
commit;

-- the TraineeHQ account records the apps it uses, and nobody else's
begin;
set local role authenticated;
set local test.uid = '00000000-0000-0000-0000-00000000000a';
do $$
declare _r jsonb;
begin
  _r := public.join_app('register');
  assert (_r->>'first_visit')::boolean;
  _r := public.join_app('register');
  assert not (_r->>'first_visit')::boolean;
  perform public.join_app('tnm');
  assert jsonb_array_length(public.join_app('register')->'apps') = 2;
  perform pg_temp.fails($q$select public.join_app('Not An App')$q$, 'Not an app name');
end $$;
commit;
begin;
set local role authenticated;
set local test.uid = '00000000-0000-0000-0000-00000000000b';
do $$ begin
  assert (select count(*) from public.account_apps) = 0, 'another account''s apps are hidden';
end $$;
commit;

-- a day's public details carry the register's day options
do $$
declare _sid uuid; _reg uuid;
begin
  select id into _reg from public.registers where kind = 'event' limit 1;
  update public.register_stores set data = jsonb_build_object('sessions', '[]'::jsonb,
    'settings', jsonb_build_object('options', jsonb_build_object('qrCheckIn', false)))
   where register_id = _reg;
  insert into public.register_sessions (register_id, title, session_date) values (_reg, 'Day', current_date) returning id into _sid;
  assert (select options->>'qrCheckIn' from public.register_public_session(_sid)) = 'false';
end $$;

-- anon holds nothing but the two public reads
begin;
set local role anon;
select pg_temp.fails('select * from public.registers', 'permission denied');
select pg_temp.fails('select public.register_directory()', 'permission denied');
select public.register_public_session(gen_random_uuid());
commit;

-- publishing: seven free events a year, drafts unlimited, re-publishing free
do $$
declare _ids uuid[] := '{}'; _id uuid; _r jsonb; i int;
  _dave uuid := '00000000-0000-0000-0000-00000000000d';
begin
  for i in 1..8 loop
    insert into public.registers (name, kind, slug, created_by)
    values ('Event ' || i, 'event', 'event-allow-' || i, _dave) returning id into _id;
    insert into public.register_members (register_id, user_id, role) values (_id, _dave, 'owner');
    insert into public.register_stores (register_id) values (_id);
    _ids := _ids || _id;
  end loop;
  for i in 1..7 loop
    _r := public.register_claim_event_publication(_ids[i], _dave);
    assert (_r->>'counted')::boolean;
  end loop;
  assert (public.event_allowance(_dave)->>'remaining')::int = 0;
  perform pg_temp.fails(format('select public.register_claim_event_publication(%L, %L)', _ids[8], _dave),
    'All 7 free events');
  -- publishing the same event again costs nothing
  _r := public.register_claim_event_publication(_ids[1], _dave);
  assert not (_r->>'counted')::boolean;
  -- deleting a published event does not give its place back
  delete from public.registers where id = _ids[1];
  assert (public.event_allowance(_dave)->>'used')::int = 7;
  -- a year on from the first, the allowance starts again
  update public.event_publications set published_at = published_at - interval '13 months' where user_id = _dave;
  assert (public.event_allowance(_dave)->>'used')::int = 0;
  _r := public.register_claim_event_publication(_ids[8], _dave);
  assert (_r->>'counted')::boolean;
  perform set_config('test.dave_event', _ids[8]::text, false);
end $$;

-- consent: the mailing list holds only those who ticked a box, and only for
-- people who help run the event; everybody else's address goes after 90 days
do $$
declare _reg uuid := current_setting('test.dave_event')::uuid; _sid uuid;
begin
  update public.register_stores set data = '{"trainees":[
      {"id":"t1","name":"Yes Person","email":"yes@example.org"},
      {"id":"t2","name":"No Person","email":"no@example.org"}],
    "sessions":[{"id":"s1","month":"2026-01","date":"2026-01-10","title":"Day"}]}'::jsonb
   where register_id = _reg;
  insert into public.register_sessions (register_id, title, session_date, local_id)
  values (_reg, 'Day', current_date - 200, 's1') returning id into _sid;
  insert into public.register_attendees (session_id, name, email, consents) values
    (_sid, 'Yes Person', 'yes@example.org', '[{"id":"future-events","label":"Future events","at":"2026-01-10"}]'),
    (_sid, 'No Person', 'no@example.org', '[]');
  -- an organiser save, so a version holding the addresses is kept in history
  update public.register_stores set version = version + 1 where register_id = _reg;
  assert (select count(*) from public.register_store_history where register_id = _reg) >= 1;
end $$;
begin;
set local role authenticated;
set local test.uid = '00000000-0000-0000-0000-00000000000d';
do $$ begin
  assert (select count(*) from public.register_mailing_list()) = 1;
  assert (select email from public.register_mailing_list(current_setting('test.dave_event')::uuid)) = 'yes@example.org';
  perform pg_temp.fails('select public.purge_unconsented_contacts()', 'permission denied');
end $$;
commit;
begin;
set local role authenticated;
set local test.uid = '00000000-0000-0000-0000-00000000000c';
do $$ begin
  assert (select count(*) from public.register_mailing_list()) = 0, 'not a member: nothing';
end $$;
commit;
do $$
declare _reg uuid := current_setting('test.dave_event')::uuid;
begin
  assert public.purge_unconsented_contacts() >= 1;
  assert (select count(*) from public.register_attendees where email = 'no@example.org') = 0;
  assert (select count(*) from public.register_attendees where email = 'yes@example.org') = 1;
  assert (select count(*) from public.register_attendees where name = 'No Person') = 1, 'names stay';
  assert (select data->'trainees'->1 ? 'email' from public.register_stores where register_id = _reg) = false;
  assert (select data->'trainees'->0->>'email' from public.register_stores where register_id = _reg) = 'yes@example.org';
  assert (select count(*) from public.register_store_history where register_id = _reg) = 0;
  assert public.purge_unconsented_contacts() = 0, 'runs once per event';
end $$;

-- App Store / Google Play: written by the service role, judged against the clock
insert into public.store_subscriptions (user_id, store, product_id, expires_at, will_renew)
values ('00000000-0000-0000-0000-00000000000c', 'app_store', 'register_monthly', now() - interval '1 minute', false);
begin;
set local role authenticated;
set local test.uid = '00000000-0000-0000-0000-00000000000c';
do $$ begin
  assert not (public.my_plan()->>'subscribed')::boolean, 'an expired store subscription is not a subscription';
  assert public.my_plan()->>'store' is null;
  perform pg_temp.fails($q$insert into public.store_subscriptions (user_id, store)
      values ('00000000-0000-0000-0000-00000000000c', 'app_store')$q$, 'permission denied');
  perform pg_temp.fails($q$update public.store_subscriptions set expires_at = null$q$, 'permission denied');
end $$;
commit;
update public.store_subscriptions set expires_at = now() + interval '1 month', will_renew = true
 where user_id = '00000000-0000-0000-0000-00000000000c';
begin;
set local role authenticated;
set local test.uid = '00000000-0000-0000-0000-00000000000c';
do $$ begin
  assert (public.my_plan()->>'subscribed')::boolean, 'a running store subscription counts';
  assert public.my_plan()->>'store' = 'app_store';
  assert (public.my_plan()->>'store_will_renew')::boolean;
  assert not (public.my_plan()->>'managed_by_stripe')::boolean;
end $$;
commit;
begin;
set local role authenticated;
set local test.uid = '00000000-0000-0000-0000-00000000000b';
do $$ begin
  assert (select count(*) from public.store_subscriptions) = 0, 'nobody reads another person''s store subscription';
end $$;
commit;
delete from public.store_subscriptions;

do $$ begin
  assert (select array_agg(x) from public.registers_solely_owned_by('00000000-0000-0000-0000-00000000000a') x) is not null;
  assert (select count(*) from public.audit_log where action = 'register.member_added') >= 4;
  raise notice 'all schema assertions passed';
end $$;
