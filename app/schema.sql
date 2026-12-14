-- =====================================================================
-- FORGED HYBRID PERFORMANCE — Supabase database schema (v1)
-- Paste into Supabase Dashboard > SQL Editor and run once on a new project.
-- Covers: roles, client profiles, packages & payments, enquiries,
-- exercise library, programmes, workout logging, nutrition, progress,
-- check-ins, messaging, announcements, testimonials, storage rules.
-- Every table has row-level security (RLS). Clients only ever see their own
-- rows; coaches see their own clients; admins see everything.
-- =====================================================================

create extension if not exists pgcrypto;

-- ---------- Enums ----------------------------------------------------
create type public.app_role        as enum ('client', 'coach', 'admin');
create type public.client_status   as enum ('applicant', 'active', 'paused', 'archived');
create type public.exercise_cat    as enum ('chest','back','shoulders','arms','legs','core','full_body',
                                            'conditioning','cardio','mobility','functional','hybrid');
create type public.difficulty      as enum ('beginner','intermediate','advanced');
create type public.programme_status as enum ('draft','active','completed','archived');
create type public.sub_status      as enum ('pending','active','past_due','cancelled','expired');
create type public.pay_method      as enum ('payfast','snapscan','eft','cash','other');
create type public.pay_status      as enum ('pending','paid','failed','refunded');
create type public.enquiry_status  as enum ('new','contacted','converted','declined');

-- ---------- Profiles (one per login) ----------------------------------
create table public.profiles (
  id          uuid primary key references auth.users(id) on delete cascade,
  role        public.app_role not null default 'client',
  full_name   text not null default '',
  email       text,
  phone       text,
  avatar_path text,
  created_at  timestamptz not null default now()
);

