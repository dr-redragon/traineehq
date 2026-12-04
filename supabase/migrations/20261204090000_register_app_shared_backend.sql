-- One backend for TraineeHQ and The Register app.
--
-- The Register (github.com/dr-redragon/register-app: the iPhone, iPad and
-- Android app, and its website) began as a copy of TraineeHQ's teaching
-- register and grew its own project. From here on both apps sign in against
-- THIS project and read and write the same registers. A teaching register
-- made in TraineeHQ opens in the app, and a check-in QR code printed by the app
-- points at traineehq.com/registers/checkin.
--
-- What this adds, all of it additive to what TraineeHQ already has:
--
--   registers      two kinds. 'regular' is every register TraineeHQ has today
--                  (one per specialty per deanery) and anything like it made
--                  in the app. 'event' is a one-day event made in the app. The
--                  app's registers belong to no specialty or deanery, so those
--                  two columns become optional, but a register with a
--                  specialty still needs its deanery.
--                  Also: organisation, certificate design, publishing.
--   members        a third role, 'viewer' (read only).
--   attendees      what each delegate consented to at check-in.
--   invitations    collaborators invited by email (register_invites).
--   billing        the app's subscriptions (Stripe and App Store / Google
--                  Play) and its free allowance of published events. A
--                  TraineeHQ register (one with a specialty) is ALWAYS
--                  entitled: none of this ever makes one read-only.
--   account_apps   which TraineeHQ apps an account has used.
--
-- What changes for TraineeHQ itself:
--
--   * Sign-up no longer makes everybody a trainee. The app lets anybody sign
--     in with Google, Apple, NHSmail or an emailed link; those accounts must
--     not become TraineeHQ trainees. Every route by which TraineeHQ creates an
--     account already grants the role itself (access-request-email,
--     invite-user; register-invite now does too).
--   * What any signed-in account could read — active announcements, schools,
--     inactive deaneries, the list of registers — now needs a TraineeHQ role,
--     so an app-only account sees none of it. Existing users all hold one.
--   * register_directory(), register_archive() and register_public_session()
--     return more columns (the union of both apps'); nothing is removed.
--     register_directory() also returns the app's registers the caller is a
--     member of, which have no deanery or specialty (deanery_name null).
--   * save_register() and restore_register_version() refuse viewers.
--
-- Re-runnable, like every migration here.

-- An enum value cannot be added inside a transaction that then uses it. Nothing
-- below uses 'viewer' as a literal, so this is safe either way.
alter type public.register_role add value if not exists 'viewer';

begin;

do $$ begin
  create type public.register_kind as enum ('regular', 'event');
exception when duplicate_object then null; end $$;

-- ------------------------------------------------------------- registers --
alter table public.registers
  add column if not exists kind public.register_kind not null default 'regular',
  add column if not exists organisation text,
  add column if not exists certificate_design jsonb not null default '{}'::jsonb,
  add column if not exists published_at timestamptz,
  add column if not exists contacts_purged_at timestamptz;

alter table public.registers alter column specialty_id drop not null;
alter table public.registers alter column deanery_id   drop not null;

alter table public.registers drop constraint if exists registers_specialty_needs_deanery;
alter table public.registers add constraint registers_specialty_needs_deanery
  check (specialty_id is null or deanery_id is not null);

alter table public.registers drop constraint if exists registers_organisation_length;
alter table public.registers add constraint registers_organisation_length
  check (organisation is null or char_length(organisation) <= 80);

alter table public.registers drop constraint if exists registers_certificate_design_check;
alter table public.registers add constraint registers_certificate_design_check
  check (jsonb_typeof(certificate_design) = 'object' and pg_column_size(certificate_design) <= 4096);

create index if not exists registers_created_by_idx on public.registers (created_by);

-- -------------------------------------------------------------- attendees --
-- What a delegate agreed to at sign-in beyond this one event. Empty means the
-- address is for this event only (and, for an app event, deleted
-- register_contact_retention_days() after it).
alter table public.register_attendees
  add column if not exists consents jsonb not null default '[]'::jsonb;
alter table public.register_attendees drop constraint if exists register_attendees_consents_check;
alter table public.register_attendees add constraint register_attendees_consents_check
  check (jsonb_typeof(consents) = 'array' and pg_column_size(consents) <= 4096);

-- ------------------------------------------------------------ new tables --
-- Written only by the app's Stripe webhook and billing functions.
create table if not exists public.subscriptions (
  user_id                uuid primary key references auth.users(id) on delete cascade,
  stripe_customer_id     text unique,
  stripe_subscription_id text unique,
  status                 text not null default 'none',
  price_id               text,
  current_period_end     timestamptz,
  cancel_at_period_end   boolean not null default false,
  created_at             timestamptz not null default now(),
  updated_at             timestamptz not null default now()
);

-- Written only by the app's revenuecat-webhook and store-sync functions.
create table if not exists public.store_subscriptions (
  user_id       uuid primary key references auth.users(id) on delete cascade,
  store         text not null check (char_length(store) between 1 and 32),
  product_id    text check (product_id is null or char_length(product_id) <= 200),
  expires_at    timestamptz,
  will_renew    boolean not null default false,
  billing_issue boolean not null default false,
  sandbox       boolean not null default false,
  updated_at    timestamptz not null default now()
);

create table if not exists public.account_apps (
  user_id      uuid not null references auth.users(id) on delete cascade,
  app          text not null check (app ~ '^[a-z][a-z0-9-]{1,30}$'),
  joined_at    timestamptz not null default now(),
  last_seen_at timestamptz not null default now(),
  primary key (user_id, app)
);

create table if not exists public.register_invites (
  id          uuid primary key default gen_random_uuid(),
  register_id uuid not null references public.registers(id) on delete cascade,
  email       text not null check (email = lower(btrim(email)) and email like '%_@_%._%'),
  role        public.register_role not null default 'editor',
  token       text not null unique,
  invited_by  uuid references auth.users(id) on delete set null,
  created_at  timestamptz not null default now(),
  expires_at  timestamptz not null default now() + interval '14 days',
  accepted_at timestamptz,
  accepted_by uuid references auth.users(id) on delete set null
);
create unique index if not exists register_invites_one_open
  on public.register_invites (register_id, email) where accepted_at is null;
create index if not exists register_invites_email_idx
  on public.register_invites (email) where accepted_at is null;
create index if not exists register_invites_register_idx
  on public.register_invites (register_id);

-- Every event an account has published: what the free allowance counts.
create table if not exists public.event_publications (
  id           bigint generated always as identity primary key,
  user_id      uuid not null references auth.users(id) on delete cascade,
  register_id  uuid unique references public.registers(id) on delete set null,
  published_at timestamptz not null default now()
);
create index if not exists event_publications_user_idx
  on public.event_publications (user_id, published_at);

drop trigger if exists set_updated_at on public.subscriptions;
create trigger set_updated_at before update on public.subscriptions
  for each row execute function public.update_updated_at_column();

-- ------------------------------------------------------- TraineeHQ roles --
-- Whether an account belongs to TraineeHQ itself, as opposed to having signed
-- in only to the app. Every TraineeHQ account holds at least one role.
create or replace function public.is_traineehq_member(_user_id uuid)
returns boolean language sql stable security definer set search_path = public as $$
  select exists (select 1 from public.user_roles where user_id = _user_id);
$$;

-- Sign-up makes a profile and nothing else. Every sign-in provider names
-- people differently: Google sends given_name and family_name, Microsoft (the
-- NHS route) full_name, Apple a name only on the very first sign-in.
create or replace function public.handle_new_user()
returns trigger language plpgsql security definer set search_path = public as $$
declare
  _meta jsonb := coalesce(new.raw_user_meta_data, '{}'::jsonb);
  _full text  := btrim(coalesce(_meta->>'full_name', _meta->>'name', ''));
  _first text := nullif(btrim(coalesce(_meta->>'given_name', _meta->>'first_name',
                                       split_part(_full, ' ', 1))), '');
  _last text  := nullif(btrim(coalesce(_meta->>'family_name', _meta->>'last_name',
                                       nullif(substr(_full, length(split_part(_full, ' ', 1)) + 2), ''))), '');
begin
  insert into public.profiles (user_id, email, first_name, last_name)
  values (new.id, lower(new.email), _first, _last)
  on conflict (user_id) do nothing;
  return new;
end;
$$;

-- ------------------------------------------------ the app's own functions --
-- Copied from the app's schema unchanged, except register_is_entitled(): a
-- register with a specialty (a TraineeHQ register) is always entitled.
create or replace function public.can_edit_register(_user_id uuid, _register_id uuid)
 RETURNS boolean
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
  select exists (
    select 1 from public.register_members
     where user_id = _user_id and register_id = _register_id
       and role::text in ('owner', 'editor')
  );
$function$

;

create or replace function public.has_active_subscription(_user_id uuid)
 RETURNS boolean
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
  -- past_due is Stripe still retrying the card: the register stays writable
  -- through that, and Stripe moves the status on if the retries run out.
  -- A store subscription counts until it expires (grace period included).
  select exists (
    select 1 from public.subscriptions
     where user_id = _user_id
       and status in ('active', 'trialing', 'past_due', 'comp')
  ) or exists (
    select 1 from public.store_subscriptions
     where user_id = _user_id
       and (expires_at is null or expires_at > now())
  );
$function$

;

create or replace function public.register_free_events_per_year()
 RETURNS integer
 LANGUAGE sql
 IMMUTABLE
 SET search_path TO 'public'
AS $function$ select 7 $function$

;

create or replace function public.register_contact_retention_days()
 RETURNS integer
 LANGUAGE sql
 IMMUTABLE
 SET search_path TO 'public'
AS $function$ select 90 $function$

;

create or replace function public.register_max_bytes()
 RETURNS integer
 LANGUAGE sql
 IMMUTABLE
 SET search_path TO 'public'
AS $function$ select 4 * 1024 * 1024 $function$

;

create or replace function public.register_day_count(_data jsonb)
 RETURNS integer
 LANGUAGE sql
 IMMUTABLE
 SET search_path TO 'public'
AS $function$
  select case when jsonb_typeof(_data->'sessions') = 'array'
              then jsonb_array_length(_data->'sessions') else 0 end;
$function$

;

create or replace function public.event_allowance(_user_id uuid)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
declare
  _first  timestamptz;
  _start  timestamptz;
  _years  integer;
  _used   integer := 0;
  _limit  integer := public.register_free_events_per_year();
begin
  select min(published_at) into _first from public.event_publications where user_id = _user_id;
  if _first is not null then
    _years := extract(year from age(now(), _first))::integer;
    _start := _first + make_interval(years => _years);
    select count(*) into _used from public.event_publications
     where user_id = _user_id and published_at >= _start
       and published_at < _start + interval '1 year';
  end if;
  return jsonb_build_object(
    'unlimited',    public.has_active_subscription(_user_id),
    'limit',        _limit,
    'used',         _used,
    'remaining',    greatest(_limit - _used, 0),
    'window_start', _start,
    'window_end',   _start + interval '1 year'
  );
end;
$function$

;

create or replace function public.my_plan()
 RETURNS jsonb
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
  select jsonb_build_object(
    'subscribed',           public.has_active_subscription(auth.uid()),
    'status',               coalesce(s.status, 'none'),
    'current_period_end',   s.current_period_end,
    'cancel_at_period_end', coalesce(s.cancel_at_period_end, false),
    'managed_by_stripe',    s.stripe_subscription_id is not null,
    -- A store subscription that is still running: which store bills it, when
    -- it ends or renews, and whether it will.
    'store',                case when st.expires_at is null or st.expires_at > now() then st.store end,
    'store_period_end',     case when st.expires_at is null or st.expires_at > now() then st.expires_at end,
    'store_will_renew',     coalesce(st.will_renew, false),
    'store_billing_issue',  coalesce(st.billing_issue, false),
    'events',               public.event_allowance(auth.uid())
  )
  from (select auth.uid() as uid) me
  left join public.subscriptions s on s.user_id = me.uid
  left join public.store_subscriptions st on st.user_id = me.uid;
$function$

;

create or replace function public.register_is_entitled(_register_id uuid)
 RETURNS boolean
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
  select exists (
    select 1 from public.registers r
     where r.id = _register_id
       and (r.kind = 'event'
            or r.specialty_id is not null
            or exists (
              select 1 from public.register_members m
               where m.register_id = r.id
                 and m.role = 'owner'
                 and public.has_active_subscription(m.user_id)))
  );
$function$

;

create or replace function public.assert_register_writable(_register_id uuid)
 RETURNS void
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
begin
  if not public.register_is_entitled(_register_id) then
    raise exception 'This register is read-only: none of its owners has an active subscription'
      using hint = 'Nothing has been deleted. An owner can subscribe from the Account page to carry on.';
  end if;
end;
$function$

;

create or replace function public.join_app(_app text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
declare
  _caller uuid := auth.uid();
  _new    boolean;
begin
  if _caller is null then
    raise exception 'Sign in first';
  end if;
  if _app !~ '^[a-z][a-z0-9-]{1,30}$' then
    raise exception 'Not an app name';
  end if;
  insert into public.account_apps (user_id, app) values (_caller, _app)
  on conflict (user_id, app) do update set last_seen_at = now()
  returning (xmax = 0) into _new;
  return jsonb_build_object(
    'app', _app,
    'first_visit', _new,
    'apps', (select jsonb_agg(app order by joined_at) from public.account_apps where user_id = _caller));
end;
$function$

;

create or replace function public.invite_to_register(_register_id uuid, _email text, _role register_role DEFAULT 'editor'::register_role)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
declare
  _caller uuid := auth.uid();
  _clean  text := lower(btrim(coalesce(_email, '')));
  _inv    public.register_invites;
begin
  if _caller is null then
    raise exception 'You must be signed in';
  end if;

  if not public.is_register_owner(_caller, _register_id) then
    raise exception 'Only an owner can invite people to this register';
  end if;

  if _clean !~ '^[^\s@]+@[^\s@]+\.[^\s@]+$' then
    raise exception 'That does not look like an email address';
  end if;

  if exists (
    select 1 from public.register_members m
      join auth.users u on u.id = m.user_id
     where m.register_id = _register_id and lower(u.email) = _clean
  ) then
    raise exception 'That person already has access to this register';
  end if;

  -- Each invitation is an email this service sends in the owner's name. A
  -- ceiling on how many can be outstanding keeps a register from being used
  -- to send mail to a list of strangers.
  if (select count(*) from public.register_invites
       where register_id = _register_id and accepted_at is null and email <> _clean) >= 50 then
    raise exception 'This register already has 50 invitations waiting'
      using hint = 'Withdraw the ones no longer needed, then invite again.';
  end if;

  -- Inviting the same address again replaces the earlier invitation: a new
  -- link, a new fortnight, and the old link stops working.
  insert into public.register_invites (register_id, email, role, token, invited_by)
  values (_register_id, _clean, _role,
          replace(gen_random_uuid()::text, '-', '') || replace(gen_random_uuid()::text, '-', ''),
          _caller)
  on conflict (register_id, email) where accepted_at is null
  do update set role       = excluded.role,
                token      = excluded.token,
                invited_by = excluded.invited_by,
                created_at = now(),
                expires_at = now() + interval '14 days'
  returning * into _inv;

  insert into public.audit_log (user_id, action, details)
  values (_caller, 'register.invited', jsonb_build_object(
    'register_id', _register_id, 'email', _clean, 'role', _role));

  return jsonb_build_object(
    'id', _inv.id, 'email', _inv.email, 'token', _inv.token, 'expires_at', _inv.expires_at);
end;
$function$

;

create or replace function public.register_invite_preview(_token text)
 RETURNS jsonb
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
  select jsonb_build_object(
    'register_name', r.name,
    'organisation',  r.organisation,
    'kind',          r.kind,
    'role',          i.role,
    'invited_by',    nullif(btrim(coalesce(p.first_name, '') || ' ' || coalesce(p.last_name, '')), ''),
    'usable',        i.accepted_at is null and i.expires_at > now() and r.archived_at is null,
    -- An owner invitation is only for the address it was sent to; see
    -- accept_register_invite().
    'wrong_account', i.role = 'owner' and not exists (
                       select 1 from auth.users u
                        where u.id = auth.uid() and lower(u.email) = i.email
                          and u.email_confirmed_at is not null),
    'already_member', public.is_register_member(auth.uid(), r.id),
    'slug',          case when public.is_register_member(auth.uid(), r.id) then r.slug end
  )
  from public.register_invites i
  join public.registers r on r.id = i.register_id
  left join public.profiles p on p.user_id = i.invited_by
  where auth.uid() is not null and i.token = _token;
$function$

;

create or replace function public.accept_register_invite(_token text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
declare
  _caller uuid := auth.uid();
  _inv    public.register_invites;
  _reg    public.registers;
begin
  if _caller is null then
    raise exception 'Sign in to accept this invitation';
  end if;

  select * into _inv from public.register_invites where token = _token for update;
  if _inv.id is null then
    raise exception 'This invitation has been withdrawn or replaced'
      using hint = 'Ask whoever invited you to send it again.';
  end if;

  select * into _reg from public.registers where id = _inv.register_id;
  if _reg.archived_at is not null then
    raise exception 'That register has been deleted';
  end if;

  -- Somebody already inside opening the link — the owner checking it works —
  -- must not use it up.
  if public.is_register_member(_caller, _inv.register_id) then
    return jsonb_build_object('register_id', _reg.id, 'slug', _reg.slug, 'name', _reg.name);
  end if;

  if _inv.accepted_at is not null then
    raise exception 'This invitation has already been used';
  end if;
  if _inv.expires_at < now() then
    raise exception 'This invitation has expired'
      using hint = 'Ask whoever invited you to send it again.';
  end if;

  -- A link can be forwarded, and whoever holds it may use it. That is an
  -- acceptable way to become an editor or a viewer; it is not an acceptable
  -- way to become an owner, who can read everything, remove everybody else
  -- and delete the register. An owner invitation is therefore good only for
  -- the address it was sent to, proven by signing in with it.
  if _inv.role = 'owner' and not exists (
    select 1 from auth.users u
     where u.id = _caller and lower(u.email) = _inv.email and u.email_confirmed_at is not null
  ) then
    raise exception 'This invitation is for a different account'
      using hint = 'It makes its holder an owner, so it can only be accepted by signing in with the address it was sent to.';
  end if;

  insert into public.register_members (register_id, user_id, role, granted_by)
  values (_inv.register_id, _caller, _inv.role, _inv.invited_by)
  on conflict (register_id, user_id) do nothing;

  update public.register_invites
     set accepted_at = now(), accepted_by = _caller
   where id = _inv.id;

  return jsonb_build_object('register_id', _reg.id, 'slug', _reg.slug, 'name', _reg.name);
end;
$function$

;

create or replace function public.claim_register_invites()
 RETURNS integer
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
declare
  _caller uuid := auth.uid();
  _email  text;
  _inv    public.register_invites;
  _count  integer := 0;
begin
  if _caller is null then
    return 0;
  end if;

  select lower(email) into _email
    from auth.users
   where id = _caller and email_confirmed_at is not null;
  if _email is null then
    return 0;
  end if;

  for _inv in
    select i.* from public.register_invites i
      join public.registers r on r.id = i.register_id and r.archived_at is null
     where i.email = _email and i.accepted_at is null and i.expires_at > now()
       for update of i
  loop
    insert into public.register_members (register_id, user_id, role, granted_by)
    values (_inv.register_id, _caller, _inv.role, _inv.invited_by)
    on conflict (register_id, user_id) do nothing;

    update public.register_invites
       set accepted_at = now(), accepted_by = _caller
     where id = _inv.id;
    _count := _count + 1;
  end loop;

  return _count;
end;
$function$

;

create or replace function public.register_claim_event_publication(_register_id uuid, _user_id uuid)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
declare
  r       public.registers%rowtype;
  _owner  uuid;
  _allow  jsonb;
begin
  select * into r from public.registers where id = _register_id for update;
  if not found then
    raise exception 'That register does not exist';
  end if;
  if r.kind <> 'event' or r.published_at is not null then
    return jsonb_build_object('ok', true, 'counted', false);
  end if;

  -- The event counts against whoever made it; failing that, whoever publishes.
  _owner := coalesce(r.created_by, _user_id);
  _allow := public.event_allowance(_owner);
  if not (_allow->>'unlimited')::boolean and (_allow->>'remaining')::int <= 0 then
    raise exception 'All % free events for this year have been published', _allow->>'limit'
      using hint = format('Your allowance starts again on %s. Drafts can still be prepared, or subscribe for unlimited events.',
                          to_char((_allow->>'window_end')::timestamptz, 'FMDD Mon YYYY'));
  end if;

  insert into public.event_publications (user_id, register_id) values (_owner, _register_id)
  on conflict (register_id) do nothing;
  update public.registers set published_at = now() where id = _register_id;
  return jsonb_build_object('ok', true, 'counted', true, 'allowance', public.event_allowance(_owner));
end;
$function$

;

create or replace function public.register_mailing_list(_register_id uuid DEFAULT NULL::uuid)
 RETURNS TABLE(register_id uuid, register_name text, event_date date, name text, email text, consents jsonb)
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
  select r.id, r.name, s.session_date, a.name, a.email, a.consents
    from public.register_attendees a
    join public.register_sessions s on s.id = a.session_id
    join public.registers r on r.id = s.register_id
   where jsonb_array_length(a.consents) > 0
     and a.email not like '%@no-email.invalid'
     and (_register_id is null or r.id = _register_id)
     and r.archived_at is null
     and public.can_edit_register(auth.uid(), r.id)
   order by s.session_date desc, a.name;
$function$

;

create or replace function public.registers_solely_owned_by(_user_id uuid)
 RETURNS SETOF uuid
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
  select m.register_id
    from public.register_members m
   where m.user_id = _user_id and m.role = 'owner'
     and not exists (
       select 1 from public.register_members o
        where o.register_id = m.register_id and o.role = 'owner' and o.user_id <> _user_id);
$function$

;

create or replace function public.purge_unconsented_contacts()
 RETURNS integer
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
declare
  _reg   uuid;
  _keep  text[];
  _n     integer := 0;
begin
  for _reg in
    select r.id from public.registers r
     where r.kind = 'event' and r.published_at is not null and r.contacts_purged_at is null
       and (select max(s.session_date) from public.register_sessions s where s.register_id = r.id)
           < current_date - public.register_contact_retention_days()
  loop
    update public.register_attendees a
       set email = 'removed-' || a.id || '@no-email.invalid'
      from public.register_sessions s
     where s.id = a.session_id and s.register_id = _reg
       and jsonb_array_length(a.consents) = 0
       and a.email not like '%@no-email.invalid';

    select coalesce(array_agg(distinct lower(a.email)), '{}') into _keep
      from public.register_attendees a
      join public.register_sessions s on s.id = a.session_id
     where s.register_id = _reg and jsonb_array_length(a.consents) > 0;

    -- Not a version: the trigger keeps no snapshot of this, and the history
    -- that held the addresses goes with them.
    update public.register_stores st
       set data = jsonb_set(st.data, '{trainees}', coalesce((
             select jsonb_agg(case when lower(coalesce(t->>'email', '')) = any(_keep) then t
                                   else t - 'email' end order by i)
               from jsonb_array_elements(st.data->'trainees') with ordinality as x(t, i)
           ), '[]'::jsonb))
     where st.register_id = _reg and jsonb_typeof(st.data->'trainees') = 'array';
    delete from public.register_store_history where register_id = _reg;

    update public.registers set contacts_purged_at = now() where id = _reg;
    _n := _n + 1;
  end loop;
  return _n;
end;
$function$

;


-- --------------------------------------- functions both apps had, merged --
-- The app's versions: each is TraineeHQ's plus a check (viewers cannot save,
-- an unentitled register is read-only, an event is one day, a roster cap) or
-- an extra field (the register's own grades on the sign-in form).
create or replace function public.create_register(_name text, _kind register_kind DEFAULT 'event'::register_kind, _organisation text DEFAULT NULL::text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
declare
  _caller uuid := auth.uid();
  _clean  text := btrim(coalesce(_name, ''));
  _base   text;
  _slug   text;
  _id     uuid;
begin
  if _caller is null then
    raise exception 'You must be signed in to create a register';
  end if;

  if char_length(_clean) < 2 or char_length(_clean) > 80 then
    raise exception 'Give the register a name between 2 and 80 characters';
  end if;

  if _kind = 'regular' and not public.has_active_subscription(_caller) then
    raise exception 'A regular register needs a subscription'
      using hint = 'Subscribe from the Account page, or create a free event register instead.';
  end if;

  _base := left(coalesce(nullif(btrim(regexp_replace(lower(_clean), '[^a-z0-9]+', '-', 'g'), '-'), ''),
                         'register'), 40);
  loop
    -- The suffix makes the address unguessable from the name and keeps two
    -- registers with the same name apart.
    _slug := _base || '-' || substr(md5(gen_random_uuid()::text), 1, 6);
    exit when not exists (select 1 from public.registers where slug = _slug);
  end loop;

  insert into public.registers (name, organisation, kind, slug, created_by)
  values (_clean, nullif(btrim(coalesce(_organisation, '')), ''), _kind, _slug, _caller)
  returning id into _id;

  insert into public.register_stores (register_id, updated_by) values (_id, _caller);

  insert into public.register_members (register_id, user_id, role, granted_by)
  values (_id, _caller, 'owner', _caller);

  return jsonb_build_object('id', _id, 'slug', _slug);
end;
$function$

;

create or replace function public.register_enrol_trainee(_session_id uuid, _name text, _email text, _grade text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
declare
  _register   uuid;
  _local      text;
  _name_in    text := btrim(coalesce(_name, ''));
  _email_in   text := nullif(btrim(lower(coalesce(_email, ''))), '');
  _grade_in   text := btrim(coalesce(_grade, ''));
  _trainee_id text;
  _index      integer;
  _has_email  boolean;
  _created    boolean := false;
begin
  if _name_in = '' then
    return jsonb_build_object('trainee_id', null, 'created', false);
  end if;

  select s.register_id, s.local_id into _register, _local
    from public.register_sessions s where s.id = _session_id;

  if _register is null then
    return jsonb_build_object('trainee_id', null, 'created', false);
  end if;

  -- Two people signing in at the same moment both read-modify-write this one
  -- row; without the lock the second append silently overwrites the first.
  perform 1 from public.register_stores where register_id = _register for update;
  if not found then
    return jsonb_build_object('trainee_id', null, 'created', false);
  end if;

  -- A name already on the roster — a misread list, a second sign-in from another
  -- device — attaches to that record rather than creating a duplicate.
  select t->>'id', i, nullif(btrim(coalesce(t->>'email', '')), '') is not null
    into _trainee_id, _index, _has_email
    from public.register_stores,
         lateral jsonb_array_elements(data->'trainees') with ordinality as arr(t, i)
   where register_id = _register
     and lower(btrim(t->>'name')) = lower(_name_in)
   limit 1;

  if _trainee_id is null then
    -- Adding oneself is open to anybody holding the day's link, so it has a
    -- ceiling: without one a script could grow the roster without limit. Far
    -- above any real event; an organiser can still add people by hand.
    if (select jsonb_array_length(coalesce(data->'trainees', '[]'::jsonb))
          from public.register_stores where register_id = _register) >= 5000 then
      return jsonb_build_object('trainee_id', null, 'created', false);
    end if;

    _created := true;
    -- The same shape of id the browser generates (7 base-36 characters), so
    -- nothing downstream can tell a self-registered trainee from a typed one.
    _trainee_id := substr(md5(random()::text || clock_timestamp()::text), 1, 7);

    update public.register_stores
       set data = jsonb_set(
                    coalesce(data, '{}'::jsonb), '{trainees}',
                    coalesce(data->'trainees', '[]'::jsonb) || jsonb_build_array(
                      jsonb_build_object(
                        'id', _trainee_id,
                        'name', _name_in,
                        'email', coalesce(_email_in, ''),
                        'grade', _grade_in,
                        -- Empty, exactly as a trainee added by hand is. The next
                        -- organiser load dates the grade from the attendance
                        -- written below, so a later sign-in supersedes it on the
                        -- same rule as everybody else's.
                        'gradeFrom', ''
                      )),
                    true),
           updated_at = now()
     where register_id = _register;

  elsif _email_in is not null and not _has_email then
    -- Known already, but with no address on file: take the one they typed.
    update public.register_stores
       set data = jsonb_set(data, array['trainees', (_index - 1)::text, 'email'],
                            to_jsonb(_email_in), true),
           updated_at = now()
     where register_id = _register;
  end if;

  -- Mark them present. An unpublished day has no blob key; the roster entry
  -- still stands, there is simply no cell for it yet.
  if _local is not null then
    perform public.register_record_checkin(_session_id, _trainee_id, _grade_in);
  end if;

  return jsonb_build_object('trainee_id', _trainee_id, 'created', _created);
end;
$function$

;

create or replace function public.register_public_roster(_session_id uuid)
 RETURNS jsonb
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
  select jsonb_build_object(
    'trainees', coalesce((
      select jsonb_agg(jsonb_build_object(
               'id',        t->>'id',
               'name',      t->>'name',
               'has_email', nullif(btrim(coalesce(t->>'email', '')), '') is not null
             ) order by t->>'name')
        from jsonb_array_elements(st.data->'trainees') t
    ), '[]'::jsonb),
    'sessions', coalesce((
      select jsonb_agg(jsonb_build_object(
               'id', sn->>'id', 'month', sn->>'month', 'title', sn->>'title'))
        from jsonb_array_elements(st.data->'sessions') sn
    ), '[]'::jsonb),
    -- The register's own list of grades or roles for the sign-in form, if its
    -- organisers have set one. Null means the form's defaults.
    'grades', case when jsonb_typeof(st.data->'settings'->'grades') = 'array'
                   then st.data->'settings'->'grades' end
  )
  from public.register_sessions s
  join public.register_stores  st on st.register_id = s.register_id
 where s.id = _session_id;
$function$

;

create or replace function public.restore_register_version(_register_id uuid, _version bigint)
 RETURNS bigint
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
declare
  _caller uuid := auth.uid();
  _data   jsonb;
  _new    bigint;
begin
  if not public.is_register_owner(_caller, _register_id) then
    raise exception 'Only an owner of this register can restore an earlier version';
  end if;

  perform public.assert_register_writable(_register_id);

  select data into _data from public.register_store_history
   where register_id = _register_id and version = _version;
  if _data is null then
    raise exception 'That version is not in the history';
  end if;

  update public.register_stores
     set data = _data, version = version + 1, updated_at = now(), updated_by = _caller
   where register_id = _register_id
  returning version into _new;

  insert into public.audit_log (user_id, action, details)
  values (_caller, 'register.version_restored', jsonb_build_object(
    'register_id', _register_id, 'restored_version', _version, 'new_version', _new));
  return _new;
end;
$function$

;

create or replace function public.save_register(_register_id uuid, _data jsonb, _expected_version bigint)
 RETURNS bigint
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
declare
  _caller  uuid := auth.uid();
  _kind    public.register_kind;
  _version bigint;
begin
  if _caller is null or not public.is_register_member(_caller, _register_id) then
    raise exception 'You do not have access to that register';
  end if;

  if not public.can_edit_register(_caller, _register_id) then
    raise exception 'You have view-only access to this register'
      using hint = 'Ask one of its owners if you need to make changes.';
  end if;

  if jsonb_typeof(_data) is distinct from 'object' then
    raise exception 'That is not a register';
  end if;

  if pg_column_size(_data) > public.register_max_bytes() then
    raise exception 'This register has grown too large to save';
  end if;

  perform public.assert_register_writable(_register_id);

  select kind into _kind from public.registers where id = _register_id;
  if _kind = 'event' and public.register_day_count(_data) > 1 then
    raise exception 'An event is a single day'
      using hint = 'Create another event for another day, or a regular register for teaching that runs through the year.';
  end if;

  update public.register_stores
     set data       = _data,
         version    = version + 1,
         updated_at = now(),
         updated_by = _caller
   where register_id = _register_id
     and version     = _expected_version
  returning version into _version;

  if _version is null then
    -- Either the register is gone, or somebody else saved first. Distinguish
    -- them, because the second is recoverable by re-reading and the first is not.
    if not exists (select 1 from public.register_stores where register_id = _register_id) then
      raise exception 'That register does not exist';
    end if;
    raise exception 'This register was saved by somebody else while you were editing'
      using errcode = '40001',
            hint    = 'Reload to pick up their changes, then make your edit again.';
  end if;

  return _version;
end;
$function$

;


-- Wider return types need a drop first. Each returns everything both apps
-- read, so neither has to change what it asks for.
drop function if exists public.register_public_session(uuid);
create function public.register_public_session(_session_id uuid)
returns table(id uuid, title text, session_date date, location text, local_id text, form jsonb,
              options jsonb, kind public.register_kind, organisation text)
language sql stable security definer set search_path = public as $$
  select s.id, s.title, s.session_date, s.location, s.local_id,
         coalesce(s.form, f.form),
         coalesce(st.data->'settings'->'options', '{}'::jsonb),
         r.kind, r.organisation
    from public.register_sessions s
    join public.registers r on r.id = s.register_id
    left join public.register_forms f on f.register_id = s.register_id
    left join public.register_stores st on st.register_id = s.register_id
   where s.id = _session_id;
$$;

-- TraineeHQ lists every active TraineeHQ register (so a user can ask to join
-- one); the app lists the registers the caller belongs to. This returns both:
-- TraineeHQ's registers to TraineeHQ accounts, plus every register the caller
-- is a member of. i_am_member says which is which.
drop function if exists public.register_directory();
create function public.register_directory()
returns table(id uuid, name text, slug text,
              deanery_name text, specialty_name text, organisation text, kind public.register_kind,
              member_count bigint, i_am_member boolean, i_am_owner boolean, my_role public.register_role,
              certificate_logo_path text, certificate_design jsonb, entitled boolean,
              created_at timestamptz, published_at timestamptz, event_date text,
              my_request public.request_status)
language sql stable security definer set search_path = public as $$
  select r.id, r.name, r.slug, d.name, s.name, r.organisation, r.kind,
         (select count(*) from public.register_members m where m.register_id = r.id),
         me.user_id is not null,
         coalesce(me.role = 'owner', false),
         me.role,
         r.certificate_logo_path,
         r.certificate_design,
         public.register_is_entitled(r.id),
         r.created_at,
         r.published_at,
         case when r.kind = 'event' then (
           select min(sn->>'date') from jsonb_array_elements(
             case when jsonb_typeof(st.data->'sessions') = 'array' then st.data->'sessions' else '[]'::jsonb end) sn
         ) end,
         (select ar.status from public.register_access_requests ar
           where ar.register_id = r.id and ar.user_id = auth.uid()
           order by ar.created_at desc limit 1)
    from public.registers r
    left join public.specialties s on s.id = r.specialty_id
    left join public.deaneries   d on d.id = r.deanery_id
    left join public.register_members me on me.register_id = r.id and me.user_id = auth.uid()
    left join public.register_stores st on st.register_id = r.id
   where r.is_active
     and (me.user_id is not null
          or (r.specialty_id is not null and public.is_traineehq_member(auth.uid())))
   order by d.name nulls last, s.name nulls last, r.created_at desc;
$$;

drop function if exists public.register_archive();
create function public.register_archive()
returns table(id uuid, name text, slug text,
              deanery_name text, specialty_name text, organisation text, kind public.register_kind,
              archived_at timestamptz, purge_at timestamptz, trainee_count integer, session_count integer)
language plpgsql security definer set search_path = public as $$
begin
  perform public.purge_expired_registers();
  perform public.purge_unconsented_contacts();

  return query
    select r.id, r.name, r.slug, d.name, s.name, r.organisation, r.kind,
           r.archived_at,
           r.archived_at + make_interval(days => public.register_archive_days()),
           coalesce((public.register_blob_counts(st.data)->>'trainees')::int, 0),
           coalesce((public.register_blob_counts(st.data)->>'sessions')::int, 0)
      from public.registers r
      left join public.specialties s on s.id = r.specialty_id
      left join public.deaneries   d on d.id = r.deanery_id
      left join public.register_stores st on st.register_id = r.id
     where r.archived_at is not null
       and public.is_register_owner(auth.uid(), r.id)
     order by r.archived_at desc;
end;
$$;

-- ---------------------------------------------------- row-level security --
do $$
declare t text;
begin
  foreach t in array array['subscriptions', 'store_subscriptions', 'account_apps',
                           'register_invites', 'event_publications'] loop
    execute format('alter table public.%I enable row level security', t);
    execute format('alter table public.%I force row level security', t);
  end loop;
end $$;

drop policy if exists "read own apps" on public.account_apps;
create policy "read own apps" on public.account_apps
  for select to authenticated using (user_id = auth.uid());
drop policy if exists "read own subscription" on public.subscriptions;
create policy "read own subscription" on public.subscriptions
  for select to authenticated using (user_id = auth.uid());
drop policy if exists "read own store subscription" on public.store_subscriptions;
create policy "read own store subscription" on public.store_subscriptions
  for select to authenticated using (user_id = auth.uid());
drop policy if exists "owners read invitations" on public.register_invites;
create policy "owners read invitations" on public.register_invites
  for select to authenticated using (public.is_register_owner(auth.uid(), register_id));
drop policy if exists "owners withdraw invitations" on public.register_invites;
create policy "owners withdraw invitations" on public.register_invites
  for delete to authenticated
  using (public.is_register_owner(auth.uid(), register_id) and accepted_at is null);
-- event_publications: no policy. Reached only through security-definer
-- functions and the service role.

-- What only TraineeHQ accounts may read. Each was "any signed-in user", which
-- was the same thing while TraineeHQ made every account; with the app's open
-- sign-in it no longer is. The policies keep their names so that earlier
-- migrations which alter them by name still find them.
alter policy "registers readable by signed-in users" on public.registers
  using ((specialty_id is not null and public.is_traineehq_member(auth.uid()))
         or public.is_register_member(auth.uid(), id));

alter policy "announcements readable by signed-in users" on public.announcements
  using ((is_active and public.is_traineehq_member(auth.uid()))
         or public.is_admin_of_deanery(auth.uid(), deanery_id));

alter policy "schools readable by signed-in users" on public.schools
  using (public.is_traineehq_member(auth.uid()));

alter policy "deaneries readable by signed-in users" on public.deaneries
  using (is_active or public.is_traineehq_member(auth.uid()));

-- ----------------------------------------------------------------- grants --
revoke all on public.subscriptions, public.store_subscriptions, public.account_apps,
              public.register_invites, public.event_publications
  from public, anon, authenticated;
grant all on public.subscriptions, public.store_subscriptions, public.account_apps,
             public.register_invites, public.event_publications to service_role;
grant select on public.subscriptions, public.store_subscriptions, public.account_apps to authenticated;
grant select, delete on public.register_invites to authenticated;
grant update (organisation, certificate_design) on public.registers to authenticated;

-- New functions start with nobody able to call them, then get exactly what the
-- app's schema gave them.
do $$
declare f regprocedure;
begin
  foreach f in array array[
    'public.is_traineehq_member(uuid)',
    'public.can_edit_register(uuid, uuid)',
    'public.has_active_subscription(uuid)',
    'public.register_free_events_per_year()',
    'public.register_contact_retention_days()',
    'public.register_max_bytes()',
    'public.register_day_count(jsonb)',
    'public.event_allowance(uuid)',
    'public.my_plan()',
    'public.register_is_entitled(uuid)',
    'public.assert_register_writable(uuid)',
    'public.join_app(text)',
    'public.invite_to_register(uuid, text, public.register_role)',
    'public.register_invite_preview(text)',
    'public.accept_register_invite(text)',
    'public.claim_register_invites()',
    'public.register_claim_event_publication(uuid, uuid)',
    'public.register_mailing_list(uuid)',
    'public.registers_solely_owned_by(uuid)',
    'public.purge_unconsented_contacts()',
    'public.create_register(text, public.register_kind, text)',
    'public.register_public_session(uuid)',
    'public.register_directory()',
    'public.register_archive()'
  ]::regprocedure[] loop
    execute format('revoke all on function %s from public, anon, authenticated', f);
    execute format('grant execute on function %s to service_role', f);
  end loop;
end $$;

grant execute on function
  public.is_traineehq_member(uuid),   -- read by row-level policies, as is_admin() is
  public.can_edit_register(uuid, uuid),
  public.has_active_subscription(uuid),
  public.register_free_events_per_year(),
  public.register_contact_retention_days(),
  public.my_plan(),
  public.register_is_entitled(uuid),
  public.join_app(text),
  public.invite_to_register(uuid, text, public.register_role),
  public.register_invite_preview(text),
  public.accept_register_invite(text),
  public.claim_register_invites(),
  public.register_mailing_list(uuid),
  public.create_register(text, public.register_kind, text),
  public.register_directory(),
  public.register_archive()
to authenticated;

grant execute on function public.register_public_session(uuid) to anon, authenticated;

-- The app's daily clear-out of unconsented delegate addresses, where pg_cron is
-- on. It touches published app EVENTS only, never a TraineeHQ register.
do $$ begin
  if exists (select 1 from pg_extension where extname = 'pg_cron') then
    perform cron.schedule('register-daily-purge', '17 3 * * *',
      'select public.purge_unconsented_contacts(); select public.purge_expired_registers();');
  end if;
end $$;

commit;
