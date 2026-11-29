-- =============================================================
-- Kaaryab database setup (version 2)
-- 1. Change the email on the LAST line to YOUR email.
-- 2. In Supabase: SQL Editor > New query > paste all of this > Run.
-- Safe to run more than once.
-- =============================================================

-- Who can use the team view
create table if not exists public.admins (
  email text primary key
);

create or replace function public.is_admin()
returns boolean
language sql
stable
security definer
set search_path = public
as $$
  select exists (
    select 1 from public.admins
    where lower(email) = lower(coalesce(auth.jwt() ->> 'email', ''))
  );
$$;

-- Jobs posted by employers (shown publicly, with the employer's phone)
create table if not exists public.jobs (
  id uuid primary key default gen_random_uuid(),
  created_at timestamptz not null default now(),
  trade text not null check (char_length(trade) <= 30),
  workers_needed int not null default 1 check (workers_needed between 1 and 50),
  area text not null check (char_length(area) <= 40),
  when_day text not null default 'today' check (when_day in ('today', 'tomorrow', 'week')),
  wage int check (wage is null or wage between 1 and 50000),
  employer_name text check (char_length(employer_name) <= 60),
  employer_phone text not null check (employer_phone ~ '^\+937[0-9]{8}$'),
  details text check (char_length(details) <= 300),
  lang text check (lang in ('fa', 'ps', 'en')),
  status text not null default 'open' check (status in ('open', 'filled', 'removed')),
  verified boolean not null default false,
  filled_at timestamptz
);
-- Secret key that lets the employer's own phone close the job; and what happened in the end
alter table public.jobs add column if not exists owner_token uuid;
alter table public.jobs add column if not exists outcome text;
alter table public.jobs drop constraint if exists jobs_outcome_check;
alter table public.jobs add constraint jobs_outcome_check
  check (outcome is null or outcome in ('found_here', 'found_elsewhere', 'not_needed', 'team_filled'));
create index if not exists jobs_open_recent on public.jobs (status, created_at desc);
create index if not exists jobs_phone on public.jobs (employer_phone);

-- Workers (private: only the team can see them)
create table if not exists public.workers (
  id uuid primary key default gen_random_uuid(),
  created_at timestamptz not null default now(),
  name text not null check (char_length(name) between 1 and 60),
  phone text not null unique check (phone ~ '^\+937[0-9]{8}$'),
  trades text[] not null check (cardinality(trades) between 1 and 16),
  area text not null check (char_length(area) <= 40),
  source text not null default 'self' check (source in ('self', 'helper')),
  lang text check (lang in ('fa', 'ps', 'en')),
  active boolean not null default true,
  offers int not null default 0,
  last_offered_at timestamptz,
  notes text check (char_length(notes) <= 300)
);

-- Reports from the public: fake/scam jobs, or employers who didn't pay
create table if not exists public.reports (
  id uuid primary key default gen_random_uuid(),
  created_at timestamptz not null default now(),
  job_id uuid not null references public.jobs(id) on delete cascade,
  reason text not null default 'fake_or_scam'
);
alter table public.reports drop constraint if exists reports_reason_check;
alter table public.reports add constraint reports_reason_check check (reason in ('fake_or_scam', 'not_paid'));

-- Numbers that may not post jobs any more
create table if not exists public.blocked_phones (
  phone text primary key,
  created_at timestamptz not null default now(),
  reason text check (char_length(reason) <= 200)
);

-- Before a job is saved: refuse blocked numbers and more than 5 jobs per number per day
create or replace function public.limit_job_posts()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
begin
  if exists (select 1 from public.blocked_phones where phone = new.employer_phone) then
    raise exception 'blocked_phone';
  end if;
  if (select count(*) from public.jobs
      where employer_phone = new.employer_phone
        and created_at > now() - interval '1 day') >= 5 then
    raise exception 'too_many_posts';
  end if;
  return new;
end;
$$;
drop trigger if exists jobs_limit on public.jobs;
create trigger jobs_limit before insert on public.jobs
  for each row execute function public.limit_job_posts();

-- At most 30 reports per hour in total
create or replace function public.limit_reports()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
begin
  if (select count(*) from public.reports where created_at > now() - interval '1 hour') >= 30 then
    raise exception 'too_many_reports';
  end if;
  return new;
end;
$$;
drop trigger if exists reports_limit on public.reports;
create trigger reports_limit before insert on public.reports
  for each row execute function public.limit_reports();

-- The employer closes their own job (needs the secret key saved on their phone)
create or replace function public.close_my_job(p_id uuid, p_token uuid, p_outcome text)
returns boolean
language plpgsql
security definer
set search_path = public
as $$
begin
  if p_outcome not in ('found_here', 'found_elsewhere', 'not_needed') then
    return false;
  end if;
  update public.jobs
     set status = case when p_outcome = 'not_needed' then 'removed' else 'filled' end,
         outcome = p_outcome,
         filled_at = case when p_outcome = 'not_needed' then null else now() end
   where id = p_id and owner_token is not null and owner_token = p_token;
  return found;
end;
$$;
revoke all on function public.close_my_job(uuid, uuid, text) from public;
grant execute on function public.close_my_job(uuid, uuid, text) to anon, authenticated;

-- ---------- Access rules ----------
alter table public.admins enable row level security;
alter table public.jobs enable row level security;
alter table public.workers enable row level security;
alter table public.reports enable row level security;
alter table public.blocked_phones enable row level security;

grant usage on schema public to anon, authenticated;
revoke all on public.admins, public.jobs, public.workers, public.reports, public.blocked_phones from anon;
revoke all on public.admins from authenticated;

-- The public may read only these job columns (never the secret owner_token)
grant select (id, created_at, trade, workers_needed, area, when_day, wage, employer_name, employer_phone, details, status, verified) on public.jobs to anon;
grant insert on public.jobs to anon;
grant insert on public.workers to anon;
grant insert on public.reports to anon;

grant select, insert, update, delete on public.jobs, public.workers, public.reports, public.blocked_phones to authenticated;

drop policy if exists "public reads open jobs" on public.jobs;
create policy "public reads open jobs" on public.jobs
  for select to anon
  using (status = 'open' and created_at > now() - interval '3 days');

drop policy if exists "public posts jobs" on public.jobs;
create policy "public posts jobs" on public.jobs
  for insert to anon
  with check (
    status = 'open' and verified = false and filled_at is null and outcome is null
    and owner_token is not null
    and created_at between now() - interval '5 minutes' and now() + interval '5 minutes'
  );

drop policy if exists "team manages jobs" on public.jobs;
create policy "team manages jobs" on public.jobs
  for all to authenticated
  using (public.is_admin()) with check (public.is_admin());

drop policy if exists "public registers" on public.workers;
create policy "public registers" on public.workers
  for insert to anon
  with check (active = true and offers = 0 and last_offered_at is null and notes is null);

drop policy if exists "team manages workers" on public.workers;
create policy "team manages workers" on public.workers
  for all to authenticated
  using (public.is_admin()) with check (public.is_admin());

drop policy if exists "public reports" on public.reports;
create policy "public reports" on public.reports
  for insert to anon with check (true);

drop policy if exists "team manages reports" on public.reports;
create policy "team manages reports" on public.reports
  for all to authenticated
  using (public.is_admin()) with check (public.is_admin());

drop policy if exists "team manages blocked numbers" on public.blocked_phones;
create policy "team manages blocked numbers" on public.blocked_phones
  for all to authenticated
  using (public.is_admin()) with check (public.is_admin());

-- ---------- Your team ----------
-- Put your own email here. Add one line per team member (e.g. your Kabul coordinator).
insert into public.admins (email) values ('YOUR-EMAIL@example.com') on conflict do nothing;
