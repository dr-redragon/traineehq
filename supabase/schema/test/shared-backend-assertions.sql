-- Assertions for 20261204090000_register_app_shared_backend.sql: TraineeHQ and
-- The Register app on one backend. Run by scripts/verify-shared-backend.sh on
-- the fully migrated schema, after the app's own assertions have passed on it.
--
-- Three people:
--   S  a TraineeHQ super admin
--   T  a TraineeHQ trainee
--   A  somebody who signed in only to the app (no TraineeHQ role)

\set ON_ERROR_STOP on

begin;

insert into public.deaneries (id, name, short_name, slug) values
  ('d5000000-0000-4000-8000-000000000001', 'Shared Deanery', 'Shared', 'shared');
insert into public.specialties (id, deanery_id, name, short_name, slug) values
  ('55000000-0000-4000-8000-000000000001', 'd5000000-0000-4000-8000-000000000001', 'Otolaryngology', 'ENT', 'ent');
insert into public.schools (id, deanery_id, name, short_name, slug) values
  ('5c000000-0000-4000-8000-000000000001', 'd5000000-0000-4000-8000-000000000001', 'School of Surgery', 'Surgery', 'surgery');
insert into public.announcements (id, deanery_id, title, content, is_active) values
  ('5a000000-0000-4000-8000-000000000001', 'd5000000-0000-4000-8000-000000000001', 'Rota', 'Out next week', true);

insert into auth.users (id, email, raw_user_meta_data) values
  ('55555555-0000-4000-8000-000000000005', 'Super@Shared.example', '{}'),
  ('55555555-0000-4000-8000-000000000007', 'trainee@shared.example', '{"first_name":"Tess","last_name":"Trainee"}'),
  ('55555555-0000-4000-8000-00000000000a', 'app.only@shared.example', '{"given_name":"Ann","family_name":"App"}');

-- What TraineeHQ's own account routes do (access-request-email, invite-user,
-- register-invite): grant the role explicitly.
insert into public.user_roles (user_id, role, deanery_id) values
  ('55555555-0000-4000-8000-000000000005', 'trainee', null),
  ('55555555-0000-4000-8000-000000000005', 'super_admin', null),
  ('55555555-0000-4000-8000-000000000007', 'trainee', 'd5000000-0000-4000-8000-000000000001');

commit;

-- ----------------------------------------------------------------------------
-- 1. Sign-up makes a profile and no TraineeHQ role
-- ----------------------------------------------------------------------------
do $$
begin
  if exists (select 1 from public.user_roles where user_id = '55555555-0000-4000-8000-00000000000a') then
    raise exception 'FAIL 1: an app sign-up became a TraineeHQ member';
  end if;
  if (select first_name || ' ' || last_name from public.profiles
       where user_id = '55555555-0000-4000-8000-00000000000a') <> 'Ann App' then
    raise exception 'FAIL 1: the profile did not take the provider''s name';
  end if;
  if (select email from public.profiles where user_id = '55555555-0000-4000-8000-000000000005')
     <> 'super@shared.example' then
    raise exception 'FAIL 1: the profile email was not lower-cased';
  end if;
  raise notice 'ok  1  sign-up makes a profile, not a trainee';
end $$;

-- ----------------------------------------------------------------------------
-- 2. A TraineeHQ register is regular, always entitled, and saves without any
--    subscription
-- ----------------------------------------------------------------------------
begin;
set local role authenticated;
set local test.uid = '55555555-0000-4000-8000-000000000005';
do $$
declare _id uuid; _r jsonb;
begin
  _id := public.create_register(_deanery_id => 'd5000000-0000-4000-8000-000000000001',
                                _specialty_id => '55000000-0000-4000-8000-000000000001',
                                _name => null);
  if (select kind from public.registers where id = _id) <> 'regular' then
    raise exception 'FAIL 2: a TraineeHQ register is not regular';
  end if;
  if not public.register_is_entitled(_id) then
    raise exception 'FAIL 2: a TraineeHQ register needs a subscription';
  end if;
  _r := public.save_register(_id, '{"trainees":[],"sessions":[{"id":"s1","date":"2026-03-01"},{"id":"s2","date":"2026-04-01"}]}'::jsonb,
                             (select version from public.register_stores where register_id = _id));
  if (select jsonb_array_length(data->'sessions') from public.register_stores where register_id = _id) <> 2 then
    raise exception 'FAIL 2: the save did not land';
  end if;
  raise notice 'ok  2  TraineeHQ registers are regular, entitled, and save without a subscription';
end $$;
commit;

-- ----------------------------------------------------------------------------
-- 3. An app-only account sees nothing of TraineeHQ
-- ----------------------------------------------------------------------------
begin;
set local role authenticated;
set local test.uid = '55555555-0000-4000-8000-00000000000a';
do $$
begin
  if exists (select 1 from public.register_directory() where specialty_name is not null) then
    raise exception 'FAIL 3: the directory lists TraineeHQ registers to an app-only account';
  end if;
  if exists (select 1 from public.registers where specialty_id is not null) then
    raise exception 'FAIL 3: an app-only account reads TraineeHQ registers';
  end if;
  if exists (select 1 from public.announcements) then
    raise exception 'FAIL 3: an app-only account reads announcements';
  end if;
  if exists (select 1 from public.schools) then
    raise exception 'FAIL 3: an app-only account reads schools';
  end if;
  raise notice 'ok  3  an app-only account sees no TraineeHQ registers, announcements or schools';
end $$;