-- Helper functions (security definer so policies don't recurse) --------
create or replace function public.my_role() returns public.app_role
language sql stable security definer set search_path = public as $$
  select role from public.profiles where id = auth.uid()
$$;

create or replace function public.is_admin() returns boolean
language sql stable security definer set search_path = public as $$
  select coalesce((select role = 'admin' from public.profiles where id = auth.uid()), false)
$$;

create or replace function public.is_staff() returns boolean
language sql stable security definer set search_path = public as $$
  select coalesce((select role in ('coach','admin') from public.profiles where id = auth.uid()), false)
$$;

-- Auto-create a profile row when someone signs up. New users are always clients.
create or replace function public.handle_new_user() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  -- Richard's email gets the coach (admin) account; everyone else is a client.
  -- Safe because Supabase only lets an account sign in after its email is confirmed.
  insert into public.profiles (id, email, full_name, role)
  values (new.id, new.email, coalesce(new.raw_user_meta_data->>'full_name', ''),
          case when lower(new.email) = 'rich@forgedhybridperformance.com'
                and not exists (select 1 from public.profiles where role in ('coach','admin'))
               then 'admin'::public.app_role else 'client'::public.app_role end);
  return new;
end $$;

create trigger on_auth_user_created
  after insert on auth.users for each row execute function public.handle_new_user();

-- Nobody can promote themselves: only admins may change a role.
-- Runs as the caller (security invoker), so the SQL editor / service role can set the first admin.
create or replace function public.guard_role_change() returns trigger
language plpgsql set search_path = public as $$
begin
  if new.role is distinct from old.role
     and current_user in ('authenticated','anon') and not public.is_admin() then
    raise exception 'Only an admin can change roles';
  end if;
  return new;
end $$;

create trigger profiles_guard_role
  before update on public.profiles for each row execute function public.guard_role_change();

-- ---------- Client details (fitness profile) -------------------------
create table public.clients (
  id                   uuid primary key references public.profiles(id) on delete cascade,
  coach_id             uuid references public.profiles(id) on delete set null,
  status               public.client_status not null default 'applicant',
  date_of_birth        date,
  height_cm            numeric(5,1),
  start_weight_kg      numeric(5,1),
  experience           text,
  goals                text,
  availability         text,
  equipment            text[] not null default '{}',
  limitations          text,          -- injuries / health considerations (special personal info under POPIA)
  start_measurements   jsonb not null default '{}',
  popia_consent_at     timestamptz,   -- when the client consented to processing
  health_consent_at    timestamptz,   -- separate consent for health information
  access_active        boolean not null default false,  -- coach switches on after payment
  access_until         date,                            -- optional end date for access
  created_at           timestamptz not null default now()
);

create or replace function public.coaches_client(cid uuid) returns boolean
language sql stable security definer set search_path = public as $$
  select public.is_admin()
      or exists (select 1 from public.clients c where c.id = cid and c.coach_id = auth.uid())
$$;

-- Can the current user see this client's data? (the client, their coach, or an admin)
create or replace function public.can_see_client(cid uuid) returns boolean
language sql stable security definer set search_path = public as $$
  select auth.uid() = cid or public.coaches_client(cid)
$$;

-- Clients may edit their own profile, but not who coaches them or their status.
create or replace function public.guard_client_fields() returns trigger
language plpgsql set search_path = public as $$
begin
  if current_user in ('authenticated','anon') and not public.is_staff() and (new.coach_id is distinct from old.coach_id
                                or new.status is distinct from old.status
                                or new.access_active is distinct from old.access_active
                                or new.access_until is distinct from old.access_until) then
    raise exception 'Only staff can change coach, status or access';
  end if;
  return new;
end $$;

create trigger clients_guard
  before update on public.clients for each row execute function public.guard_client_fields();

create or replace function public.guard_client_insert() returns trigger
language plpgsql set search_path = public as $$
begin
  if current_user in ('authenticated','anon') and not public.is_staff() then
    new.access_active := false; new.access_until := null; new.status := 'applicant'; new.coach_id := null;
  end if;
  return new;
end $$;

create trigger clients_guard_insert
  before insert on public.clients for each row execute function public.guard_client_insert();

-- Does the signed-in client currently have app access?
create or replace function public.has_access() returns boolean
language sql stable security definer set search_path = public as $$
  select exists (select 1 from public.clients c where c.id = auth.uid() and c.access_active
                 and (c.access_until is null or c.access_until >= current_date))
$$;

-- ---------- Packages, subscriptions, payments ------------------------
create table public.packages (
  id             uuid primary key default gen_random_uuid(),
  name           text not null,
  slug           text unique not null,
  description    text not null default '',
  price_cents    integer not null check (price_cents >= 0),   -- ZAR cents
  billing_period text not null default 'monthly' check (billing_period in ('once','weekly','monthly','quarterly')),
  duration_weeks integer,
  included       text[] not null default '{}',
  client_limit   integer,
  is_active      boolean not null default true,
  sort_order     integer not null default 0,
  created_at     timestamptz not null default now()
);

create table public.subscriptions (
  id                uuid primary key default gen_random_uuid(),
  client_id         uuid not null references public.clients(id) on delete cascade,
  package_id        uuid not null references public.packages(id),
  status            public.sub_status not null default 'pending',
  starts_on         date,
  ends_on           date,
  next_billing_on   date,
  payfast_token     text,              -- recurring-billing token from PayFast (never card numbers)
  created_at        timestamptz not null default now()
);

create table public.payments (
  id               uuid primary key default gen_random_uuid(),
  client_id        uuid not null references public.clients(id) on delete cascade,
  subscription_id  uuid references public.subscriptions(id) on delete set null,
  amount_cents     integer not null check (amount_cents >= 0),
  method           public.pay_method not null,
  status           public.pay_status not null default 'pending',
  reference        text,               -- PayFast pf_payment_id or EFT reference
  paid_at          timestamptz,
  recorded_by      uuid references public.profiles(id),
  notes            text,
  created_at       timestamptz not null default now()
);

-- ---------- Enquiries / coaching applications (public form) ----------
create table public.enquiries (
  id          uuid primary key default gen_random_uuid(),
  full_name   text not null check (length(full_name) between 2 and 120),
  email       text not null check (email ~* '^[^@\s]+@[^@\s]+\.[^@\s]+$'),
  phone       text,
  goal        text,
  package_interest text,
  message     text check (length(message) <= 4000),
  popia_consent boolean not null check (popia_consent),
  status      public.enquiry_status not null default 'new',
  created_at  timestamptz not null default now()
);

-- ---------- Exercise library -----------------------------------------
create table public.exercises (
  id            uuid primary key default gen_random_uuid(),
  name          text not null,
  category      public.exercise_cat not null,
  muscle_groups text[] not null default '{}',
  equipment     text[] not null default '{}',
  instructions  text not null default '',
  default_sets  integer,
  default_reps  text,                   -- "8-12", "30s", "AMRAP"
  video_url     text,                   -- YouTube/Vimeo link (unlisted is fine)
  image_path    text,
  difficulty    public.difficulty not null default 'beginner',
  created_by    uuid references public.profiles(id),
  created_at    timestamptz not null default now(),
  unique (name)
);

-- ---------- Programmes ------------------------------------------------
create table public.programmes (
  id           uuid primary key default gen_random_uuid(),
  coach_id     uuid not null references public.profiles(id),
  client_id    uuid references public.clients(id) on delete cascade,  -- null = reusable template
  name         text not null,
  goal         text,
  is_template  boolean not null default false,
  status       public.programme_status not null default 'draft',
  starts_on    date,
  weeks        integer not null default 4 check (weeks between 1 and 52),
  notes        text,
  created_at   timestamptz not null default now(),
  check (is_template or client_id is not null)
);

create table public.workouts (
  id            uuid primary key default gen_random_uuid(),
  programme_id  uuid not null references public.programmes(id) on delete cascade,
  week          integer not null check (week >= 1),
  day           integer not null check (day between 1 and 7),
  title         text not null,
  notes         text,
  unique (programme_id, week, day)
);

create table public.workout_exercises (
  id               uuid primary key default gen_random_uuid(),
  workout_id       uuid not null references public.workouts(id) on delete cascade,
  exercise_id      uuid not null references public.exercises(id),
  position         integer not null,
  sets             integer,
  reps             text,
  load             text,                 -- "60 kg", "RPE 8", "bodyweight"
  rest_seconds     integer,
  intensity        text,
  tempo            text,
  progression_note text,
  substitute_id    uuid references public.exercises(id)
);

-- Workout logging -----------------------------------------------------
create table public.workout_logs (
  id            uuid primary key default gen_random_uuid(),
  client_id     uuid not null references public.clients(id) on delete cascade,
  workout_id    uuid references public.workouts(id) on delete set null,
  title         text,
  completed_at  timestamptz not null default now(),
  duration_min  integer,
  session_rpe   integer check (session_rpe between 1 and 10),
  notes         text
);

create table public.set_logs (
  id               uuid primary key default gen_random_uuid(),
  workout_log_id   uuid not null references public.workout_logs(id) on delete cascade,
  exercise_id      uuid not null references public.exercises(id),
  set_number       integer not null,
  reps             integer,
  load_kg          numeric(6,2),
  seconds          integer,
  distance_m       numeric(8,1)
);

-- ---------- Nutrition --------------------------------------------------
create table public.nutrition_plans (
  id          uuid primary key default gen_random_uuid(),
  client_id   uuid not null references public.clients(id) on delete cascade,
  coach_id    uuid references public.profiles(id),
  calories    integer,
  protein_g   integer,
  carbs_g     integer,
  fat_g       integer,
  water_ml    integer,
  guidance    text,          -- general coaching guidance, not medical or dietetic treatment
  meal_plan   jsonb not null default '[]',
  meal_plan_text text,
  is_active   boolean not null default true,
  created_at  timestamptz not null default now()
);

create table public.nutrition_logs (
  id          uuid primary key default gen_random_uuid(),
  client_id   uuid not null references public.clients(id) on delete cascade,
  log_date    date not null default current_date,
  calories    integer,
  protein_g   integer,
  carbs_g     integer,
  fat_g       integer,
  water_ml    integer,
  notes       text,
  unique (client_id, log_date)
);

-- ---------- Progress -----------------------------------------------------
create table public.body_metrics (
  id            uuid primary key default gen_random_uuid(),
  client_id     uuid not null references public.clients(id) on delete cascade,
  measured_on   date not null default current_date,
  weight_kg     numeric(5,1),
  measurements  jsonb not null default '{}',   -- {"waist_cm":82,"chest_cm":101,...}
  unique (client_id, measured_on)
);

create table public.progress_photos (
  id            uuid primary key default gen_random_uuid(),
  client_id     uuid not null references public.clients(id) on delete cascade,
  taken_on      date not null default current_date,
  pose          text check (pose in ('front','side','back','other')),
  storage_path  text not null,                 -- progress-photos/{client_id}/...
  created_at    timestamptz not null default now()
);

create table public.milestones (
  id          uuid primary key default gen_random_uuid(),
  client_id   uuid not null references public.clients(id) on delete cascade,
  title       text not null,
  achieved_on date not null default current_date,
  kind        text not null default 'custom',   -- 'pr','streak','weight','custom'
  created_at  timestamptz not null default now()
);

-- ---------- Weekly check-ins -------------------------------------------
create table public.check_ins (
  id                     uuid primary key default gen_random_uuid(),
  client_id              uuid not null references public.clients(id) on delete cascade,
  week_of                date not null,
  weight_kg              numeric(5,1),
  energy                 integer check (energy between 1 and 10),
  training_consistency   integer check (training_consistency between 1 and 10),
  nutrition_consistency  integer check (nutrition_consistency between 1 and 10),
  challenges             text,
  questions              text,
  feedback               text,
  photo_paths            text[] not null default '{}',
  coach_response         text,
  reviewed_at            timestamptz,
  reviewed_by            uuid references public.profiles(id),
  created_at             timestamptz not null default now(),
  unique (client_id, week_of)
);

-- Clients submit check-ins; only staff can write the review fields.
create or replace function public.guard_checkin_review() returns trigger
language plpgsql set search_path = public as $$
begin
  if current_user in ('authenticated','anon') and not public.is_staff() and (
       new.coach_response is distinct from old.coach_response
    or new.reviewed_at   is distinct from old.reviewed_at
    or new.reviewed_by   is distinct from old.reviewed_by) then
    raise exception 'Only staff can review check-ins';
  end if;
  return new;
end $$;

create trigger check_ins_guard
  before update on public.check_ins for each row execute function public.guard_checkin_review();

-- ---------- Communication ------------------------------------------------
create table public.messages (
  id          uuid primary key default gen_random_uuid(),
  client_id   uuid not null references public.clients(id) on delete cascade,  -- the thread
  sender_id   uuid not null references public.profiles(id),
  body        text not null check (length(body) between 1 and 4000),
  read_at     timestamptz,
  created_at  timestamptz not null default now()
);

create table public.announcements (
  id          uuid primary key default gen_random_uuid(),
  author_id   uuid not null references public.profiles(id),
  title       text not null,
  body        text not null,
  published   boolean not null default true,
  created_at  timestamptz not null default now()
);

-- ---------- Testimonials (only real, consented ones are ever public) ----
create table public.testimonials (
  id          uuid primary key default gen_random_uuid(),
  client_id   uuid references public.clients(id) on delete set null,
  display_name text not null,
  quote       text not null,
  result      text,
  photo_path  text,
  consent_at  timestamptz,           -- written consent to publish
  published   boolean not null default false,
  created_at  timestamptz not null default now(),
  check (not published or consent_at is not null)
);

-- ---------- Session booking -------------------------------------------------
create type public.booking_status as enum ('pending_payment','confirmed','cancelled','completed');

create table public.session_slots (
  id            uuid primary key default gen_random_uuid(),
  coach_id      uuid not null references public.profiles(id),
  title         text not null,
  starts_at     timestamptz not null,
  duration_min  integer not null default 60 check (duration_min between 10 and 480),
  location      text,
  price_cents   integer not null default 0 check (price_cents >= 0),
  capacity      integer not null default 1 check (capacity between 1 and 100),
  booked_count  integer not null default 0,   -- maintained by trigger; hides who booked
  notes         text,
  is_open       boolean not null default true,
  created_at    timestamptz not null default now()
);

create table public.bookings (
  id          uuid primary key default gen_random_uuid(),
  slot_id     uuid not null references public.session_slots(id) on delete cascade,
  client_id   uuid not null references public.clients(id) on delete cascade,
  status      public.booking_status not null default 'pending_payment',
  reference   text not null,
  payment_id  uuid references public.payments(id) on delete set null,
  created_at  timestamptz not null default now(),
  unique (slot_id, client_id)
);

-- Keep booked_count right and stop overbooking.
create or replace function public.bookings_capacity() returns trigger
language plpgsql security definer set search_path = public as $$
declare cap int; taken int;
begin
  if tg_op in ('INSERT','UPDATE') and new.status <> 'cancelled' then
    select capacity into cap from public.session_slots where id = new.slot_id for update;
    select count(*) into taken from public.bookings
      where slot_id = new.slot_id and status <> 'cancelled' and id <> new.id;
    if taken >= cap then raise exception 'This session is full'; end if;
  end if;
  return new;
end $$;

create or replace function public.bookings_recount() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  update public.session_slots s set booked_count =
    (select count(*) from public.bookings b where b.slot_id = s.id and b.status <> 'cancelled')
  where s.id in (coalesce(new.slot_id, old.slot_id), coalesce(old.slot_id, new.slot_id));
  return null;
end $$;

-- Clients may only create pending bookings and only cancel them.
create or replace function public.guard_booking() returns trigger
language plpgsql set search_path = public as $$
begin
  if current_user in ('authenticated','anon') and not public.is_staff() then
    if tg_op = 'INSERT' and new.status <> 'pending_payment' then
      raise exception 'New bookings start as pending payment';
    end if;
    if tg_op = 'UPDATE' and (new.status <> 'cancelled' or old.status <> 'pending_payment'
        or new.slot_id <> old.slot_id or new.client_id <> old.client_id
        or new.payment_id is distinct from old.payment_id or new.reference <> old.reference) then
      raise exception 'You can only cancel a booking that is awaiting payment';
    end if;
  end if;
  return new;
end $$;

create trigger bookings_guard before insert or update on public.bookings
  for each row execute function public.guard_booking();
create trigger bookings_cap before insert or update on public.bookings
  for each row execute function public.bookings_capacity();
create trigger bookings_count after insert or update or delete on public.bookings
  for each row execute function public.bookings_recount();

-- ---------- Business settings (e.g. EFT payment instructions) -----------------
create table public.settings (
  id     uuid primary key default gen_random_uuid(),
  key    text unique not null,
  value  text not null default ''
);

-- ---------- Indexes --------------------------------------------------------
create index on public.clients (coach_id);
create index on public.programmes (client_id);
create index on public.workouts (programme_id);
create index on public.workout_exercises (workout_id);
create index on public.workout_logs (client_id, completed_at desc);
create index on public.set_logs (workout_log_id);
create index on public.set_logs (exercise_id);
create index on public.body_metrics (client_id, measured_on);
create index on public.check_ins (client_id, week_of desc);
create index on public.messages (client_id, created_at);
create index on public.payments (client_id);
create index on public.session_slots (starts_at);
create index on public.bookings (client_id);
create index on public.bookings (slot_id);

-- ---------- Derived views (analytics) -------------------------------------
-- Best set per client per exercise, with estimated 1-rep max (Epley).
create view public.personal_records with (security_invoker = true) as
select distinct on (wl.client_id, s.exercise_id)
  wl.client_id, s.exercise_id, s.load_kg, s.reps,
  round(s.load_kg * (1 + coalesce(s.reps,1) / 30.0), 1) as est_1rm_kg,
  wl.completed_at
from public.set_logs s
join public.workout_logs wl on wl.id = s.workout_log_id
where s.load_kg is not null
order by wl.client_id, s.exercise_id, s.load_kg * (1 + coalesce(s.reps,1) / 30.0) desc, wl.completed_at;

-- Workouts completed per ISO week (consistency).
create view public.weekly_consistency with (security_invoker = true) as
select client_id, date_trunc('week', completed_at)::date as week_of, count(*) as sessions
from public.workout_logs
group by client_id, date_trunc('week', completed_at);

-- =====================================================================
-- ROW-LEVEL SECURITY
-- =====================================================================
alter table public.profiles          enable row level security;
alter table public.clients           enable row level security;
alter table public.packages          enable row level security;
alter table public.subscriptions     enable row level security;
alter table public.payments          enable row level security;
alter table public.enquiries         enable row level security;
alter table public.exercises         enable row level security;
alter table public.programmes        enable row level security;
alter table public.workouts          enable row level security;
alter table public.workout_exercises enable row level security;
alter table public.workout_logs      enable row level security;
alter table public.set_logs          enable row level security;
alter table public.nutrition_plans   enable row level security;
alter table public.nutrition_logs    enable row level security;
alter table public.body_metrics      enable row level security;
alter table public.progress_photos   enable row level security;
alter table public.milestones        enable row level security;
alter table public.check_ins         enable row level security;
alter table public.messages          enable row level security;
alter table public.announcements     enable row level security;
alter table public.testimonials      enable row level security;
alter table public.session_slots     enable row level security;
alter table public.bookings          enable row level security;
alter table public.settings          enable row level security;

-- profiles
create policy "see own or coached profile" on public.profiles for select to authenticated
  using (id = auth.uid() or public.coaches_client(id) or public.is_admin()
         or (public.is_staff() and role in ('coach','admin')));
create policy "update own profile" on public.profiles for update to authenticated
  using (id = auth.uid() or public.is_admin()) with check (id = auth.uid() or public.is_admin());

-- clients
create policy "client reads own, coach reads theirs" on public.clients for select to authenticated
  using (public.can_see_client(id));
create policy "client creates own record" on public.clients for insert to authenticated
  with check (id = auth.uid() or public.is_staff());
create policy "client or coach updates" on public.clients for update to authenticated
  using (public.can_see_client(id)) with check (public.can_see_client(id));
create policy "admin deletes clients" on public.clients for delete to authenticated
  using (public.is_admin());

-- packages: public can read active packages; staff manage
create policy "anyone reads active packages" on public.packages for select to anon, authenticated
  using (is_active or public.is_staff());
create policy "staff manage packages" on public.packages for all to authenticated
  using (public.is_staff()) with check (public.is_staff());

-- subscriptions & payments: client reads own; staff manage
create policy "read own subscriptions" on public.subscriptions for select to authenticated
  using (public.can_see_client(client_id));
create policy "staff manage subscriptions" on public.subscriptions for all to authenticated
  using (public.coaches_client(client_id)) with check (public.coaches_client(client_id));

create policy "read own payments" on public.payments for select to authenticated
  using (public.can_see_client(client_id));
create policy "staff manage payments" on public.payments for all to authenticated
  using (public.coaches_client(client_id)) with check (public.coaches_client(client_id));

-- enquiries: anyone may submit; only staff read/manage
create policy "public submits enquiry" on public.enquiries for insert to anon, authenticated
  with check (status = 'new');
create policy "staff read enquiries" on public.enquiries for select to authenticated
  using (public.is_staff());
create policy "staff update enquiries" on public.enquiries for update to authenticated
  using (public.is_staff()) with check (public.is_staff());
create policy "admin deletes enquiries" on public.enquiries for delete to authenticated
  using (public.is_admin());

-- exercises: all signed-in users read; staff manage
create policy "signed-in read exercises" on public.exercises for select to authenticated using (true);
create policy "staff manage exercises" on public.exercises for all to authenticated
  using (public.is_staff()) with check (public.is_staff());

-- programmes: client reads own active ones; coach manages own; admin all
create policy "read programmes" on public.programmes for select to authenticated
  using ( (client_id = auth.uid() and status in ('active','completed') and public.has_access())
          or coach_id = auth.uid() or public.is_admin()
          or (is_template and public.is_staff()) );
create policy "coach manages programmes" on public.programmes for all to authenticated
  using (public.is_staff() and (coach_id = auth.uid() or public.is_admin()))
  with check (public.is_staff() and (coach_id = auth.uid() or public.is_admin())
              and (client_id is null or public.coaches_client(client_id)));

create or replace function public.can_see_programme(pid uuid) returns boolean
language sql stable security definer set search_path = public as $$
  select exists (
    select 1 from public.programmes p where p.id = pid and (
      (p.client_id = auth.uid() and p.status in ('active','completed') and public.has_access())
      or p.coach_id = auth.uid() or public.is_admin()
      or (p.is_template and public.is_staff())))
$$;
create or replace function public.can_edit_programme(pid uuid) returns boolean
language sql stable security definer set search_path = public as $$
  select exists (
    select 1 from public.programmes p where p.id = pid
      and public.is_staff() and (p.coach_id = auth.uid() or public.is_admin()))
$$;

create policy "read workouts" on public.workouts for select to authenticated
  using (public.can_see_programme(programme_id));
create policy "edit workouts" on public.workouts for all to authenticated
  using (public.can_edit_programme(programme_id)) with check (public.can_edit_programme(programme_id));

create policy "read workout exercises" on public.workout_exercises for select to authenticated
  using (exists (select 1 from public.workouts w where w.id = workout_id and public.can_see_programme(w.programme_id)));
create policy "edit workout exercises" on public.workout_exercises for all to authenticated
  using (exists (select 1 from public.workouts w where w.id = workout_id and public.can_edit_programme(w.programme_id)))
  with check (exists (select 1 from public.workouts w where w.id = workout_id and public.can_edit_programme(w.programme_id)));

-- Generic "client-owned data" pattern: the client writes their own rows,
-- their coach (and admin) can read and help correct them.
create policy "own workout logs" on public.workout_logs for all to authenticated
  using (public.can_see_client(client_id)) with check (public.can_see_client(client_id));

create policy "own set logs" on public.set_logs for all to authenticated
  using (exists (select 1 from public.workout_logs l where l.id = workout_log_id and public.can_see_client(l.client_id)))
  with check (exists (select 1 from public.workout_logs l where l.id = workout_log_id and public.can_see_client(l.client_id)));

create policy "read nutrition plan" on public.nutrition_plans for select to authenticated
  using (public.coaches_client(client_id) or (client_id = auth.uid() and public.has_access()));
create policy "coach manages nutrition plan" on public.nutrition_plans for all to authenticated
  using (public.coaches_client(client_id)) with check (public.coaches_client(client_id));

create policy "own nutrition logs"   on public.nutrition_logs  for all to authenticated
  using (public.can_see_client(client_id)) with check (public.can_see_client(client_id));
create policy "own body metrics"     on public.body_metrics    for all to authenticated
  using (public.can_see_client(client_id)) with check (public.can_see_client(client_id));
create policy "own progress photos"  on public.progress_photos for all to authenticated
  using (public.can_see_client(client_id)) with check (public.can_see_client(client_id));
create policy "own milestones"       on public.milestones      for all to authenticated
  using (public.can_see_client(client_id)) with check (public.can_see_client(client_id));

create policy "check-ins" on public.check_ins for all to authenticated
  using (public.can_see_client(client_id)) with check (public.can_see_client(client_id));

-- messages: only the client and their coach/admin; you can only send as yourself
create policy "read thread" on public.messages for select to authenticated
  using (public.can_see_client(client_id));
create policy "send message" on public.messages for insert to authenticated
  with check (sender_id = auth.uid() and public.can_see_client(client_id));
create policy "mark read" on public.messages for update to authenticated
  using (public.can_see_client(client_id)) with check (public.can_see_client(client_id));

-- announcements: all signed-in users read published; staff manage
create policy "read announcements" on public.announcements for select to authenticated
  using (published or public.is_staff());
create policy "staff manage announcements" on public.announcements for all to authenticated
  using (public.is_staff()) with check (public.is_staff() and author_id = auth.uid());

-- testimonials: public sees published (consented) only; staff manage
create policy "public reads published testimonials" on public.testimonials for select to anon, authenticated
  using (published or public.is_staff());
create policy "staff manage testimonials" on public.testimonials for all to authenticated
  using (public.is_staff()) with check (public.is_staff());

-- session slots: signed-in users see open slots; staff manage their own
create policy "read open slots" on public.session_slots for select to authenticated
  using (is_open or public.is_staff());
create policy "staff manage slots" on public.session_slots for all to authenticated
  using (public.is_staff() and (coach_id = auth.uid() or public.is_admin()))
  with check (public.is_staff() and (coach_id = auth.uid() or public.is_admin()));

-- bookings: a client sees and creates only their own; their coach manages them
create policy "read own bookings" on public.bookings for select to authenticated
  using (public.can_see_client(client_id));
create policy "client books" on public.bookings for insert to authenticated
  with check ((client_id = auth.uid() and exists (select 1 from public.session_slots s where s.id = slot_id and s.is_open))
              or public.coaches_client(client_id));
create policy "client cancels, coach manages" on public.bookings for update to authenticated
  using (public.can_see_client(client_id)) with check (public.can_see_client(client_id));
create policy "coach deletes bookings" on public.bookings for delete to authenticated
  using (public.coaches_client(client_id));

-- settings: everyone signed in can read (payment instructions); staff edit
create policy "read settings" on public.settings for select to authenticated using (true);
create policy "staff manage settings" on public.settings for all to authenticated
  using (public.is_staff()) with check (public.is_staff());

-- =====================================================================
-- GRANTS — required for Data API access on Supabase projects created
-- after 30 May 2026. RLS above still decides which rows are visible.
-- =====================================================================
grant usage on schema public to anon, authenticated;
grant select on public.packages, public.testimonials to anon;
grant insert on public.enquiries to anon;
grant select, insert, update, delete on all tables in schema public to authenticated;
grant usage, select on all sequences in schema public to authenticated;
grant execute on all functions in schema public to authenticated;
revoke execute on function public.handle_new_user() from authenticated, anon, public;

-- =====================================================================
-- STORAGE — private buckets. Files live under {client_id}/filename.
-- =====================================================================
insert into storage.buckets (id, name, public)
values ('progress-photos', 'progress-photos', false),
       ('avatars', 'avatars', false),
       ('exercise-media', 'exercise-media', true)
on conflict (id) do nothing;

create policy "client photos: owner or coach reads" on storage.objects for select to authenticated
  using (bucket_id in ('progress-photos','avatars')
         and public.can_see_client(((storage.foldername(name))[1])::uuid));
create policy "client photos: owner uploads" on storage.objects for insert to authenticated
  with check (bucket_id in ('progress-photos','avatars')
              and ((storage.foldername(name))[1])::uuid = auth.uid());
create policy "client photos: owner or coach deletes" on storage.objects for delete to authenticated
  using (bucket_id in ('progress-photos','avatars')
         and public.can_see_client(((storage.foldername(name))[1])::uuid));
create policy "exercise media: staff upload" on storage.objects for insert to authenticated
  with check (bucket_id = 'exercise-media' and public.is_staff());
create policy "exercise media: staff delete" on storage.objects for delete to authenticated
  using (bucket_id = 'exercise-media' and public.is_staff());

-- =====================================================================
-- FORGED update 2: proof of payment uploads
-- Safe to run more than once.
-- =====================================================================
alter table public.bookings add column if not exists proof_path text;
alter table public.bookings add column if not exists proof_uploaded_at timestamptz;

-- Clients may cancel a booking awaiting payment, or attach a payment slip to it.
-- Nothing else about a booking can be changed by a client.
create or replace function public.guard_booking() returns trigger
language plpgsql set search_path = public as $$
begin
  if current_user in ('authenticated','anon') and not public.is_staff() then
    if tg_op = 'INSERT' and (new.status <> 'pending_payment' or new.proof_path is not null) then
      raise exception 'New bookings start as pending payment';
    end if;
    if tg_op = 'UPDATE' and (old.status <> 'pending_payment'
        or new.status not in ('pending_payment','cancelled')
        or new.slot_id <> old.slot_id or new.client_id <> old.client_id
        or new.payment_id is distinct from old.payment_id or new.reference <> old.reference
        or (new.proof_path is distinct from old.proof_path
            and (new.proof_path is null or split_part(new.proof_path, '/', 1) <> auth.uid()::text))) then
      raise exception 'You can only cancel a booking awaiting payment or attach your payment slip';
    end if;
  end if;
  return new;
end $$;

-- Private bucket: 5 MB per file, images and PDFs only.
insert into storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
values ('payment-proofs', 'payment-proofs', false, 5242880,
        array['image/jpeg','image/png','image/heic','image/heif','image/webp','application/pdf'])
on conflict (id) do update set public = false, file_size_limit = excluded.file_size_limit,
  allowed_mime_types = excluded.allowed_mime_types;

drop policy if exists "payment proofs: owner or coach reads" on storage.objects;
drop policy if exists "payment proofs: owner uploads" on storage.objects;
drop policy if exists "payment proofs: coach deletes" on storage.objects;
create policy "payment proofs: owner or coach reads" on storage.objects for select to authenticated
  using (bucket_id = 'payment-proofs' and public.can_see_client(((storage.foldername(name))[1])::uuid));
create policy "payment proofs: owner uploads" on storage.objects for insert to authenticated
  with check (bucket_id = 'payment-proofs' and ((storage.foldername(name))[1])::uuid = auth.uid());
create policy "payment proofs: coach deletes" on storage.objects for delete to authenticated
  using (bucket_id = 'payment-proofs' and public.is_staff());

-- =====================================================================
-- FORGED update 3: Team & school mode
-- Squads, team sessions, attendance and fitness testing.
-- Coach-managed rosters: players do not need accounts, which keeps
-- school athletes' (often under-18) data minimal under POPIA.
-- Only the coach (staff) can see or change any of it.
-- Safe to run more than once.
-- =====================================================================
create table if not exists public.teams (
  id          uuid primary key default gen_random_uuid(),
  name        text not null check (length(name) between 1 and 80),
  sport       text check (length(sport) <= 40),
  notes       text check (length(notes) <= 2000),
  archived    boolean not null default false,
  created_by  uuid default auth.uid() references public.profiles(id) on delete set null,
  created_at  timestamptz not null default now()
);
create table if not exists public.team_members (
  id               uuid primary key default gen_random_uuid(),
  team_id          uuid not null references public.teams(id) on delete cascade,
  full_name        text not null check (length(full_name) between 1 and 80),
  position         text check (length(position) <= 40),
  squad_number     int check (squad_number between 0 and 999),
  consent_on_file  boolean not null default false,
  notes            text check (length(notes) <= 2000),
  active           boolean not null default true,
  created_at       timestamptz not null default now()
);
create table if not exists public.team_sessions (
  id          uuid primary key default gen_random_uuid(),
  team_id     uuid not null references public.teams(id) on delete cascade,
  held_on     date not null default current_date,
  title       text not null check (length(title) between 1 and 80),
  plan        text check (length(plan) <= 5000),
  created_at  timestamptz not null default now()
);
create table if not exists public.team_attendance (
  id          uuid primary key default gen_random_uuid(),
  session_id  uuid not null references public.team_sessions(id) on delete cascade,
  member_id   uuid not null references public.team_members(id) on delete cascade,
  status      text not null check (status in ('present','absent','injured','excused')),
  created_at  timestamptz not null default now(),
  unique (session_id, member_id)
);
create table if not exists public.fitness_results (
  id          uuid primary key default gen_random_uuid(),
  team_id     uuid not null references public.teams(id) on delete cascade,
  member_id   uuid not null references public.team_members(id) on delete cascade,
  test_key    text not null check (test_key ~ '^[a-z0-9_]{1,40}$'),
  value       numeric not null check (value >= 0 and value < 100000),
  tested_on   date not null default current_date,
  created_at  timestamptz not null default now()
);
create index if not exists team_members_team_idx on public.team_members (team_id);
create index if not exists team_sessions_team_idx on public.team_sessions (team_id, held_on desc);
create index if not exists team_attendance_session_idx on public.team_attendance (session_id);
create index if not exists fitness_results_team_idx on public.fitness_results (team_id, test_key);
create index if not exists fitness_results_member_idx on public.fitness_results (member_id);

do $$
declare t text;
begin
  foreach t in array array['teams','team_members','team_sessions','team_attendance','fitness_results'] loop
    execute format('alter table public.%I enable row level security', t);
    execute format('drop policy if exists "coach only" on public.%I', t);
    execute format('create policy "coach only" on public.%I for all to authenticated using (public.is_staff()) with check (public.is_staff())', t);
    execute format('grant select, insert, update, delete on public.%I to authenticated', t);
    execute format('revoke all on public.%I from anon', t);
  end loop;
end $$;