-- ...and makes events of its own, which belong to no deanery.
do $$
declare _r jsonb; _d record;
begin
  _r := public.create_register(_name => 'Spring Meeting', _kind => 'event', _organisation => 'ENT Society');
  select * into _d from public.register_directory();
  if _d.name <> 'Spring Meeting' or _d.deanery_name is not null or not _d.i_am_member
     or not _d.i_am_owner or _d.kind <> 'event' then
    raise exception 'FAIL 3b: the app event is not listed as the caller''s own: %', row_to_json(_d);
  end if;
  raise notice 'ok  3b an app account makes events with no deanery or specialty';
end $$;
commit;

-- ----------------------------------------------------------------------------
-- 4. A TraineeHQ trainee sees TraineeHQ's registers, not other people's events
-- ----------------------------------------------------------------------------
begin;
set local role authenticated;
set local test.uid = '55555555-0000-4000-8000-000000000007';
do $$
declare _d record;
begin
  select * into _d from public.register_directory() where specialty_name = 'Otolaryngology';
  if _d.id is null or _d.i_am_member or _d.deanery_name <> 'Shared Deanery' then
    raise exception 'FAIL 4: a trainee does not see the TraineeHQ register as before: %', row_to_json(_d);
  end if;
  if exists (select 1 from public.register_directory() where kind = 'event') then
    raise exception 'FAIL 4: a trainee sees somebody else''s app event';
  end if;
  if not exists (select 1 from public.announcements) or not exists (select 1 from public.schools) then
    raise exception 'FAIL 4: a trainee lost announcements or schools';
  end if;
  raise notice 'ok  4  TraineeHQ accounts see what they saw before, and no app events';
end $$;
commit;

-- ----------------------------------------------------------------------------
-- 5. A viewer cannot save
-- ----------------------------------------------------------------------------
insert into public.register_members (register_id, user_id, role)
select id, '55555555-0000-4000-8000-000000000007', 'viewer' from public.registers where slug = 'shared-ent';

begin;
set local role authenticated;
set local test.uid = '55555555-0000-4000-8000-000000000007';
do $$
declare _id uuid := (select id from public.registers where slug = 'shared-ent');
begin
  begin
    perform public.save_register(_id, '{}'::jsonb,
      (select version from public.register_stores where register_id = _id));
    raise exception 'FAIL 5: a viewer saved';
  exception when others then
    if sqlerrm not like '%view-only%' then raise; end if;
  end;
  raise notice 'ok  5  viewers cannot save';
end $$;
commit;

-- ----------------------------------------------------------------------------
-- 6. The app's contact clear-out never touches a TraineeHQ register
-- ----------------------------------------------------------------------------
do $$
declare _thq uuid := (select id from public.registers where slug = 'shared-ent');
        _evt uuid := (select id from public.registers where name = 'Spring Meeting');
        _s1 uuid; _s2 uuid;
begin
  insert into public.register_sessions (register_id, title, session_date, local_id)
  values (_thq, 'Old teaching', current_date - 400, 'old1') returning id into _s1;
  insert into public.register_sessions (register_id, title, session_date, local_id)
  values (_evt, 'Old event', current_date - 400, 'old2') returning id into _s2;
  insert into public.register_attendees (session_id, name, email) values
    (_s1, 'Kept Trainee', 'kept@example.org'),
    (_s2, 'Gone Delegate', 'gone@example.org');
  update public.registers set published_at = now() - interval '400 days' where id in (_thq, _evt);

  perform public.purge_unconsented_contacts();

  if (select email from public.register_attendees where session_id = _s1) <> 'kept@example.org' then
    raise exception 'FAIL 6: a TraineeHQ attendee''s address was deleted';
  end if;
  if (select email from public.register_attendees where session_id = _s2) not like '%@no-email.invalid' then
    raise exception 'FAIL 6: an old app event kept an unconsented address';
  end if;
  raise notice 'ok  6  the clear-out deletes old event addresses and never a TraineeHQ one';
end $$;

-- ----------------------------------------------------------------------------
-- 7. The public check-in lookup works for both kinds, anonymously
-- ----------------------------------------------------------------------------
-- Looked up first: anon cannot read register_sessions, which is the point.
select set_config('test.thq_day', (select id::text from public.register_sessions where local_id = 'old1'), false),
       set_config('test.app_day', (select id::text from public.register_sessions where local_id = 'old2'), false);

begin;
set local role anon;
do $$
begin
  if (select kind from public.register_public_session(current_setting('test.thq_day')::uuid)) <> 'regular' then
    raise exception 'FAIL 7: check-in cannot read a TraineeHQ day';
  end if;
  if (select organisation from public.register_public_session(current_setting('test.app_day')::uuid)) <> 'ENT Society' then
    raise exception 'FAIL 7: check-in cannot read an app event';
  end if;
  raise notice 'ok  7  anonymous check-in reads both kinds of day';
end $$;
commit;

-- ----------------------------------------------------------------------------
-- 8. A register with a specialty still needs its deanery
-- ----------------------------------------------------------------------------
do $$
begin
  begin
    insert into public.registers (name, slug, specialty_id)
    values ('Orphan', 'orphan', '55000000-0000-4000-8000-000000000001');
    raise exception 'FAIL 8: a specialty register without a deanery was accepted';
  exception when check_violation then null;
  end;
  raise notice 'ok  8  a specialty register still needs a deanery';
end $$;

do $$ begin raise notice 'All shared-backend assertions passed.'; end $$;
