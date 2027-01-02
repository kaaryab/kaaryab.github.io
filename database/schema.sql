-- 8.28.1: one at a time. While this file is applied, the clock and the sender wait (or skip a turn), so they can never block each other.
do $$ begin perform pg_advisory_xact_lock(828); end $$;

-- =============================================================
-- The whole database, in one file. GitHub applies it automatically
-- (all or nothing) whenever this file changes. Safe to run any number of times.
-- Team members are NOT listed here (this file is public): add them as the README explains.
-- =============================================================

-- Who can use the team view
create table if not exists public.admins (
  email text primary key
);

-- Version 7: the team checks live in a private schema that the website's API cannot call,
-- and they only count once the person has entered their two-step code ("aal2").
create schema if not exists private;
revoke all on schema private from public;
grant usage on schema private to authenticated;
-- 8.29.1: how long a worker without activity stays visible (6 months) and is kept (7 months). Two settings, changed in one place:
--   update private.settings set value = '30' where key = 'worker_show_days';   update private.settings set value = '60' where key = 'worker_keep_days';
create or replace function private.worker_show() returns interval language plpgsql stable security definer set search_path = public as $$
begin return make_interval(days => greatest(7, (select value::int from private.settings where key = 'worker_show_days'))); exception when others then return interval '180 days'; end; $$;
create or replace function private.worker_keep() returns interval language plpgsql stable security definer set search_path = public as $$
begin return greatest(private.worker_show() + interval '10 days', make_interval(days => (select value::int from private.settings where key = 'worker_keep_days'))); exception when others then return interval '210 days'; end; $$;
revoke execute on function private.worker_show(), private.worker_keep() from public, anon, authenticated;

create or replace function private.is_admin()
returns boolean
language sql
stable
security definer
set search_path = public
as $$
  select coalesce(auth.jwt() ->> 'aal', '') = 'aal2' and exists (
    select 1 from public.admins
    where lower(email) = lower(coalesce(auth.jwt() ->> 'email', ''))
  );
$$;
revoke all on function private.is_admin() from public;
grant execute on function private.is_admin() to authenticated;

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
alter table public.reports add constraint reports_reason_check check (reason in ('fake_or_scam', 'not_paid', 'unsafe', 'asked_money', 'bothered', 'lied', 'seeker'));   -- 8.17.1: the full list (reasons added in 8.15), so re-running never fails on newer rows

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
  using (private.is_admin()) with check (private.is_admin());

drop policy if exists "public registers" on public.workers;
create policy "public registers" on public.workers
  for insert to anon
  with check (active = true and offers = 0 and last_offered_at is null and notes is null);

drop policy if exists "public reports" on public.reports;
create policy "public reports" on public.reports
  for insert to anon with check (true);

alter table public.admins add column if not exists role text not null default 'team';
alter table public.admins drop constraint if exists admins_role_check;
alter table public.admins add constraint admins_role_check check (role in ('owner', 'team'));

create or replace function private.is_owner()
returns boolean
language sql
stable
security definer
set search_path = public
as $$
  select coalesce(auth.jwt() ->> 'aal', '') = 'aal2' and exists (
    select 1 from public.admins
    where lower(email) = lower(coalesce(auth.jwt() ->> 'email', '')) and role = 'owner'
  );
$$;
revoke all on function private.is_owner() from public;
grant execute on function private.is_owner() to authenticated;

-- Lets the team view know which buttons to show
create or replace function public.my_role()
returns text
language sql
stable
security definer
set search_path = public
as $$
  select role from public.admins
  where lower(email) = lower(coalesce(auth.jwt() ->> 'email', ''))
    and coalesce(auth.jwt() ->> 'aal', '') = 'aal2'
  limit 1;
$$;
revoke all on function public.my_role() from public;
grant execute on function public.my_role() to authenticated;

-- Workers: team can see, add and update; only the owner can delete
drop policy if exists "team manages workers" on public.workers;
drop policy if exists "team reads workers" on public.workers;
drop policy if exists "team adds workers" on public.workers;
drop policy if exists "team updates workers" on public.workers;
drop policy if exists "owner deletes workers" on public.workers;
create policy "team reads workers" on public.workers for select to authenticated using (private.is_admin());
create policy "team adds workers" on public.workers for insert to authenticated with check (private.is_admin());
create policy "team updates workers" on public.workers for update to authenticated using (private.is_admin()) with check (private.is_admin());
create policy "owner deletes workers" on public.workers for delete to authenticated using (private.is_owner());

-- Reports: team can read; only the owner can delete
drop policy if exists "team manages reports" on public.reports;
drop policy if exists "team reads reports" on public.reports;
drop policy if exists "owner deletes reports" on public.reports;
create policy "team reads reports" on public.reports for select to authenticated using (private.is_admin());
create policy "owner deletes reports" on public.reports for delete to authenticated using (private.is_owner());

-- Blocked numbers: team can see and block; only the owner can unblock
drop policy if exists "team manages blocked numbers" on public.blocked_phones;
drop policy if exists "team reads blocked numbers" on public.blocked_phones;
drop policy if exists "team blocks numbers" on public.blocked_phones;
drop policy if exists "owner unblocks numbers" on public.blocked_phones;
create policy "team reads blocked numbers" on public.blocked_phones for select to authenticated using (private.is_admin());
create policy "team blocks numbers" on public.blocked_phones for insert to authenticated with check (private.is_admin());
create policy "owner unblocks numbers" on public.blocked_phones for delete to authenticated using (private.is_owner());


-- ---------- New job details ----------
alter table public.jobs add column if not exists job_no bigint generated by default as identity;
alter table public.jobs add column if not exists pay_unit text not null default 'day';
alter table public.jobs add column if not exists start_time text;
alter table public.jobs add column if not exists hours int;
alter table public.jobs add column if not exists landmark text;
alter table public.jobs add column if not exists employer_type text not null default 'person';
alter table public.jobs add column if not exists company_name text;
alter table public.jobs add column if not exists contact_pref text not null default 'both';
alter table public.jobs add column if not exists company_verified boolean not null default false;
create unique index if not exists jobs_job_no on public.jobs (job_no);

alter table public.jobs drop constraint if exists jobs_wage_check;
alter table public.jobs add constraint jobs_wage_check check (wage is null or wage between 1 and 1000000);
alter table public.jobs drop constraint if exists jobs_pay_unit_check;
alter table public.jobs add constraint jobs_pay_unit_check check (pay_unit in ('day', 'hour', 'job', 'month'));
alter table public.jobs drop constraint if exists jobs_start_time_check;
alter table public.jobs add constraint jobs_start_time_check check (start_time is null or start_time ~ '^([01][0-9]|2[0-3]):00$');
alter table public.jobs drop constraint if exists jobs_hours_check;
alter table public.jobs add constraint jobs_hours_check check (hours is null or hours between 1 and 16);
alter table public.jobs drop constraint if exists jobs_landmark_check;
alter table public.jobs add constraint jobs_landmark_check check (landmark is null or char_length(landmark) <= 80);
alter table public.jobs drop constraint if exists jobs_employer_type_check;
alter table public.jobs add constraint jobs_employer_type_check check (employer_type in ('person', 'shop', 'company'));
alter table public.jobs drop constraint if exists jobs_company_name_check;
alter table public.jobs add constraint jobs_company_name_check check (company_name is null or char_length(company_name) <= 80);
alter table public.jobs drop constraint if exists jobs_contact_pref_check;
alter table public.jobs add constraint jobs_contact_pref_check check (contact_pref in ('both', 'call', 'whatsapp'));

-- ---------- Registration numbers for workers ----------
alter table public.workers add column if not exists member_no bigint generated by default as identity;
create unique index if not exists workers_member_no on public.workers (member_no);

-- ---------- Verified companies and shops ----------
create table if not exists public.verified_employers (
  phone text primary key check (phone ~ '^\+937[0-9]{8}$'),
  name text check (char_length(name) <= 80),
  created_at timestamptz not null default now()
);

-- ---------- Logs used only for spam limits and simple counts ----------
create table if not exists public.contact_reveals (
  id bigint generated always as identity primary key,
  job_id uuid not null references public.jobs(id) on delete cascade,
  device text,
  ip_hash text,
  created_at timestamptz not null default now()
);
create index if not exists contact_reveals_recent on public.contact_reveals (created_at);
create table if not exists public.signup_log (
  id bigint generated always as identity primary key,
  device text,
  ip_hash text,
  created_at timestamptz not null default now()
);

-- A daily-changing fingerprint of the visitor's internet connection (never the address itself)
create or replace function public.client_ip_hash()
returns text
language plpgsql
stable
as $$
declare h json; ip text;
begin
  begin
    h := nullif(current_setting('request.headers', true), '')::json;
  exception when others then h := null;
  end;
  ip := coalesce(h ->> 'cf-connecting-ip', nullif(split_part(coalesce(h ->> 'x-forwarded-for', ''), ',', 1), ''), h ->> 'x-real-ip', 'unknown');
  return md5(trim(ip) || to_char(now(), 'YYYY-MM-DD'));
end;
$$;

-- Before a job is saved: refuse blocked numbers, limit 5 a day, and mark verified companies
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
  new.company_verified := exists (select 1 from public.verified_employers where phone = new.employer_phone);
  return new;
end;
$$;

-- Workers see an employer's number only by asking for it, with limits against bulk copying
create or replace function public.job_contact(p_job uuid, p_device text)
returns json
language plpgsql
security definer
set search_path = public
as $$
declare
  j record;
  v_dev text := left(nullif(p_device, ''), 64);
  v_ip text := public.client_ip_hash();
begin
  select id, employer_phone, contact_pref into j from public.jobs
   where id = p_job and status = 'open' and created_at > now() - interval '3 days';
  if not found then
    raise exception 'job_closed';
  end if;
  if (v_dev is not null and (select count(*) from public.contact_reveals
        where device = v_dev and created_at > now() - interval '1 hour') >= 40)
     or (select count(*) from public.contact_reveals
        where ip_hash = v_ip and created_at > now() - interval '1 hour') >= 600 then
    raise exception 'too_many_views';
  end if;
  insert into public.contact_reveals (job_id, device, ip_hash) values (p_job, v_dev, v_ip);
  if random() < 0.02 then
    delete from public.contact_reveals where created_at < now() - interval '30 days';
  end if;
  return json_build_object('phone', j.employer_phone, 'pref', j.contact_pref);
end;
$$;
revoke all on function public.job_contact(uuid, text) from public;
grant execute on function public.job_contact(uuid, text) to anon, authenticated;

-- Workers register through this function so they get their registration number back
create or replace function public.register_worker(p_name text, p_phone text, p_trades text[], p_area text, p_source text, p_lang text, p_device text)
returns bigint
language plpgsql
security definer
set search_path = public
as $$
declare
  v bigint;
  v_dev text := left(nullif(p_device, ''), 64);
begin
  if (v_dev is not null and (select count(*) from public.signup_log
        where device = v_dev and created_at > now() - interval '1 hour') >= 40)
     or (select count(*) from public.signup_log where created_at > now() - interval '1 hour') >= 2000 then
    raise exception 'too_many_signups';
  end if;
  if coalesce(p_source, 'self') not in ('self', 'helper') then
    raise exception 'bad_source';
  end if;
  insert into public.workers (name, phone, trades, area, source, lang)
  values (p_name, p_phone, p_trades, p_area, coalesce(p_source, 'self'), p_lang)
  returning member_no into v;
  insert into public.signup_log (device, ip_hash) values (v_dev, public.client_ip_hash());
  if random() < 0.02 then
    delete from public.signup_log where created_at < now() - interval '2 days';
  end if;
  return v;
end;
$$;
revoke all on function public.register_worker(text, text, text[], text, text, text, text) from public;
grant execute on function public.register_worker(text, text, text[], text, text, text, text) to anon, authenticated;

-- Fair-pay guide: the middle wage per kind of work, from the last 30 days (only when there are 10+ jobs)
create or replace function public.pay_guide()
returns table (trade text, pay_unit text, median_wage int, n int)
language sql
stable
security definer
set search_path = public
as $$
  select j.trade, j.pay_unit, (percentile_cont(0.5) within group (order by j.wage))::int, count(*)::int
  from public.jobs j
  where j.wage is not null and j.status <> 'removed' and j.created_at > now() - interval '30 days'
  group by j.trade, j.pay_unit
  having count(*) >= 10;
$$;
revoke all on function public.pay_guide() from public;
grant execute on function public.pay_guide() to anon, authenticated;

-- ---------- Access rules ----------
alter table public.verified_employers enable row level security;
alter table public.contact_reveals enable row level security;
alter table public.signup_log enable row level security;
revoke all on public.verified_employers, public.contact_reveals, public.signup_log from anon;
revoke all on public.signup_log from authenticated;
grant select, insert, update, delete on public.verified_employers to authenticated;
grant select on public.contact_reveals to authenticated;

-- The public list no longer includes employer phone numbers
revoke select on public.jobs from anon;
grant select (id, job_no, created_at, trade, workers_needed, area, when_day, wage, pay_unit, start_time, hours,
              landmark, employer_type, company_name, company_verified, contact_pref, employer_name, details, status, verified)
  on public.jobs to anon;

-- Workers now register only through register_worker()
revoke insert on public.workers from anon;
drop policy if exists "public registers" on public.workers;

drop policy if exists "team reads verified employers" on public.verified_employers;
drop policy if exists "team verifies employers" on public.verified_employers;
drop policy if exists "owner removes verified employers" on public.verified_employers;
create policy "team reads verified employers" on public.verified_employers for select to authenticated using (private.is_admin());
create policy "team verifies employers" on public.verified_employers for insert to authenticated with check (private.is_admin());
create policy "owner removes verified employers" on public.verified_employers for delete to authenticated using (private.is_owner());

drop policy if exists "team reads number views" on public.contact_reveals;
create policy "team reads number views" on public.contact_reveals for select to authenticated using (private.is_admin());

-- ============================================================
-- Version 5: approximate map location for jobs
-- The employer can roughly mark the job on a map. Whatever is sent, the database
-- snaps it to a grid of about 500 m before saving, so no exact spot is ever stored.
-- Only positions inside Kabul province are accepted.
-- ============================================================
alter table public.jobs add column if not exists approx_lat numeric(8,5);
alter table public.jobs add column if not exists approx_lng numeric(8,5);

alter table public.jobs drop constraint if exists jobs_approx_in_kabul;
alter table public.jobs add constraint jobs_approx_in_kabul check (
  (approx_lat is null and approx_lng is null)
  or (approx_lat between 34.10 and 35.00 and approx_lng between 68.60 and 69.90)
);

create or replace function public.jobs_blur_location()
returns trigger
language plpgsql
set search_path = public
as $$
begin
  if new.approx_lat is null or new.approx_lng is null then
    new.approx_lat := null;
    new.approx_lng := null;
  else
    new.approx_lat := round(new.approx_lat / 0.005) * 0.005;
    new.approx_lng := round(new.approx_lng / 0.005) * 0.005;
  end if;
  return new;
end;
$$;

drop trigger if exists jobs_blur_location on public.jobs;
create trigger jobs_blur_location
  before insert or update of approx_lat, approx_lng on public.jobs
  for each row execute function public.jobs_blur_location();

-- The public job list may show the blurred position (never the phone number)
grant select (approx_lat, approx_lng) on public.jobs to anon;


-- ============================================================
-- Version 5.1: a new employer's first job waits for the team's check
-- A number is trusted once the team has checked one of its jobs, or once it is a verified company.
-- Jobs from untrusted numbers are saved but hidden ("held") until the team marks them checked.
-- Also: reports can say "dangerous or unsafe work" (see reports_reason_check above).
-- ============================================================
alter table public.jobs add column if not exists held boolean not null default false;

create or replace function public.jobs_hold_new_numbers()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
begin
  new.held := not (
    exists (select 1 from public.jobs where employer_phone = new.employer_phone and verified)
    or exists (select 1 from public.verified_employers where phone = new.employer_phone)
  );
  return new;
end;
$$;

drop trigger if exists jobs_hold_new_numbers on public.jobs;
create trigger jobs_hold_new_numbers
  before insert on public.jobs
  for each row execute function public.jobs_hold_new_numbers();

-- The public list never shows held jobs
drop policy if exists "public reads open jobs" on public.jobs;
create policy "public reads open jobs" on public.jobs
  for select to anon
  using (status = 'open' and not held and created_at > now() - interval '3 days');

-- A held job's number can't be revealed
create or replace function public.job_contact(p_job uuid, p_device text)
returns json
language plpgsql
security definer
set search_path = public
as $$
declare
  j record;
  v_dev text := left(nullif(p_device, ''), 64);
  v_ip text := public.client_ip_hash();
begin
  select id, employer_phone, contact_pref into j from public.jobs
   where id = p_job and status = 'open' and not held and created_at > now() - interval '3 days';
  if not found then
    raise exception 'job_closed';
  end if;
  if (v_dev is not null and (select count(*) from public.contact_reveals
        where device = v_dev and created_at > now() - interval '1 hour') >= 40)
     or (select count(*) from public.contact_reveals
        where ip_hash = v_ip and created_at > now() - interval '1 hour') >= 600 then
    raise exception 'too_many_views';
  end if;
  insert into public.contact_reveals (job_id, device, ip_hash) values (p_job, v_dev, v_ip);
  if random() < 0.02 then
    delete from public.contact_reveals where created_at < now() - interval '30 days';
  end if;
  return json_build_object('phone', j.employer_phone, 'pref', j.contact_pref);
end;
$$;
revoke all on function public.job_contact(uuid, text) from public;
grant execute on function public.job_contact(uuid, text) to anon, authenticated;

-- The employer's phone can ask about its own job (with the secret job key): its code and whether it is held
create or replace function public.my_job(p_id uuid, p_token uuid)
returns json
language plpgsql
security definer
set search_path = public
as $$
declare
  j record;
begin
  select job_no, status, held into j from public.jobs where id = p_id and owner_token = p_token;
  if not found then
    return null;
  end if;
  return json_build_object('job_no', j.job_no, 'status', j.status, 'held', j.held);
end;
$$;
revoke all on function public.my_job(uuid, uuid) from public;
grant execute on function public.my_job(uuid, uuid) to anon, authenticated;

-- Tidy (Security Advisor): rules that run automatically on save don't need to be callable from outside
revoke execute on function public.limit_job_posts() from public, anon, authenticated;
revoke execute on function public.limit_reports() from public, anon, authenticated;
revoke execute on function public.jobs_blur_location() from public, anon, authenticated;
revoke execute on function public.jobs_hold_new_numbers() from public, anon, authenticated;

-- ============================================================
-- Version 6: two-sided. Employers can find registered workers too.
-- A worker chooses at registration whether employers may see them ("listed").
-- The public list shows name, kinds of work and area only. The phone number is given
-- one at a time through worker_contact(), with limits, and every view is recorded.
-- Profiles leave the list after 30 days without activity. Workers manage their own
-- profile with a secret key kept on their phone.
-- ============================================================
alter table public.workers add column if not exists listed boolean not null default false;
alter table public.workers add column if not exists owner_token uuid;
alter table public.workers add column if not exists last_active timestamptz not null default now();
alter table public.workers add column if not exists last_viewed_at timestamptz;
create unique index if not exists workers_owner_token on public.workers (owner_token) where owner_token is not null;
create index if not exists workers_listed on public.workers (listed, active, last_active);

create table if not exists public.worker_reveals (
  id bigint generated by default as identity primary key,
  created_at timestamptz not null default now(),
  worker_id uuid not null references public.workers (id) on delete cascade,
  device text check (char_length(device) <= 64),
  ip_hash text
);
create index if not exists worker_reveals_device on public.worker_reveals (device, created_at);
create index if not exists worker_reveals_ip on public.worker_reveals (ip_hash, created_at);
create index if not exists worker_reveals_worker on public.worker_reveals (worker_id, created_at);
alter table public.worker_reveals enable row level security;
revoke all on public.worker_reveals from anon;
drop policy if exists "team reads worker views" on public.worker_reveals;
create policy "team reads worker views" on public.worker_reveals for select to authenticated using (private.is_admin());
grant select on public.worker_reveals to authenticated;

-- Registration with the worker's choice and their secret key
create or replace function public.register_worker2(p_name text, p_phone text, p_trades text[], p_area text, p_source text, p_lang text, p_device text, p_listed boolean, p_token uuid)
returns bigint
language plpgsql
security definer
set search_path = public
as $$
declare
  v bigint;
begin
  v := public.register_worker(p_name, p_phone, p_trades, p_area, p_source, p_lang, p_device);
  update public.workers set listed = coalesce(p_listed, false), owner_token = p_token, last_active = now() where member_no = v;
  return v;
end;
$$;
revoke all on function public.register_worker2(text, text, text[], text, text, text, text, boolean, uuid) from public;
grant execute on function public.register_worker2(text, text, text[], text, text, text, text, boolean, uuid) to anon, authenticated;

-- The public list of workers: no phone numbers; workers not viewed recently come first (fair turns)
-- (dropped first so that a later version can change what it returns; version 7.2 redefines it)
drop function if exists public.list_workers(text, text);
create or replace function public.list_workers(p_trade text default null, p_area text default null)
returns table (id uuid, name text, trades text[], area text, joined timestamptz, last_active timestamptz)
language sql
stable
security definer
set search_path = public
as $$
  select w.id, w.name, w.trades, w.area, w.created_at, w.last_active
    from public.workers w
   where w.listed and w.active and w.last_active > now() - (select private.worker_show())
     and (coalesce(p_trade, '') = '' or p_trade = any (w.trades))
     and (coalesce(p_area, '') = '' or w.area = p_area)
   order by (w.last_active > now() - interval '30 days') desc, w.last_viewed_at asc nulls first, w.last_active desc
   limit 100;
$$;
revoke all on function public.list_workers(text, text) from public;
grant execute on function public.list_workers(text, text) to anon, authenticated;

-- One worker's number, with limits; every view is recorded for the team
create or replace function public.worker_contact(p_worker uuid, p_device text)
returns json
language plpgsql
security definer
set search_path = public
as $$
declare
  w record;
  v_dev text := left(nullif(p_device, ''), 64);
  v_ip text := public.client_ip_hash();
begin
  select id, phone into w from public.workers
   where id = p_worker and listed and active and last_active > now() - (select private.worker_show());
  if not found then
    raise exception 'worker_gone';
  end if;
  if (v_dev is not null and (select count(*) from public.worker_reveals
        where device = v_dev and created_at > now() - interval '1 hour') >= 20)
     or (v_dev is not null and (select count(*) from public.worker_reveals
        where device = v_dev and created_at > now() - interval '1 day') >= 60)
     or (select count(*) from public.worker_reveals
        where ip_hash = v_ip and created_at > now() - interval '1 hour') >= 300 then
    raise exception 'too_many_views';
  end if;
  insert into public.worker_reveals (worker_id, device, ip_hash) values (p_worker, v_dev, v_ip);
  update public.workers set last_viewed_at = now() where id = p_worker;
  if random() < 0.02 then
    delete from public.worker_reveals where created_at < now() - interval '60 days';
  end if;
  return json_build_object('phone', w.phone);
end;
$$;
revoke all on function public.worker_contact(uuid, text) from public;
grant execute on function public.worker_contact(uuid, text) to anon, authenticated;

-- The worker's own phone (with its secret key): see, show/hide, keep active, or delete the profile
create or replace function public.my_worker(p_token uuid)
returns json
language plpgsql
security definer
set search_path = public
as $$
declare
  w record;
begin
  select member_no, listed, active, last_active into w from public.workers where owner_token = p_token;
  if not found then
    return null;
  end if;
  return json_build_object('member_no', w.member_no, 'listed', w.listed, 'active', w.active, 'last_active', w.last_active);
end;
$$;
create or replace function public.update_my_worker(p_token uuid, p_listed boolean)
returns json
language plpgsql
security definer
set search_path = public
as $$
declare
  w record;
begin
  update public.workers set listed = coalesce(p_listed, listed), last_active = now()
   where owner_token = p_token
   returning member_no, listed, active, last_active into w;
  if not found then
    return null;
  end if;
  return json_build_object('member_no', w.member_no, 'listed', w.listed, 'active', w.active, 'last_active', w.last_active);
end;
$$;
create or replace function public.delete_my_worker(p_token uuid)
returns boolean
language plpgsql
security definer
set search_path = public
as $$
begin
  delete from public.workers where owner_token = p_token;
  return found;
end;
$$;
revoke all on function public.my_worker(uuid) from public;
revoke all on function public.update_my_worker(uuid, boolean) from public;
revoke all on function public.delete_my_worker(uuid) from public;
grant execute on function public.my_worker(uuid) to anon, authenticated;
grant execute on function public.update_my_worker(uuid, boolean) to anon, authenticated;
grant execute on function public.delete_my_worker(uuid) to anon, authenticated;


-- ============================================================
-- Version 6.1: limits that suit shared mobile connections
-- Many phones in Afghanistan share one internet address, so the per-address caps are raised.
-- The main protection against copying numbers stays per phone (40 job numbers / 20 worker numbers an hour).
-- Reports: a limit per job instead of one shared limit for everybody.
-- ============================================================
create or replace function public.job_contact(p_job uuid, p_device text)
returns json
language plpgsql
security definer
set search_path = public
as $$
declare
  j record;
  v_dev text := left(nullif(p_device, ''), 64);
  v_ip text := public.client_ip_hash();
begin
  select id, employer_phone, contact_pref into j from public.jobs
   where id = p_job and status = 'open' and not held and created_at > now() - interval '3 days';
  if not found then
    raise exception 'job_closed';
  end if;
  if (v_dev is not null and (select count(*) from public.contact_reveals
        where device = v_dev and created_at > now() - interval '1 hour') >= 40)
     or (select count(*) from public.contact_reveals
        where ip_hash = v_ip and created_at > now() - interval '1 hour') >= 3000 then
    raise exception 'too_many_views';
  end if;
  insert into public.contact_reveals (job_id, device, ip_hash) values (p_job, v_dev, v_ip);
  if random() < 0.02 then
    delete from public.contact_reveals where created_at < now() - interval '30 days';
  end if;
  return json_build_object('phone', j.employer_phone, 'pref', j.contact_pref);
end;
$$;
revoke all on function public.job_contact(uuid, text) from public;
grant execute on function public.job_contact(uuid, text) to anon, authenticated;

create or replace function public.worker_contact(p_worker uuid, p_device text)
returns json
language plpgsql
security definer
set search_path = public
as $$
declare
  w record;
  v_dev text := left(nullif(p_device, ''), 64);
  v_ip text := public.client_ip_hash();
begin
  select id, phone into w from public.workers
   where id = p_worker and listed and active and last_active > now() - (select private.worker_show());
  if not found then
    raise exception 'worker_gone';
  end if;
  if (v_dev is not null and (select count(*) from public.worker_reveals
        where device = v_dev and created_at > now() - interval '1 hour') >= 20)
     or (v_dev is not null and (select count(*) from public.worker_reveals
        where device = v_dev and created_at > now() - interval '1 day') >= 60)
     or (select count(*) from public.worker_reveals
        where ip_hash = v_ip and created_at > now() - interval '1 hour') >= 1500 then
    raise exception 'too_many_views';
  end if;
  insert into public.worker_reveals (worker_id, device, ip_hash) values (p_worker, v_dev, v_ip);
  update public.workers set last_viewed_at = now() where id = p_worker;
  if random() < 0.02 then
    delete from public.worker_reveals where created_at < now() - interval '60 days';
  end if;
  return json_build_object('phone', w.phone);
end;
$$;
revoke all on function public.worker_contact(uuid, text) from public;
grant execute on function public.worker_contact(uuid, text) to anon, authenticated;

create or replace function public.limit_reports()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
begin
  if (select count(*) from public.reports where job_id = new.job_id and created_at > now() - interval '1 hour') >= 20
     or (select count(*) from public.reports where created_at > now() - interval '1 hour') >= 500 then
    raise exception 'too_many_reports';
  end if;
  return new;
end;
$$;
revoke execute on function public.limit_reports() from public, anon, authenticated;

-- ============================================================
-- Version 7.0: two-step sign-in for the team view
-- Every team and owner right goes through private.is_admin() / private.is_owner() (top of
-- this file), which only say yes when the session was signed in with the authenticator
-- code. The old public versions were callable through the website's API; they are removed.
-- If an access rule this file doesn't know about still uses them, the update stops here
-- with its name and changes nothing (the whole file runs as one all-or-nothing step).
-- ============================================================
do $$
declare
  leftovers text;
begin
  select string_agg(distinct format('"%s" on %s', pol.polname, pol.polrelid::regclass), ', ')
    into leftovers
  from pg_depend d
  join pg_policy pol on d.classid = 'pg_policy'::regclass and d.objid = pol.oid
  where d.refobjid in (
    select f::oid from (values (to_regprocedure('public.is_admin()')), (to_regprocedure('public.is_owner()'))) v(f)
    where f is not null);
  if leftovers is not null then
    raise exception 'These access rules still use the old team check, so nothing was changed: %', leftovers;
  end if;
end $$;
drop function if exists public.is_admin();
drop function if exists public.is_owner();

-- ============================================================
-- Version 7.1: automatic nightly clean-up
-- Every night at 03:30 Kabul time (23:00 UTC), private.nightly_cleanup() removes:
--   the employer's name, phone number and written details from jobs posted 60+ days ago
--     (kind of work, area and pay stay, with nothing that identifies a person);
--   worker profiles with no activity for 12 months (their number-view records go with them);
--   records of employer numbers shown after 30 days, worker numbers shown after 60 days,
--     and sign-up records after 2 days (the periods the database already used);
--   the scheduler's own run history after 30 days.
--   (8.1) voice notes and (8.4) work photos that no job or worker uses any more, after 2 hours.
-- It works in batches of 1,000 rows, skips any row someone is using at that moment, and stops
-- after 20 seconds; whatever is left waits for the next night. It can't slow the app down.
-- A checked employer stays trusted after their number is removed: a scrambled form of the
-- number is kept in private.trusted_phones, so their next jobs still go live straight away.
-- The schedule needs Supabase's Cron switched on (Integrations > Cron). Until then this file
-- skips the schedule and still runs cleanly; run "Update database" again after switching it on.
-- ============================================================

-- Old jobs may lose their number; every new job must still have one
alter table public.jobs alter column employer_phone drop not null;

create or replace function public.jobs_need_phone()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
begin
  if new.employer_phone is null then
    raise exception 'phone_required';
  end if;
  return new;
end;
$$;
revoke execute on function public.jobs_need_phone() from public, anon, authenticated;
drop trigger if exists jobs_need_phone on public.jobs;
create trigger jobs_need_phone before insert on public.jobs
  for each row execute function public.jobs_need_phone();

-- Private settings and the scrambled numbers of checked employers (never reachable from the website)
create table if not exists private.settings (
  key text primary key,
  value text not null
);
create table if not exists private.trusted_phones (
  print text primary key,
  first_checked_at timestamptz not null default now()
);
alter table private.settings enable row level security;
alter table private.trusted_phones enable row level security;
revoke all on private.settings, private.trusted_phones from public, anon, authenticated;
-- A random value made once, in the database only (never in this file), mixed into every scrambled number
insert into private.settings (key, value)
  values ('phone_pepper', replace(gen_random_uuid()::text || gen_random_uuid()::text, '-', ''))
  on conflict (key) do nothing;

create or replace function private.phone_print(p_phone text)
returns text
language sql
stable
security definer
set search_path = public
as $$
  select encode(sha256(convert_to(
    (select value from private.settings where key = 'phone_pepper') || coalesce(p_phone, ''), 'UTF8')), 'hex');
$$;
revoke all on function private.phone_print(text) from public, anon, authenticated;

-- When the team marks a job checked, remember that number as trusted
create or replace function public.jobs_remember_checked()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
begin
  if new.verified and new.employer_phone is not null
     and (tg_op = 'INSERT' or not coalesce(old.verified, false)) then
    insert into private.trusted_phones (print) values (private.phone_print(new.employer_phone))
      on conflict (print) do nothing;
  end if;
  return null;
end;
$$;
revoke execute on function public.jobs_remember_checked() from public, anon, authenticated;
drop trigger if exists jobs_remember_checked on public.jobs;
create trigger jobs_remember_checked after insert or update of verified on public.jobs
  for each row execute function public.jobs_remember_checked();

-- Numbers already checked before this version
insert into private.trusted_phones (print)
  select distinct private.phone_print(employer_phone) from public.jobs
  where verified and employer_phone is not null
  on conflict (print) do nothing;

-- New employers checked first (version 5.1), now also recognising trusted numbers whose old jobs were cleaned
create or replace function public.jobs_hold_new_numbers()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
begin
  new.held := not (
    exists (select 1 from public.jobs where employer_phone = new.employer_phone and verified)
    or exists (select 1 from public.verified_employers where phone = new.employer_phone)
    or exists (select 1 from private.trusted_phones where print = private.phone_print(new.employer_phone))
  );
  return new;
end;
$$;
revoke execute on function public.jobs_hold_new_numbers() from public, anon, authenticated;

-- The nightly clean-up (returns how much it removed, for the scheduler's history)
create or replace function private.nightly_cleanup(p_seconds int default 20)
returns json
language plpgsql
security definer
set search_path = public
set lock_timeout = '5s'
as $$
declare
  t_end timestamptz := clock_timestamp() + make_interval(secs => greatest(coalesce(p_seconds, 20), 0));
  n int;
  n_jobs int := 0; n_workers int := 0; n_jv int := 0; n_wv int := 0; n_su int := 0; n_cron int := 0; n_voice int := 0; n_photo int := 0;
begin
  -- 1. Jobs posted 60+ days ago: keep the trust of checked numbers, then remove name, number and details
  loop
    with old as (
      select id, employer_phone, verified from public.jobs
      where coalesce(shown_at, created_at) < now() - interval '60 days'   -- shown_at: version 7.2
        and (employer_phone is not null or employer_name is not null or details is not null or voice_id is not null)   -- voice_id: 8.1
      limit 1000
      for update skip locked
    ), keep as (
      insert into private.trusted_phones (print)
      select distinct private.phone_print(employer_phone) from old where verified and employer_phone is not null
      on conflict (print) do nothing
    )
    update public.jobs j set employer_phone = null, employer_name = null, details = null, voice_id = null
    from old where j.id = old.id;
    get diagnostics n = row_count; n_jobs := n_jobs + n;
    exit when n < 1000 or clock_timestamp() > t_end;
  end loop;

  -- 2. Worker profiles with no activity (their own, or an offer from the team) for 60 days (8.7; was 12 months)
  loop
    delete from public.workers where id in (
      select id from public.workers
      where greatest(created_at, last_active, last_offered_at) < now() - (select private.worker_keep())   -- 8.29.1: 7 months for now (was 60 days)
      limit 1000
      for update skip locked);
    get diagnostics n = row_count; n_workers := n_workers + n;
    exit when n < 1000 or clock_timestamp() > t_end;
  end loop;

  -- 3. Records of numbers shown, and sign-up records
  loop
    delete from public.contact_reveals where id in (
      select id from public.contact_reveals where created_at < now() - interval '30 days'
      limit 1000 for update skip locked);
    get diagnostics n = row_count; n_jv := n_jv + n;
    exit when n < 1000 or clock_timestamp() > t_end;
  end loop;
  loop
    delete from public.worker_reveals where id in (
      select id from public.worker_reveals where created_at < now() - interval '60 days'
      limit 1000 for update skip locked);
    get diagnostics n = row_count; n_wv := n_wv + n;
    exit when n < 1000 or clock_timestamp() > t_end;
  end loop;
  loop
    delete from public.signup_log where id in (
      select id from public.signup_log where created_at < now() - interval '2 days'
      limit 1000 for update skip locked);
    get diagnostics n = row_count; n_su := n_su + n;
    exit when n < 1000 or clock_timestamp() > t_end;
  end loop;

  -- 3b. Voice notes no job or worker uses any more (version 8.1), after a 2-hour grace for notes being posted
  if to_regclass('public.voice_notes') is not null then
    loop
      delete from public.voice_notes v where v.id in (
        select n.id from public.voice_notes n
        where n.created_at < now() - interval '2 hours'
          and not exists (select 1 from public.jobs j where j.voice_id = n.id)
          and not exists (select 1 from public.workers w where w.voice_id = n.id)
        limit 1000 for update skip locked);
      get diagnostics n = row_count; n_voice := n_voice + n;
      exit when n < 1000 or clock_timestamp() > t_end;
    end loop;
  end if;

  -- 3c. Work photos no worker uses any more (version 8.4), after the same 2-hour grace
  if to_regclass('public.work_photos') is not null then
    loop
      delete from public.work_photos p where p.id in (
        select f.id from public.work_photos f
        where f.created_at < now() - interval '2 hours'
          and not exists (select 1 from public.workers w where w.photo_id = f.id)
        limit 1000 for update skip locked);
      get diagnostics n = row_count; n_photo := n_photo + n;
      exit when n < 1000 or clock_timestamp() > t_end;
    end loop;
  end if;

  -- 4. The scheduler's own history (only when Cron is switched on)
  if to_regclass('cron.job_run_details') is not null then
    execute 'delete from cron.job_run_details where end_time < now() - interval ''30 days''';
    get diagnostics n_cron = row_count;
  end if;

  return json_build_object('jobs_cleared', n_jobs, 'workers_removed', n_workers,
    'job_number_views', n_jv, 'worker_number_views', n_wv, 'signups', n_su, 'cron_history', n_cron, 'voice_notes', n_voice, 'work_photos', n_photo);
end;
$$;
revoke all on function private.nightly_cleanup(int) from public, anon, authenticated;

-- Schedule it every night at 23:00 UTC = 03:30 Kabul (same name each time, so re-running updates it, never doubles it)
do $$
begin
  if exists (select 1 from pg_extension where extname = 'pg_cron') then
    perform cron.schedule('kara-nightly-cleanup', '0 23 * * *', 'select private.nightly_cleanup(20)');
  end if;
end $$;

-- ============================================================
-- Version 7.2: "Other work" in the person's own words, and show times that follow the job's day
-- 1. When "Other work" is chosen, the worker or employer can type the work (2 to 30 letters,
--    no digits, @, :, /, < or >, so no phone numbers or links in public text).
-- 2. A job shows while its day is current: "today" 20 hours, "tomorrow" 44 hours, "this week"
--    7 days, counted from shown_at (when it was posted, or last shown again).
-- 3. The employer's phone can show an open job again once it has stopped showing ("Show it
--    again"): up to 10 times, within 30 days of posting. It counts as fresh from that moment.
-- ============================================================

create or replace function public.tidy_other_work(p text)
returns text
language sql
immutable
as $$
  select nullif(btrim(regexp_replace(coalesce(p, ''), '\s+', ' ', 'g')), '');
$$;

alter table public.workers add column if not exists other_work text;
alter table public.jobs add column if not exists other_work text;
alter table public.workers drop constraint if exists workers_other_work_check;
alter table public.workers add constraint workers_other_work_check
  check (other_work is null or (char_length(other_work) between 2 and 30 and other_work !~ '[0-9۰-۹٠-٩@:/<>]'));
alter table public.jobs drop constraint if exists jobs_other_work_check;
alter table public.jobs add constraint jobs_other_work_check
  check (other_work is null or (char_length(other_work) between 2 and 30 and other_work !~ '[0-9۰-۹٠-٩@:/<>]'));

-- When a job (last) went up, and how many times it has been shown
alter table public.jobs add column if not exists shown_at timestamptz;
update public.jobs set shown_at = created_at where shown_at is null;
alter table public.jobs alter column shown_at set default now();
alter table public.jobs alter column shown_at set not null;
alter table public.jobs add column if not exists times_shown int not null default 1;
create index if not exists jobs_open_shown on public.jobs (status, shown_at desc);

-- Tidy typed work; keep it only with "Other work"; a new job always starts fresh (nobody can post one dated ahead)
create or replace function public.jobs_tidy()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
begin
  new.other_work := public.tidy_other_work(new.other_work);
  if new.trade is distinct from 'other' then
    new.other_work := null;
  end if;
  if tg_op = 'INSERT' then
    new.shown_at := now();
    new.times_shown := 1;
  end if;
  return new;
end;
$$;
revoke execute on function public.jobs_tidy() from public, anon, authenticated;
drop trigger if exists jobs_tidy on public.jobs;
create trigger jobs_tidy before insert or update on public.jobs
  for each row execute function public.jobs_tidy();

create or replace function public.workers_tidy()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
begin
  new.other_work := public.tidy_other_work(new.other_work);
  if not ('other' = any (new.trades)) then
    new.other_work := null;
  end if;
  return new;
end;
$$;
revoke execute on function public.workers_tidy() from public, anon, authenticated;
drop trigger if exists workers_tidy on public.workers;
create trigger workers_tidy before insert or update on public.workers
  for each row execute function public.workers_tidy();

-- Until when a job shows
create or replace function public.job_showing_until(p_shown timestamptz, p_when text)
returns timestamptz
language sql
immutable
as $$
  select p_shown + case p_when when 'today' then interval '20 hours'
                               when 'tomorrow' then interval '44 hours'
                               else interval '7 days' end;
$$;
grant execute on function public.job_showing_until(timestamptz, text) to anon, authenticated;
grant execute on function public.tidy_other_work(text) to anon, authenticated;

-- The public sees open, unheld jobs while their day is current
grant select (other_work, shown_at) on public.jobs to anon;
drop policy if exists "public reads open jobs" on public.jobs;
create policy "public reads open jobs" on public.jobs
  for select to anon
  using (status = 'open' and not held and public.job_showing_until(shown_at, when_day) > now());

-- A job's number, on the same rule
create or replace function public.job_contact(p_job uuid, p_device text)
returns json
language plpgsql
security definer
set search_path = public
as $$
declare
  j record;
  v_dev text := left(nullif(p_device, ''), 64);
  v_ip text := public.client_ip_hash();
begin
  select id, employer_phone, contact_pref into j from public.jobs
   where id = p_job and status = 'open' and not held and public.job_showing_until(shown_at, when_day) > now();
  if not found then
    raise exception 'job_closed';
  end if;
  if (v_dev is not null and (select count(*) from public.contact_reveals
        where device = v_dev and created_at > now() - interval '1 hour') >= 40)
     or (select count(*) from public.contact_reveals
        where ip_hash = v_ip and created_at > now() - interval '1 hour') >= 3000 then
    raise exception 'too_many_views';
  end if;
  insert into public.contact_reveals (job_id, device, ip_hash) values (p_job, v_dev, v_ip);
  if random() < 0.02 then
    delete from public.contact_reveals where created_at < now() - interval '30 days';
  end if;
  return json_build_object('phone', j.employer_phone, 'pref', j.contact_pref);
end;
$$;
revoke all on function public.job_contact(uuid, text) from public;
grant execute on function public.job_contact(uuid, text) to anon, authenticated;

-- The employer's phone: its job's code, whether it is held, and whether it is still showing
create or replace function public.my_job(p_id uuid, p_token uuid)
returns json
language plpgsql
security definer
set search_path = public
as $$
declare
  j record;
  v_until timestamptz;
begin
  select id, contact_mode, calls_closed, job_no, status, held, hold_reason, when_day, shown_at, times_shown, created_at into j
    from public.jobs where id = p_id and owner_token = p_token;
  if not found then
    return null;
  end if;
  v_until := public.job_showing_until(j.shown_at, j.when_day);
  return json_build_object('contact_mode', j.contact_mode, 'calls_closed', j.calls_closed, 'ready', (select count(*) from public.job_ready r where r.job_id = j.id and r.answer is null), 'ready_all', (select count(*) from public.job_ready r where r.job_id = j.id), 'job_no', j.job_no, 'status', j.status, 'held', j.held, 'ask_side', j.held and coalesce(j.hold_reason, '') = 'maybe_worker',
    'when_day', j.when_day, 'shown_at', j.shown_at, 'showing_until', v_until,
    'showing', j.status = 'open' and v_until > now(),
    'can_show_again', j.status = 'open' and v_until <= now() and j.times_shown < 10
                      and j.created_at > now() - interval '30 days');
end;
$$;
revoke all on function public.my_job(uuid, uuid) from public;
grant execute on function public.my_job(uuid, uuid) to anon, authenticated;

-- "Show it again": only the employer's own phone, only once it has stopped showing
create or replace function public.show_my_job_again(p_id uuid, p_token uuid)
returns json
language plpgsql
security definer
set search_path = public
as $$
declare
  j record;
begin
  select id, status, employer_phone, when_day, shown_at, times_shown, created_at into j
    from public.jobs where id = p_id and owner_token = p_token
    for update;
  if not found or j.status <> 'open' then
    raise exception 'job_closed';
  end if;
  if exists (select 1 from public.blocked_phones where phone = j.employer_phone) then
    raise exception 'blocked_phone';
  end if;
  if public.job_showing_until(j.shown_at, j.when_day) > now() then
    raise exception 'still_showing';
  end if;
  if j.times_shown >= 10 or j.created_at <= now() - interval '30 days' then
    raise exception 'show_again_limit';
  end if;
  update public.jobs set shown_at = now(), times_shown = times_shown + 1 where id = p_id;
  return public.my_job(p_id, p_token);
end;
$$;
revoke all on function public.show_my_job_again(uuid, uuid) from public;
grant execute on function public.show_my_job_again(uuid, uuid) to anon, authenticated;

-- Registration, now with the typed "other work"
drop function if exists public.register_worker2(text, text, text[], text, text, text, text, boolean, uuid);
create or replace function public.register_worker2(p_name text, p_phone text, p_trades text[], p_area text, p_source text,
  p_lang text, p_device text, p_listed boolean, p_token uuid, p_other_work text default null)
returns bigint
language plpgsql
security definer
set search_path = public
as $$
declare
  v bigint;
  v_other text := public.tidy_other_work(p_other_work);
begin
  if v_other is not null and (char_length(v_other) not between 2 and 30 or v_other ~ '[0-9۰-۹٠-٩@:/<>]') then
    raise exception 'bad_other_work';
  end if;
  v := public.register_worker(p_name, p_phone, p_trades, p_area, p_source, p_lang, p_device);
  update public.workers set listed = coalesce(p_listed, false), owner_token = p_token, last_active = now(),
         other_work = v_other
   where member_no = v;
  return v;
end;
$$;
revoke all on function public.register_worker2(text, text, text[], text, text, text, text, boolean, uuid, text) from public;
grant execute on function public.register_worker2(text, text, text[], text, text, text, text, boolean, uuid, text) to anon, authenticated;

-- The public list of workers, now with the typed "other work"
drop function if exists public.list_workers(text, text);
create or replace function public.list_workers(p_trade text default null, p_area text default null)
returns table (id uuid, name text, trades text[], area text, joined timestamptz, last_active timestamptz, other_work text)
language sql
stable
security definer
set search_path = public
as $$
  select w.id, w.name, w.trades, w.area, w.created_at, w.last_active, w.other_work
    from public.workers w
   where w.listed and w.active and w.last_active > now() - (select private.worker_show())
     and (coalesce(p_trade, '') = '' or p_trade = any (w.trades))
     and (coalesce(p_area, '') = '' or w.area = p_area)
   order by (w.last_active > now() - interval '30 days') desc, w.last_viewed_at asc nulls first, w.last_active desc
   limit 100;
$$;
revoke all on function public.list_workers(text, text) from public;
grant execute on function public.list_workers(text, text) to anon, authenticated;

-- The worker's own phone: now also sees their kinds of work, and can add or change the typed "other work"
create or replace function public.my_worker(p_token uuid)
returns json
language plpgsql
security definer
set search_path = public
as $$
declare
  w record;
begin
  select member_no, listed, active, last_active, trades, other_work into w from public.workers where owner_token = p_token;
  if not found then
    return null;
  end if;
  return json_build_object('member_no', w.member_no, 'listed', w.listed, 'active', w.active, 'last_active', w.last_active,
    'trades', w.trades, 'other_work', w.other_work);
end;
$$;
revoke all on function public.my_worker(uuid) from public;
grant execute on function public.my_worker(uuid) to anon, authenticated;

drop function if exists public.update_my_worker(uuid, boolean);
-- p_other_work: null = leave as it is; empty = clear it
create or replace function public.update_my_worker(p_token uuid, p_listed boolean, p_other_work text default null)
returns json
language plpgsql
security definer
set search_path = public
as $$
declare
  v_other text := public.tidy_other_work(p_other_work);
  w record;
begin
  if v_other is not null and (char_length(v_other) not between 2 and 30 or v_other ~ '[0-9۰-۹٠-٩@:/<>]') then
    raise exception 'bad_other_work';
  end if;
  update public.workers
     set listed = coalesce(p_listed, listed), last_active = now(),
         other_work = case when p_other_work is null then other_work else v_other end
   where owner_token = p_token;
  if not found then
    return null;
  end if;
  return public.my_worker(p_token);
end;
$$;
revoke all on function public.update_my_worker(uuid, boolean, text) from public;
grant execute on function public.update_my_worker(uuid, boolean, text) to anon, authenticated;


-- ============================================================
-- Version 7.3: launch settings (one line each to change later, in the SQL editor)
--   hold_new_employers: 'off' = every job goes live as soon as it is posted (owner's choice, 12 Dec 2026);
--     'on' = a new number's first job waits for the team ("new employers checked first", version 5.1).
--     To switch it back on:  update private.settings set value = 'on' where key = 'hold_new_employers';
--   min_show_days: every job shows at least this many days. Owner's choice (19 Dec 2026): '60', so a job shows until it is
--     filled or removed, up to the 60 days after which the nightly clean-up removes the employer's details. '0' = only the job's own day
--     (today 20 h, tomorrow 44 h, this week 7 days).
--     To change it:  update private.settings set value = '0' where key = 'min_show_days';
-- Re-running this file never overwrites a value the owner has changed.
-- ============================================================
insert into private.settings (key, value) values ('hold_new_employers', 'off') on conflict (key) do nothing;
insert into private.settings (key, value) values ('min_show_days', '60') on conflict (key) do nothing;

create or replace function private.setting(p_key text)
returns text
language sql
stable
security definer
set search_path = public
as $$
  select value from private.settings where key = p_key;
$$;
revoke all on function private.setting(text) from public, anon, authenticated;

-- New employers checked first, only while the switch is on
create or replace function public.jobs_hold_new_numbers()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
begin
  if coalesce(private.setting('hold_new_employers'), 'off') <> 'on' then
    new.held := false;
    return new;
  end if;
  new.held := not (
    exists (select 1 from public.jobs where employer_phone = new.employer_phone and verified)
    or exists (select 1 from public.verified_employers where phone = new.employer_phone)
    or exists (select 1 from private.trusted_phones where print = private.phone_print(new.employer_phone))
  );
  return new;
end;
$$;
revoke execute on function public.jobs_hold_new_numbers() from public, anon, authenticated;

-- With the switch off, jobs still waiting go live now, counted from now (they were never shown)
update public.jobs set held = false, shown_at = now()
 where held and status = 'open' and coalesce(to_jsonb(jobs) ->> 'hold_reason', '') <> 'paused' and coalesce(private.setting('hold_new_employers'), 'off') <> 'on';   -- 8.27: a job its employer paused stays paused

-- Until when a job shows: its own day, but at least min_show_days
create or replace function public.job_showing_until(p_shown timestamptz, p_when text)
returns timestamptz
language sql
stable
security definer
set search_path = public
as $$
  select p_shown + greatest(
    case p_when when 'today' then interval '20 hours' when 'tomorrow' then interval '44 hours' else interval '7 days' end,
    make_interval(days => coalesce(nullif(regexp_replace(coalesce(private.setting('min_show_days'), '0'), '\D', '', 'g'), '')::int, 0)));
$$;
grant execute on function public.job_showing_until(timestamptz, text) to anon, authenticated;

-- ============================================================
-- Version 8.1: voice notes (record instead of typing, or as well)
-- A note is up to 30 seconds and 180 KB, kept in the database (no separate storage, no keys).
-- It is added through add_voice_note (limits per phone and per connection), linked from a job
-- (jobs.voice_id) or a worker profile (workers.voice_id), and played through get_voice_note,
-- which only answers for notes on jobs and profiles that are shown publicly (or for the team).
-- The nightly clean-up removes notes from 60-day-old jobs and any note nothing links to.
-- ============================================================
create table if not exists public.voice_notes (
  id uuid primary key default gen_random_uuid(),
  created_at timestamptz not null default now(),
  mime text not null check (mime in ('audio/webm', 'audio/ogg', 'audio/mp4', 'audio/aac', 'audio/mpeg')),
  seconds int not null check (seconds between 1 and 30),
  data bytea not null check (octet_length(data) between 200 and 180000),
  device text,
  ip_hash text
);
alter table public.voice_notes enable row level security;
revoke all on public.voice_notes from public, anon, authenticated;
create index if not exists voice_notes_recent on public.voice_notes (created_at);

alter table public.jobs add column if not exists voice_id uuid;
alter table public.workers add column if not exists voice_id uuid;
alter table public.jobs drop constraint if exists jobs_voice_fk;
alter table public.jobs add constraint jobs_voice_fk foreign key (voice_id) references public.voice_notes (id) on delete set null;
alter table public.workers drop constraint if exists workers_voice_fk;
alter table public.workers add constraint workers_voice_fk foreign key (voice_id) references public.voice_notes (id) on delete set null;
create index if not exists jobs_voice on public.jobs (voice_id) where voice_id is not null;
create index if not exists workers_voice on public.workers (voice_id) where voice_id is not null;
grant select (voice_id) on public.jobs to anon;

create or replace function public.add_voice_note(p_data text, p_mime text, p_seconds int, p_device text default null)
returns uuid
language plpgsql
security definer
set search_path = public
as $$
declare
  v bytea;
  v_mime text := lower(split_part(coalesce(p_mime, ''), ';', 1));
  v_dev text := left(nullif(p_device, ''), 64);
  v_ip text := public.client_ip_hash();
  v_id uuid;
begin
  begin
    v := decode(coalesce(p_data, ''), 'base64');
  exception when others then
    raise exception 'bad_voice';
  end;
  if v_mime not in ('audio/webm', 'audio/ogg', 'audio/mp4', 'audio/aac', 'audio/mpeg')
     or p_seconds is null or p_seconds < 1 or p_seconds > 30
     or octet_length(v) < 200 or octet_length(v) > 180000 then
    raise exception 'bad_voice';
  end if;
  if (v_dev is not null and (select count(*) from public.voice_notes
        where device = v_dev and created_at > now() - interval '1 hour') >= 10)
     or (select count(*) from public.voice_notes
        where ip_hash = v_ip and created_at > now() - interval '1 hour') >= 300 then
    raise exception 'too_many_voice';
  end if;
  insert into public.voice_notes (mime, seconds, data, device, ip_hash)
    values (v_mime, p_seconds, v, v_dev, v_ip) returning id into v_id;
  return v_id;
end;
$$;
revoke all on function public.add_voice_note(text, text, int, text) from public;
grant execute on function public.add_voice_note(text, text, int, text) to anon, authenticated;

create or replace function public.get_voice_note(p_id uuid)
returns json
language sql
stable
security definer
set search_path = public
as $$
  select json_build_object('mime', n.mime, 'seconds', n.seconds, 'data', encode(n.data, 'base64'))
    from public.voice_notes n
   where n.id = p_id
     and (exists (select 1 from public.jobs j where j.voice_id = n.id and j.status = 'open' and not j.held
                    and public.job_showing_until(j.shown_at, j.when_day) > now())
          or exists (select 1 from public.workers w where w.voice_id = n.id and w.listed and w.active
                    and w.last_active > now() - (select private.worker_show()))
          or private.is_admin());
$$;
revoke all on function public.get_voice_note(uuid) from public;
grant execute on function public.get_voice_note(uuid) to anon, authenticated;

-- Registration, now with an optional voice note
drop function if exists public.register_worker2(text, text, text[], text, text, text, text, boolean, uuid, text);
create or replace function public.register_worker2(p_name text, p_phone text, p_trades text[], p_area text, p_source text,
  p_lang text, p_device text, p_listed boolean, p_token uuid, p_other_work text default null, p_voice_id uuid default null)
returns bigint
language plpgsql
security definer
set search_path = public
as $$
declare
  v bigint;
  v_other text := public.tidy_other_work(p_other_work);
begin
  if v_other is not null and (char_length(v_other) not between 2 and 30 or v_other ~ '[0-9۰-۹٠-٩@:/<>]') then
    raise exception 'bad_other_work';
  end if;
  if p_voice_id is not null and not exists (select 1 from public.voice_notes where id = p_voice_id) then
    raise exception 'bad_voice';
  end if;
  v := public.register_worker(p_name, p_phone, p_trades, p_area, p_source, p_lang, p_device);
  update public.workers set listed = coalesce(p_listed, false), owner_token = p_token, last_active = now(),
         other_work = v_other, voice_id = p_voice_id
   where member_no = v;
  return v;
end;
$$;
revoke all on function public.register_worker2(text, text, text[], text, text, text, text, boolean, uuid, text, uuid) from public;
grant execute on function public.register_worker2(text, text, text[], text, text, text, text, boolean, uuid, text, uuid) to anon, authenticated;

drop function if exists public.list_workers(text, text);
create or replace function public.list_workers(p_trade text default null, p_area text default null)
returns table (id uuid, name text, trades text[], area text, joined timestamptz, last_active timestamptz, other_work text, voice_id uuid)
language sql
stable
security definer
set search_path = public
as $$
  select w.id, w.name, w.trades, w.area, w.created_at, w.last_active, w.other_work, w.voice_id
    from public.workers w
   where w.listed and w.active and w.last_active > now() - (select private.worker_show())
     and (coalesce(p_trade, '') = '' or p_trade = any (w.trades))
     and (coalesce(p_area, '') = '' or w.area = p_area)
   order by (w.last_active > now() - interval '30 days') desc, w.last_viewed_at asc nulls first, w.last_active desc
   limit 100;
$$;
revoke all on function public.list_workers(text, text) from public;
grant execute on function public.list_workers(text, text) to anon, authenticated;

create or replace function public.my_worker(p_token uuid)
returns json
language plpgsql
security definer
set search_path = public
as $$
declare
  w record;
begin
  select member_no, listed, active, last_active, trades, other_work, voice_id into w from public.workers where owner_token = p_token;
  if not found then
    return null;
  end if;
  return json_build_object('member_no', w.member_no, 'listed', w.listed, 'active', w.active, 'last_active', w.last_active,
    'trades', w.trades, 'other_work', w.other_work, 'voice_id', w.voice_id);
end;
$$;
revoke all on function public.my_worker(uuid) from public;
grant execute on function public.my_worker(uuid) to anon, authenticated;

drop function if exists public.update_my_worker(uuid, boolean, text);
-- p_other_work / p_voice: null = leave as it is; empty = clear it
create or replace function public.update_my_worker(p_token uuid, p_listed boolean, p_other_work text default null, p_voice text default null)
returns json
language plpgsql
security definer
set search_path = public
as $$
declare
  v_other text := public.tidy_other_work(p_other_work);
  v_voice uuid;
begin
  if v_other is not null and (char_length(v_other) not between 2 and 30 or v_other ~ '[0-9۰-۹٠-٩@:/<>]') then
    raise exception 'bad_other_work';
  end if;
  if nullif(p_voice, '') is not null then
    begin
      v_voice := p_voice::uuid;
    exception when others then
      raise exception 'bad_voice';
    end;
    if not exists (select 1 from public.voice_notes where id = v_voice) then
      raise exception 'bad_voice';
    end if;
  end if;
  update public.workers
     set listed = coalesce(p_listed, listed), last_active = now(),
         other_work = case when p_other_work is null then other_work else v_other end,
         voice_id = case when p_voice is null then voice_id when p_voice = '' then null else v_voice end
   where owner_token = p_token;
  if not found then
    return null;
  end if;
  return public.my_worker(p_token);
end;
$$;
revoke all on function public.update_my_worker(uuid, boolean, text, text) from public;
grant execute on function public.update_my_worker(uuid, boolean, text, text) to anon, authenticated;

-- ============================================================
-- Version 8.4: stronger worker profiles (owner's choice, 19 Dec 2026)
-- All optional for the worker: years of experience, one line about their work (no numbers or links),
-- whether they have their own tools (for drivers: their own vehicle), and one photo of their work.
-- A work photo is kept in the database like a voice note (up to 250 KB, JPEG or WebP, no keys) and shows
-- publicly only after the team approves it. The team can also mark a worker "Kara has talked to them"
-- (kara_checked_at) after a real conversation, for example on WhatsApp. The public list shows the
-- approved photo, the badge and the new details; nothing else about the worker becomes public.
-- ============================================================
alter table public.workers add column if not exists experience text;
alter table public.workers drop constraint if exists workers_experience_check;
alter table public.workers add constraint workers_experience_check check (experience in ('lt1', 'y1_3', 'y3_10', 'y10p'));
alter table public.workers add column if not exists intro text;
alter table public.workers drop constraint if exists workers_intro_check;
alter table public.workers add constraint workers_intro_check check (char_length(intro) between 2 and 80 and intro !~ '[0-9۰-۹٠-٩@:/<>]');
alter table public.workers add column if not exists own_tools boolean;
alter table public.workers add column if not exists kara_checked_at timestamptz;
alter table public.workers add column if not exists photo_id uuid;

create table if not exists public.work_photos (
  id uuid primary key default gen_random_uuid(),
  created_at timestamptz not null default now(),
  mime text not null check (mime in ('image/jpeg', 'image/webp')),
  data bytea not null check (octet_length(data) between 1000 and 250000),
  approved boolean not null default false,
  device text,
  ip_hash text
);
alter table public.work_photos enable row level security;
revoke all on public.work_photos from public, anon, authenticated;
grant select (id, created_at, mime, approved) on public.work_photos to authenticated;
grant update (approved) on public.work_photos to authenticated;
drop policy if exists "team reads work photos" on public.work_photos;
create policy "team reads work photos" on public.work_photos for select to authenticated using (private.is_admin());
drop policy if exists "team approves work photos" on public.work_photos;
create policy "team approves work photos" on public.work_photos for update to authenticated using (private.is_admin()) with check (private.is_admin());
create index if not exists work_photos_recent on public.work_photos (created_at);
alter table public.workers drop constraint if exists workers_photo_fk;
alter table public.workers add constraint workers_photo_fk foreign key (photo_id) references public.work_photos (id) on delete set null;
create index if not exists workers_photo on public.workers (photo_id) where photo_id is not null;

-- A new photo: anyone may add one (limits per phone and per connection); it shows nowhere until a worker links it and the team approves it
create or replace function public.add_work_photo(p_data text, p_mime text, p_device text default null)
returns uuid
language plpgsql
security definer
set search_path = public
as $$
declare
  v bytea;
  v_mime text := lower(split_part(coalesce(p_mime, ''), ';', 1));
  v_dev text := left(nullif(p_device, ''), 64);
  v_ip text := public.client_ip_hash();
  v_id uuid;
begin
  begin
    v := decode(coalesce(p_data, ''), 'base64');
  exception when others then
    raise exception 'bad_photo';
  end;
  if v_mime not in ('image/jpeg', 'image/webp') or octet_length(v) < 1000 or octet_length(v) > 250000 then
    raise exception 'bad_photo';
  end if;
  -- the bytes must really be a JPEG or WebP picture
  if not ((v_mime = 'image/jpeg' and substring(v from 1 for 3) = '\xffd8ff'::bytea)
       or (v_mime = 'image/webp' and substring(v from 1 for 4) = '\x52494646'::bytea and substring(v from 9 for 4) = '\x57454250'::bytea)) then
    raise exception 'bad_photo';
  end if;
  if (v_dev is not null and (select count(*) from public.work_photos
        where device = v_dev and created_at > now() - interval '1 hour') >= 6)
     or (select count(*) from public.work_photos
        where ip_hash = v_ip and created_at > now() - interval '1 hour') >= 200 then
    raise exception 'too_many_photos';
  end if;
  insert into public.work_photos (mime, data, device, ip_hash) values (v_mime, v, v_dev, v_ip) returning id into v_id;
  return v_id;
end;
$$;
revoke all on function public.add_work_photo(text, text, text) from public;
grant execute on function public.add_work_photo(text, text, text) to anon, authenticated;

-- Showing a photo: only an approved photo on a worker who is shown publicly (or any photo, for the team)
create or replace function public.get_work_photo(p_id uuid)
returns json
language sql
stable
security definer
set search_path = public
as $$
  select json_build_object('mime', p.mime, 'data', encode(p.data, 'base64'))
    from public.work_photos p
   where p.id = p_id
     and ((p.approved and exists (select 1 from public.workers w where w.photo_id = p.id and w.listed and w.active
                                   and w.last_active > now() - (select private.worker_show())))
          or private.is_admin());
$$;
revoke all on function public.get_work_photo(uuid) from public;
grant execute on function public.get_work_photo(uuid) to anon, authenticated;

-- A photo a worker may link: new (under 2 hours), not yet approved, and not on anyone's profile
create or replace function private.photo_linkable(p_id uuid)
returns boolean
language sql
stable
security definer
set search_path = public
as $$
  select exists (select 1 from public.work_photos p where p.id = p_id and not p.approved and p.created_at > now() - interval '2 hours')
     and not exists (select 1 from public.workers w where w.photo_id = p_id);
$$;
revoke all on function private.photo_linkable(uuid) from public, anon, authenticated;

drop function if exists public.register_worker2(text, text, text[], text, text, text, text, boolean, uuid, text, uuid);
create or replace function public.register_worker2(p_name text, p_phone text, p_trades text[], p_area text, p_source text,
  p_lang text, p_device text, p_listed boolean, p_token uuid, p_other_work text default null, p_voice_id uuid default null,
  p_experience text default null, p_intro text default null, p_own_tools boolean default null, p_photo_id uuid default null)
returns bigint
language plpgsql
security definer
set search_path = public
as $$
declare
  v bigint;
  v_other text := public.tidy_other_work(p_other_work);
  v_intro text := public.tidy_other_work(p_intro);
begin
  if v_other is not null and (char_length(v_other) not between 2 and 30 or v_other ~ '[0-9۰-۹٠-٩@:/<>]') then
    raise exception 'bad_other_work';
  end if;
  if p_voice_id is not null and not exists (select 1 from public.voice_notes where id = p_voice_id) then
    raise exception 'bad_voice';
  end if;
  if p_experience is not null and p_experience not in ('lt1', 'y1_3', 'y3_10', 'y10p') then
    raise exception 'bad_experience';
  end if;
  if v_intro is not null and (char_length(v_intro) not between 2 and 80 or v_intro ~ '[0-9۰-۹٠-٩@:/<>]') then
    raise exception 'bad_intro';
  end if;
  if p_photo_id is not null and not private.photo_linkable(p_photo_id) then
    raise exception 'bad_photo';
  end if;
  v := public.register_worker(p_name, p_phone, p_trades, p_area, p_source, p_lang, p_device);
  update public.workers set listed = coalesce(p_listed, false), owner_token = p_token, last_active = now(),
         other_work = v_other, voice_id = p_voice_id,
         experience = p_experience, intro = v_intro, own_tools = p_own_tools, photo_id = p_photo_id
   where member_no = v;
  return v;
end;
$$;
revoke all on function public.register_worker2(text, text, text[], text, text, text, text, boolean, uuid, text, uuid, text, text, boolean, uuid) from public;
grant execute on function public.register_worker2(text, text, text[], text, text, text, text, boolean, uuid, text, uuid, text, text, boolean, uuid) to anon, authenticated;

drop function if exists public.list_workers(text, text);
create or replace function public.list_workers(p_trade text default null, p_area text default null)
returns table (id uuid, name text, trades text[], area text, joined timestamptz, last_active timestamptz, other_work text, voice_id uuid,
               experience text, intro text, own_tools boolean, kara_checked boolean, photo_id uuid)
language sql
stable
security definer
set search_path = public
as $$
  select w.id, w.name, w.trades, w.area, w.created_at, w.last_active, w.other_work, w.voice_id,
         w.experience, w.intro, w.own_tools, w.kara_checked_at is not null,
         case when exists (select 1 from public.work_photos p where p.id = w.photo_id and p.approved) then w.photo_id end
    from public.workers w
   where w.listed and w.active and w.last_active > now() - (select private.worker_show())
     and (coalesce(p_trade, '') = '' or p_trade = any (w.trades))
     and (coalesce(p_area, '') = '' or w.area = p_area)
   order by (w.last_active > now() - interval '30 days') desc, w.last_viewed_at asc nulls first, w.last_active desc
   limit 100;
$$;
revoke all on function public.list_workers(text, text) from public;
grant execute on function public.list_workers(text, text) to anon, authenticated;

create or replace function public.my_worker(p_token uuid)
returns json
language plpgsql
security definer
set search_path = public
as $$
declare
  w record;
begin
  select member_no, listed, active, last_active, trades, other_work, voice_id, experience, intro, own_tools, kara_checked_at, photo_id
    into w from public.workers where owner_token = p_token;
  if not found then
    return null;
  end if;
  return json_build_object('member_no', w.member_no, 'listed', w.listed, 'active', w.active, 'last_active', w.last_active,
    'trades', w.trades, 'other_work', w.other_work, 'voice_id', w.voice_id,
    'experience', w.experience, 'intro', w.intro, 'own_tools', w.own_tools, 'kara_checked', w.kara_checked_at is not null,
    'photo_id', w.photo_id, 'photo_approved', coalesce((select p.approved from public.work_photos p where p.id = w.photo_id), false));
end;
$$;
revoke all on function public.my_worker(uuid) from public;
grant execute on function public.my_worker(uuid) to anon, authenticated;

drop function if exists public.update_my_worker(uuid, boolean, text, text);
-- Every p_ value: null = leave as it is; '' = clear it. p_own_tools is 'yes' or 'no'; p_photo is a new photo's id.
create or replace function public.update_my_worker(p_token uuid, p_listed boolean, p_other_work text default null, p_voice text default null,
  p_experience text default null, p_intro text default null, p_own_tools text default null, p_photo text default null)
returns json
language plpgsql
security definer
set search_path = public
as $$
declare
  v_other text := public.tidy_other_work(p_other_work);
  v_intro text := public.tidy_other_work(p_intro);
  v_voice uuid;
  v_photo uuid;
begin
  if v_other is not null and (char_length(v_other) not between 2 and 30 or v_other ~ '[0-9۰-۹٠-٩@:/<>]') then
    raise exception 'bad_other_work';
  end if;
  if nullif(p_voice, '') is not null then
    begin
      v_voice := p_voice::uuid;
    exception when others then
      raise exception 'bad_voice';
    end;
    if not exists (select 1 from public.voice_notes where id = v_voice) then
      raise exception 'bad_voice';
    end if;
  end if;
  if nullif(p_experience, '') is not null and p_experience not in ('lt1', 'y1_3', 'y3_10', 'y10p') then
    raise exception 'bad_experience';
  end if;
  if v_intro is not null and (char_length(v_intro) not between 2 and 80 or v_intro ~ '[0-9۰-۹٠-٩@:/<>]') then
    raise exception 'bad_intro';
  end if;
  if p_own_tools is not null and p_own_tools not in ('', 'yes', 'no') then
    raise exception 'bad_tools';
  end if;
  if nullif(p_photo, '') is not null then
    begin
      v_photo := p_photo::uuid;
    exception when others then
      raise exception 'bad_photo';
    end;
    if not private.photo_linkable(v_photo) then
      raise exception 'bad_photo';
    end if;
  end if;
  update public.workers
     set listed = coalesce(p_listed, listed), last_active = now(),
         other_work = case when p_other_work is null then other_work else v_other end,
         voice_id = case when p_voice is null then voice_id when p_voice = '' then null else v_voice end,
         experience = case when p_experience is null then experience else nullif(p_experience, '') end,
         intro = case when p_intro is null then intro else v_intro end,
         own_tools = case when p_own_tools is null then own_tools when p_own_tools = '' then null else p_own_tools = 'yes' end,
         photo_id = case when p_photo is null then photo_id when p_photo = '' then null else v_photo end
   where owner_token = p_token;
  if not found then
    return null;
  end if;
  return public.my_worker(p_token);
end;
$$;
revoke all on function public.update_my_worker(uuid, boolean, text, text, text, text, text, text) from public;
grant execute on function public.update_my_worker(uuid, boolean, text, text, text, text, text, text) to anon, authenticated;



-- =====================================================================
-- Version 8.6 (20 Dec 2026): Kara for all of Afghanistan
-- Every job and worker has a province (everything before 8.6 is Kabul). The area is a Kabul area,
-- a district code from the app's list, the provincial capital ('<province>-city'), or 'other' with
-- the person's own words in area_other. Workers can answer "did you find work?" from their phone.
-- =====================================================================
alter table public.jobs add column if not exists province text not null default 'kabul';
alter table public.jobs add column if not exists area_other text;
alter table public.workers add column if not exists province text not null default 'kabul';
alter table public.workers add column if not exists area_other text;
alter table public.jobs drop constraint if exists jobs_province_check;
alter table public.jobs add constraint jobs_province_check check (province in ('kabul', 'herat', 'balkh', 'kandahar', 'nangarhar', 'kunduz', 'badakhshan', 'badghis', 'baghlan', 'bamyan', 'daykundi', 'farah', 'faryab', 'ghazni', 'ghor', 'helmand', 'jowzjan', 'kapisa', 'khost', 'kunar', 'laghman', 'logar', 'nimruz', 'nuristan', 'paktika', 'paktia', 'panjshir', 'parwan', 'samangan', 'sarepol', 'takhar', 'uruzgan', 'wardak', 'zabul'));
alter table public.workers drop constraint if exists workers_province_check;
alter table public.workers add constraint workers_province_check check (province in ('kabul', 'herat', 'balkh', 'kandahar', 'nangarhar', 'kunduz', 'badakhshan', 'badghis', 'baghlan', 'bamyan', 'daykundi', 'farah', 'faryab', 'ghazni', 'ghor', 'helmand', 'jowzjan', 'kapisa', 'khost', 'kunar', 'laghman', 'logar', 'nimruz', 'nuristan', 'paktika', 'paktia', 'panjshir', 'parwan', 'samangan', 'sarepol', 'takhar', 'uruzgan', 'wardak', 'zabul'));
alter table public.jobs drop constraint if exists jobs_area_other_check;
alter table public.jobs add constraint jobs_area_other_check
  check (area_other is null or (char_length(area_other) between 2 and 40 and area_other !~ '[0-9۰-۹٠-٩@:/<>]'));
alter table public.workers drop constraint if exists workers_area_other_check;
alter table public.workers add constraint workers_area_other_check
  check (area_other is null or (char_length(area_other) between 2 and 40 and area_other !~ '[0-9۰-۹٠-٩@:/<>]'));
grant select (province, area_other) on public.jobs to anon;
create index if not exists jobs_province_idx on public.jobs (province) where status = 'open';
create index if not exists workers_province_idx on public.workers (province) where listed and active;

drop function if exists public.register_worker2(text, text, text[], text, text, text, text, boolean, uuid, text, uuid, text, text, boolean, uuid);
create or replace function public.register_worker2(p_name text, p_phone text, p_trades text[], p_area text, p_source text,
  p_lang text, p_device text, p_listed boolean, p_token uuid, p_other_work text default null, p_voice_id uuid default null,
  p_experience text default null, p_intro text default null, p_own_tools boolean default null, p_photo_id uuid default null,
  p_province text default 'kabul', p_area_other text default null)
returns bigint
language plpgsql
security definer
set search_path = public
as $$
declare
  v bigint;
  v_other text := public.tidy_other_work(p_other_work);
  v_intro text := public.tidy_other_work(p_intro);
  v_place text := public.tidy_other_work(p_area_other);
  v_prov text := coalesce(nullif(p_province, ''), 'kabul');
begin
  if v_prov not in ('kabul', 'herat', 'balkh', 'kandahar', 'nangarhar', 'kunduz', 'badakhshan', 'badghis', 'baghlan', 'bamyan', 'daykundi', 'farah', 'faryab', 'ghazni', 'ghor', 'helmand', 'jowzjan', 'kapisa', 'khost', 'kunar', 'laghman', 'logar', 'nimruz', 'nuristan', 'paktika', 'paktia', 'panjshir', 'parwan', 'samangan', 'sarepol', 'takhar', 'uruzgan', 'wardak', 'zabul') then
    raise exception 'bad_province';
  end if;
  if p_area = 'other' and (v_place is null or char_length(v_place) not between 2 and 40 or v_place ~ '[0-9۰-۹٠-٩@:/<>]') then
    raise exception 'bad_area_other';
  end if;
  if v_other is not null and (char_length(v_other) not between 2 and 30 or v_other ~ '[0-9۰-۹٠-٩@:/<>]') then
    raise exception 'bad_other_work';
  end if;
  if p_voice_id is not null and not exists (select 1 from public.voice_notes where id = p_voice_id) then
    raise exception 'bad_voice';
  end if;
  if p_experience is not null and p_experience not in ('lt1', 'y1_3', 'y3_10', 'y10p') then
    raise exception 'bad_experience';
  end if;
  if v_intro is not null and (char_length(v_intro) not between 2 and 80 or v_intro ~ '[0-9۰-۹٠-٩@:/<>]') then
    raise exception 'bad_intro';
  end if;
  if p_photo_id is not null and not private.photo_linkable(p_photo_id) then
    raise exception 'bad_photo';
  end if;
  v := public.register_worker(p_name, p_phone, p_trades, p_area, p_source, p_lang, p_device);
  update public.workers set listed = coalesce(p_listed, false), owner_token = p_token, last_active = now(),
         other_work = v_other, voice_id = p_voice_id,
         experience = p_experience, intro = v_intro, own_tools = p_own_tools, photo_id = p_photo_id,
         province = v_prov, area_other = case when p_area = 'other' then v_place end
   where member_no = v;
  return v;
end;
$$;
revoke all on function public.register_worker2(text, text, text[], text, text, text, text, boolean, uuid, text, uuid, text, text, boolean, uuid, text, text) from public;
grant execute on function public.register_worker2(text, text, text[], text, text, text, text, boolean, uuid, text, uuid, text, text, boolean, uuid, text, text) to anon, authenticated;

drop function if exists public.list_workers(text, text);
drop function if exists public.list_workers(text, text, text);
create or replace function public.list_workers(p_trade text default null, p_area text default null, p_province text default null)
returns table (id uuid, name text, trades text[], area text, joined timestamptz, last_active timestamptz, other_work text, voice_id uuid,
               experience text, intro text, own_tools boolean, kara_checked boolean, photo_id uuid, province text, area_other text)
language sql
stable
security definer
set search_path = public
as $$
  select w.id, w.name, w.trades, w.area, w.created_at, w.last_active, w.other_work, w.voice_id,
         w.experience, w.intro, w.own_tools, w.kara_checked_at is not null,
         case when exists (select 1 from public.work_photos p where p.id = w.photo_id and p.approved) then w.photo_id end,
         w.province, w.area_other
    from public.workers w
   where w.listed and w.active and w.last_active > now() - (select private.worker_show())
     and (coalesce(p_trade, '') = '' or p_trade = any (w.trades))
     and (coalesce(p_area, '') = '' or w.area = p_area)
     and (coalesce(p_province, '') = '' or w.province = p_province)
   order by (w.last_active > now() - interval '30 days') desc, w.last_viewed_at asc nulls first, w.last_active desc
   limit 200;
$$;
revoke all on function public.list_workers(text, text, text) from public;
grant execute on function public.list_workers(text, text, text) to anon, authenticated;

create or replace function public.my_worker(p_token uuid)
returns json
language plpgsql
security definer
set search_path = public
as $$
declare
  w record;
begin
  select member_no, listed, active, last_active, created_at, trades, other_work, voice_id, experience, intro, own_tools, kara_checked_at, photo_id,
         name, province, area, area_other, wage_want, free_days, number_doubt_at, phone
    into w from public.workers where owner_token = p_token;
  if not found then
    return null;
  end if;
  return json_build_object('member_no', w.member_no, 'listed', w.listed, 'active', w.active, 'last_active', w.last_active,
    'created_at', w.created_at, 'name', w.name, 'province', w.province, 'area', w.area, 'area_other', w.area_other,
    'trades', w.trades, 'other_work', w.other_work, 'voice_id', w.voice_id,
    'experience', w.experience, 'intro', w.intro, 'own_tools', w.own_tools, 'kara_checked', w.kara_checked_at is not null,
    'wage', w.wage_want, 'days', w.free_days, 'doubt', w.number_doubt_at is not null, 'phone', case when w.number_doubt_at is not null then w.phone end,   -- 8.33: the number only comes back to its owner, and only to check it
    'photo_id', w.photo_id, 'photo_approved', coalesce((select p.approved from public.work_photos p where p.id = w.photo_id), false));
end;
$$;
revoke all on function public.my_worker(uuid) from public;
grant execute on function public.my_worker(uuid) to anon, authenticated;

-- "Did you find work through Kara?" One tap from the worker's own phone (their token); kept for counting only.
create table if not exists public.worker_answers (
  id bigserial primary key,
  worker_id uuid not null references public.workers (id) on delete cascade,
  answer text not null check (answer in ('found_here', 'found_elsewhere', 'still_looking')),
  created_at timestamptz not null default now()
);
alter table public.worker_answers enable row level security;
revoke all on public.worker_answers from anon, authenticated;

create or replace function public.answer_worker_followup(p_token uuid, p_answer text)
returns json
language plpgsql
security definer
set search_path = public
as $$
declare
  v uuid;
begin
  if p_answer not in ('found_here', 'found_elsewhere', 'still_looking') then
    raise exception 'bad_answer';
  end if;
  select id into v from public.workers where owner_token = p_token;
  if not found then
    return null;
  end if;
  -- one answer a day is plenty; answering keeps the worker active on the list
  if not exists (select 1 from public.worker_answers where worker_id = v and created_at > now() - interval '1 day') then
    insert into public.worker_answers (worker_id, answer) values (v, p_answer);
  end if;
  update public.workers set last_active = now() where id = v;
  return public.my_worker(p_token);
end;
$$;
revoke all on function public.answer_worker_followup(uuid, text) from public;
grant execute on function public.answer_worker_followup(uuid, text) to anon, authenticated;

-- Counts for the team view (owners and team only): answers so far, and people by province.
create or replace function public.team_followup_counts()
returns json
language plpgsql
stable
security definer
set search_path = public
as $$
begin
  if not private.is_admin() then
    raise exception 'not_team';
  end if;
  return json_build_object(
    'workers', (select coalesce(json_object_agg(answer, n), '{}'::json) from (select answer, count(*) n from public.worker_answers group by answer) a),
    'jobs', (select coalesce(json_object_agg(outcome, n), '{}'::json) from (select outcome, count(*) n from public.jobs where outcome is not null group by outcome) b),
    'workers_by_province', (select coalesce(json_object_agg(province, n), '{}'::json) from (select province, count(*) n from public.workers group by province) c),
    'jobs_by_province', (select coalesce(json_object_agg(province, n), '{}'::json) from (select province, count(*) n from public.jobs group by province) d));
end;
$$;
revoke all on function public.team_followup_counts() from public;
grant execute on function public.team_followup_counts() to authenticated;


-- =====================================================================
-- Version 8.7 (20 Dec 2026): capacity guard, so the free plan's 500 MB never fills up
-- Voice notes and work photos are the only large data. A running meter counts their bytes;
-- a guard on every new upload cleans up stale media first and, only if still needed, pauses
-- new media (text never stops). This works even if the nightly scheduler is not running.
-- =====================================================================
create table if not exists private.media_meter (
  id int primary key default 1 check (id = 1),
  bytes bigint not null default 0,
  updated_at timestamptz not null default now(),
  last_cleanup timestamptz,
  cleaned_bytes bigint not null default 0
);
insert into private.media_meter (id) values (1) on conflict (id) do nothing;
update private.media_meter set bytes = (select coalesce(sum(octet_length(data)), 0) from public.voice_notes)
                                     + (select coalesce(sum(octet_length(data)), 0) from public.work_photos), updated_at = now()
 where id = 1;

-- limits: media budget 300 MB of live data; whole database 460 MB on disk (the free plan stops writes at 500 MB)
create or replace function private.media_limits()
returns table (media_budget bigint, db_hard bigint)
language sql immutable as $$ select 300::bigint * 1024 * 1024, 460::bigint * 1024 * 1024 $$;

create or replace function private.media_cleanup()
returns bigint
language plpgsql
security definer
set search_path = public
set lock_timeout = '5s'
as $$
declare
  before bigint; after bigint;
begin
  select bytes into before from private.media_meter where id = 1;
  -- media of workers inactive for 45 days (they left the public list after 30) and of jobs no longer showing
  update public.workers set voice_id = null, photo_id = null
   where (voice_id is not null or photo_id is not null) and greatest(created_at, last_active) < now() - (select private.worker_show());   -- 8.29.1: as long as the profile is visible
  update public.jobs set voice_id = null
   where voice_id is not null and (status <> 'open' or coalesce(shown_at, created_at) < now() - interval '60 days');
  -- media nobody uses any more (older than two hours, so uploads in progress are safe)
  delete from public.voice_notes v
   where v.created_at < now() - interval '2 hours'
     and not exists (select 1 from public.jobs j where j.voice_id = v.id)
     and not exists (select 1 from public.workers w where w.voice_id = v.id);
  delete from public.work_photos ph
   where ph.created_at < now() - interval '2 hours'
     and not exists (select 1 from public.workers w where w.photo_id = ph.id);
  select bytes into after from private.media_meter where id = 1;
  update private.media_meter set last_cleanup = now(), cleaned_bytes = cleaned_bytes + greatest(0, before - after) where id = 1;
  return greatest(0, before - after);
end;
$$;

create or replace function private.media_meter_trg()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
begin
  if tg_op = 'INSERT' then
    update private.media_meter set bytes = bytes + octet_length(new.data), updated_at = now() where id = 1;
    return new;
  end if;
  update private.media_meter set bytes = greatest(0, bytes - octet_length(old.data)), updated_at = now() where id = 1;
  return old;
end;
$$;

-- the guard: runs before every new voice note or photo is stored
create or replace function private.media_guard_trg()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
declare
  m bigint; d bigint; lim record; last timestamptz;
begin
  select * into lim from private.media_limits();
  select bytes, last_cleanup into m, last from private.media_meter where id = 1;
  d := pg_database_size(current_database());
  if m + octet_length(new.data) > lim.media_budget * 0.85 or d > lim.db_hard * 0.9 then
    if last is null or last < now() - interval '30 minutes' then
      perform private.media_cleanup();
      select bytes into m from private.media_meter where id = 1;
    end if;
  end if;
  if m + octet_length(new.data) > lim.media_budget or d > lim.db_hard then
    raise exception 'media_paused';
  end if;
  return new;
end;
$$;

drop trigger if exists voice_guard on public.voice_notes;
create trigger voice_guard before insert on public.voice_notes for each row execute function private.media_guard_trg();
drop trigger if exists photo_guard on public.work_photos;
create trigger photo_guard before insert on public.work_photos for each row execute function private.media_guard_trg();
drop trigger if exists voice_meter on public.voice_notes;
create trigger voice_meter after insert or delete on public.voice_notes for each row execute function private.media_meter_trg();
drop trigger if exists photo_meter on public.work_photos;
create trigger photo_meter after insert or delete on public.work_photos for each row execute function private.media_meter_trg();

-- the nightly job also tidies media (when the scheduler runs)
do $$
begin
  if exists (select 1 from pg_extension where extname = 'pg_cron') then
    perform cron.unschedule(jobid) from cron.job where jobname = 'kara-media-cleanup';
    perform cron.schedule('kara-media-cleanup', '30 23 * * *', 'select private.media_cleanup()');
  end if;
exception when others then null;
end;
$$;

-- health for the team view (owners and team only)
create or replace function public.team_health()
returns json
language plpgsql
stable
security definer
set search_path = public
as $$
declare
  lim record; mm record; last_night timestamptz; cron_on boolean := false;
begin
  if not private.is_owner() then
    raise exception 'not_team';
  end if;
  select * into lim from private.media_limits();
  select * into mm from private.media_meter where id = 1;
  begin
    select exists (select 1 from cron.job where jobname = 'kara-nightly-cleanup') into cron_on;
    select max(start_time) into last_night from cron.job_run_details d join cron.job j on j.jobid = d.jobid where j.jobname = 'kara-nightly-cleanup' and d.status = 'succeeded';
  exception when others then cron_on := false; last_night := null;
  end;
  return json_build_object(
    'db_bytes', pg_database_size(current_database()), 'db_hard', lim.db_hard, 'db_plan', 500::bigint * 1024 * 1024,
    'media_bytes', mm.bytes, 'media_budget', lim.media_budget,
    'paused', mm.bytes >= lim.media_budget or pg_database_size(current_database()) > lim.db_hard,
    'voice_count', (select count(*) from public.voice_notes), 'photo_count', (select count(*) from public.work_photos),
    'workers', (select count(*) from public.workers), 'jobs_open', (select count(*) from public.jobs where status = 'open'),
    'last_media_cleanup', mm.last_cleanup, 'cleaned_bytes', mm.cleaned_bytes,
    'cron_on', cron_on, 'last_nightly', last_night);
end;
$$;
revoke all on function public.team_health() from public;
grant execute on function public.team_health() to authenticated;


-- =====================================================================
-- Version 8.7, part 2 (20 Dec 2026): follow-ups that act by themselves
-- Kara asks inside the app (a pop-up when people open it). A worker's answer is kept on their profile for
-- the team view; «found work» hides their profile at once (they can show it again). Workers with no
-- activity for 60 days are deleted by the nightly job (see nightly_cleanup above).
-- =====================================================================
alter table public.workers add column if not exists last_answer text;
alter table public.workers add column if not exists last_answer_at timestamptz;
alter table public.workers drop constraint if exists workers_last_answer_check;
alter table public.workers add constraint workers_last_answer_check check (last_answer is null or last_answer in ('found_here', 'found_elsewhere', 'still_looking'));

create or replace function public.answer_worker_followup(p_token uuid, p_answer text)
returns json
language plpgsql
security definer
set search_path = public
as $$
declare
  v uuid;
begin
  if p_answer not in ('found_here', 'found_elsewhere', 'still_looking') then
    raise exception 'bad_answer';
  end if;
  select id into v from public.workers where owner_token = p_token;
  if not found then
    return null;
  end if;
  if not exists (select 1 from public.worker_answers where worker_id = v and created_at > now() - interval '1 day') then
    insert into public.worker_answers (worker_id, answer) values (v, p_answer);
  end if;
  update public.workers
     set last_active = now(), last_answer = p_answer, last_answer_at = now(),
         listed = case when p_answer in ('found_here', 'found_elsewhere') then false else listed end
   where id = v;
  return public.my_worker(p_token);
end;
$$;
revoke all on function public.answer_worker_followup(uuid, text) from public;
grant execute on function public.answer_worker_followup(uuid, text) to anon, authenticated;


-- =====================================================================
-- Version 8.9 (20 Dec 2026): scam filter, automatic hold after reports, ad codes
-- =====================================================================
alter table public.jobs add column if not exists hold_reason text;
alter table public.jobs add column if not exists role_ok boolean not null default false;   -- 8.20: the team or the poster confirmed this really is an employer
alter table public.jobs add column if not exists side_asked_at timestamptz;
alter table public.jobs add column if not exists contact_mode text not null default 'direct' check (contact_mode in ('direct', 'choose'));   -- 8.22: «call me directly» or «I choose first»
alter table public.jobs add column if not exists auto_removed text;
alter table public.jobs drop constraint if exists jobs_hold_reason_check;
alter table public.jobs add constraint jobs_hold_reason_check check (hold_reason is null or hold_reason in ('money_words', 'reports', 'paused', 'maybe_worker', 'both_sides', 'odd_pay', 'repeat'));   -- 8.17.1: the full list (paused added in 8.17)
alter table public.reports add column if not exists ip_hash text;
alter table public.jobs add column if not exists ad_code text;
alter table public.workers add column if not exists ad_code text;
alter table public.jobs drop constraint if exists jobs_ad_code_check;
alter table public.jobs add constraint jobs_ad_code_check check (ad_code is null or ad_code ~ '^[a-z0-9-]{1,24}$');
alter table public.workers drop constraint if exists workers_ad_code_check;
alter table public.workers add constraint workers_ad_code_check check (ad_code is null or ad_code ~ '^[a-z0-9-]{1,24}$');

-- 1 · two levels, so genuine employers are never held:
--   strong signs that the WORKER is asked to pay (fees, deposits, sending money) or visas / work abroad: the job is held for the team
--   weak signs that are usually innocent (commission, passport, advance): the job goes live at once, marked for a quick look
alter table public.jobs add column if not exists check_words boolean not null default false;
create or replace function private.money_words(t text)
returns boolean
language sql
immutable
as $$
  select coalesce(t, '') ~* (
    'فیس ?(ی |ٔ )?(ثبت|نام ?نویسی|بدهید|بدهی|بپردازید|پرداخت ?کنید|لازم ?است|دارد|می‌گیریم|میگیریم)|هزینه‌? ?(ی |ٔ )?(ثبت|نام ?نویسی)'
    || '|پول ?(ثبت|نام ?نویسی|بدهید|بپردازید|پرداخت ?کنید|بفرستید|واریز ?کنید)|ودیعه ?(بدهید|بگذارید|بپردازید|لازم ?است)'
    || '|ثبت ?نام[^.،\n]{0,25}(بپردازید|بدهید|پرداخت ?کنید)|پیش ?‌?پرداخت ?(بدهید|بپردازید|کنید)|کمیشن ?(بدهید|بپردازید)'
    || '|ویزه|ویزا|کار ?در ?خارج|خارج ?از ?کشور|بیرون ?از ?کشور|پیسې ?(راکړئ|ولېږئ|ورکړئ)'
    || '|(registration|application|joining|processing|training) fees?|pay (a |the |an )?(fee|deposit)|send (us |me )?money|deposit first'
    || '|you (must|have to|should) pay|pay (us|me)\M|pay before|\mvisas?\M|\mabroad\M|western union|money ?gram'
  );
$$;
create or replace function private.soft_money_words(t text)
returns boolean
language sql
immutable
as $$
  select coalesce(t, '') ~* ('کمیشن|کمیسیون|کمېشن|پاسپورت|پیش ?‌?پرداخت|ودیعه|فیس|\mcommission|\mpassport|\madvance\M|\mdeposit|\mfees?\M');
$$;

create or replace function private.jobs_scam_check()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
declare
  txt text := concat_ws(' ', new.details, new.other_work, new.company_name, new.employer_name, new.landmark);
begin
  if private.money_words(txt) then
    new.held := true;
    new.hold_reason := 'money_words';
  elsif private.soft_money_words(txt) then
    new.check_words := true;   -- live at once; the team takes a quick look
  end if;
  return new;
end;
$$;
-- named zz_ so it runs after every other check (Postgres runs triggers in name order)
drop trigger if exists zz_jobs_scam_check on public.jobs;
create trigger zz_jobs_scam_check before insert on public.jobs for each row execute function private.jobs_scam_check();

-- when the team releases a held job, the reason goes too
create or replace function private.jobs_clear_hold_reason()
returns trigger
language plpgsql
as $$
begin
  if old.held and not new.held then
    new.hold_reason := null;
  end if;
  return new;
end;
$$;
drop trigger if exists zz_jobs_clear_hold_reason on public.jobs;
create trigger zz_jobs_clear_hold_reason before update of held on public.jobs for each row execute function private.jobs_clear_hold_reason();

-- 2 · three «scam» or «unsafe» reports from different connections within 14 days hide the job until the team checks it
create or replace function private.reports_fingerprint()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
begin
  new.ip_hash := public.client_ip_hash();
  return new;
end;
$$;
drop trigger if exists reports_fingerprint on public.reports;
create trigger reports_fingerprint before insert on public.reports for each row execute function private.reports_fingerprint();

create or replace function private.reports_auto_hold()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
begin
  if new.reason in ('fake_or_scam', 'unsafe') and (
      select count(distinct ip_hash) from public.reports
       where job_id = new.job_id and reason in ('fake_or_scam', 'unsafe') and created_at > now() - interval '14 days') >= 3 then
    update public.jobs set held = true, hold_reason = 'reports' where id = new.job_id and status = 'open' and not held;
  end if;
  return new;
end;
$$;
drop trigger if exists reports_auto_hold on public.reports;
create trigger reports_auto_hold after insert on public.reports for each row execute function private.reports_auto_hold();

-- 3 · ad codes: which ad brought each registration (karajobs.org/?ad=nat1)
drop function if exists public.register_worker2(text, text, text[], text, text, text, text, boolean, uuid, text, uuid, text, text, boolean, uuid, text, text);
create or replace function public.register_worker2(p_name text, p_phone text, p_trades text[], p_area text, p_source text,
  p_lang text, p_device text, p_listed boolean, p_token uuid, p_other_work text default null, p_voice_id uuid default null,
  p_experience text default null, p_intro text default null, p_own_tools boolean default null, p_photo_id uuid default null,
  p_province text default 'kabul', p_area_other text default null, p_ad text default null)
returns bigint
language plpgsql
security definer
set search_path = public
as $$
declare
  v bigint;
  v_other text := public.tidy_other_work(p_other_work);
  v_intro text := public.tidy_other_work(p_intro);
  v_place text := public.tidy_other_work(p_area_other);
  v_prov text := coalesce(nullif(p_province, ''), 'kabul');
  v_ad text := lower(nullif(trim(coalesce(p_ad, '')), ''));
begin
  if v_prov not in ('kabul', 'herat', 'balkh', 'kandahar', 'nangarhar', 'kunduz', 'badakhshan', 'badghis', 'baghlan', 'bamyan', 'daykundi', 'farah', 'faryab', 'ghazni', 'ghor', 'helmand', 'jowzjan', 'kapisa', 'khost', 'kunar', 'laghman', 'logar', 'nimruz', 'nuristan', 'paktika', 'paktia', 'panjshir', 'parwan', 'samangan', 'sarepol', 'takhar', 'uruzgan', 'wardak', 'zabul') then
    raise exception 'bad_province';
  end if;
  if v_ad is not null and v_ad !~ '^[a-z0-9-]{1,24}$' then
    v_ad := null;   -- a strange code is ignored, never an error for the person registering
  end if;
  if p_area = 'other' and (v_place is null or char_length(v_place) not between 2 and 40 or v_place ~ '[0-9۰-۹٠-٩@:/<>]') then
    raise exception 'bad_area_other';
  end if;
  if v_other is not null and (char_length(v_other) not between 2 and 30 or v_other ~ '[0-9۰-۹٠-٩@:/<>]') then
    raise exception 'bad_other_work';
  end if;
  if p_voice_id is not null and not exists (select 1 from public.voice_notes where id = p_voice_id) then
    raise exception 'bad_voice';
  end if;
  if p_experience is not null and p_experience not in ('lt1', 'y1_3', 'y3_10', 'y10p') then
    raise exception 'bad_experience';
  end if;
  if v_intro is not null and (char_length(v_intro) not between 2 and 80 or v_intro ~ '[0-9۰-۹٠-٩@:/<>]') then
    raise exception 'bad_intro';
  end if;
  if p_photo_id is not null and not private.photo_linkable(p_photo_id) then
    raise exception 'bad_photo';
  end if;
  v := public.register_worker(p_name, p_phone, p_trades, p_area, p_source, p_lang, p_device);
  update public.workers set listed = coalesce(p_listed, false), owner_token = p_token, last_active = now(),
         other_work = v_other, voice_id = p_voice_id,
         experience = p_experience, intro = v_intro, own_tools = p_own_tools, photo_id = p_photo_id,
         province = v_prov, area_other = case when p_area = 'other' then v_place end, ad_code = v_ad
   where member_no = v;
  return v;
end;
$$;
revoke all on function public.register_worker2(text, text, text[], text, text, text, text, boolean, uuid, text, uuid, text, text, boolean, uuid, text, text, text) from public;
grant execute on function public.register_worker2(text, text, text[], text, text, text, text, boolean, uuid, text, uuid, text, text, boolean, uuid, text, text, text) to anon, authenticated;


-- =====================================================================
-- Version 8.10 (20 Dec 2026): email alerts to support when people join
-- Every 15 minutes (Supabase Cron), one email to the support inbox, only if someone new joined.
-- Names, kinds of work and places only: never phone numbers. At most 90 emails a day (Resend's
-- free plan allows 100). The Resend key lives only in Supabase Vault (name: resend_api_key).
-- Needs the pg_net extension (Database > Extensions). Nothing breaks if the key or pg_net is missing:
-- the function just reports it and waits.
-- =====================================================================
create table if not exists private.alert_state (
  id int primary key default 1 check (id = 1),
  last_sent_at timestamptz not null default now(),
  day date not null default current_date,
  sent_today int not null default 0,
  last_result text
);
insert into private.alert_state (id) values (1) on conflict (id) do nothing;

create or replace function private.html_text(t text)
returns text
language sql
immutable
as $$ select replace(replace(replace(replace(coalesce(t, ''), '&', '&amp;'), '<', '&lt;'), '>', '&gt;'), '"', '&quot;') $$;

create or replace function private.send_signup_alert(p_to text default 'karajobs.media@gmail.com')
returns text
language plpgsql
security definer
set search_path = public
as $$
declare
  st record; v_key text; v_since timestamptz; v_now timestamptz := now();
  nw int; nj int; v_subject text; v_html text; w record; j record; v_result text;
begin
  select * into st from private.alert_state where id = 1 for update;
  if st.day <> current_date then
    update private.alert_state set day = current_date, sent_today = 0 where id = 1;
    st.sent_today := 0;
  end if;
  if st.sent_today >= 90 then
    update private.alert_state set last_result = 'daily cap reached' where id = 1;
    return 'daily cap reached';
  end if;
  v_since := st.last_sent_at;
  select count(*) into nw from public.workers where created_at > v_since and created_at <= v_now;
  select count(*) into nj from public.jobs where created_at > v_since and created_at <= v_now;
  if nw = 0 and nj = 0 then
    return 'nothing new';
  end if;
  begin
    select decrypted_secret into v_key from vault.decrypted_secrets where name = 'resend_api_key' limit 1;
  exception when others then v_key := null;
  end;
  if v_key is null or v_key = '' then
    update private.alert_state set last_result = 'no key in Vault (resend_api_key)' where id = 1;
    return 'no key in Vault (resend_api_key)';
  end if;
  v_subject := 'Kara: ' || nw || ' new worker' || case when nw = 1 then '' else 's' end || ', ' || nj || ' new job' || case when nj = 1 then '' else 's' end;
  v_html := '<div style="font-family:Arial,sans-serif;font-size:14px;color:#111">'
    || '<p><b>' || private.html_text(v_subject) || '</b> since ' || to_char(v_since at time zone 'Asia/Kabul', 'DD Mon HH24:MI') || ' (Kabul time).</p>';
  if nw > 0 then
    v_html := v_html || '<p><b>Workers</b></p><ul>';
    for w in select member_no, name, trades, province, area, area_other, listed from public.workers
              where created_at > v_since and created_at <= v_now order by created_at limit 40 loop
      v_html := v_html || '<li>No. ' || coalesce(w.member_no::text, '?') || ' · ' || private.html_text(w.name) || ' · '
        || private.html_text(array_to_string(w.trades, ', ')) || ' · ' || private.html_text(coalesce(w.province, 'kabul')) || ' / '
        || private.html_text(case when w.area = 'other' then coalesce(w.area_other, 'other') else w.area end)
        || case when w.listed then '' else ' · team only' end || '</li>';
    end loop;
    if nw > 40 then v_html := v_html || '<li>… and ' || (nw - 40) || ' more</li>'; end if;
    v_html := v_html || '</ul>';
  end if;
  if nj > 0 then
    v_html := v_html || '<p><b>Jobs</b></p><ul>';
    for j in select job_no, trade, other_work, province, area, area_other, workers_needed, held, hold_reason, check_words from public.jobs
              where created_at > v_since and created_at <= v_now order by created_at limit 40 loop
      v_html := v_html || '<li>#' || coalesce(j.job_no::text, '?') || ' · ' || private.html_text(case when j.trade = 'other' then coalesce(j.other_work, 'other') else j.trade end)
        || ' × ' || coalesce(j.workers_needed, 1) || ' · ' || private.html_text(coalesce(j.province, 'kabul')) || ' / '
        || private.html_text(case when j.area = 'other' then coalesce(j.area_other, 'other') else j.area end)
        || case when j.held and j.hold_reason = 'money_words' then ' · <b style="color:#9B1C1C">HELD: mentions fees/visa, check it</b>'
                when j.held then ' · <b>held for checking</b>'
                when j.check_words then ' · 👀 take a quick look' else '' end || '</li>';
    end loop;
    if nj > 40 then v_html := v_html || '<li>… and ' || (nj - 40) || ' more</li>'; end if;
    v_html := v_html || '</ul>';
  end if;
  v_html := v_html || '<p><a href="https://karajobs.org/#admin">Open the team view</a> to see details and phone numbers.</p>'
    || '<p style="color:#777;font-size:12px">Sent by Kara every 15 minutes when someone joins. No phone numbers are put in emails.</p></div>';
  begin
    perform net.http_post(
      url := 'https://api.resend.com/emails',
      body := jsonb_build_object('from', 'Kara alerts <alerts@karajobs.org>', 'to', jsonb_build_array(p_to), 'subject', v_subject, 'html', v_html),
      headers := jsonb_build_object('Authorization', 'Bearer ' || v_key, 'Content-Type', 'application/json'));
    v_result := 'sent: ' || v_subject;
  exception when others then
    update private.alert_state set last_result = 'could not send (is pg_net switched on?): ' || left(sqlerrm, 120) where id = 1;
    return 'could not send (is pg_net switched on?)';
  end;
  update private.alert_state set last_sent_at = v_now, sent_today = sent_today + 1, last_result = v_result where id = 1;
  return v_result;
end;
$$;
revoke all on function private.send_signup_alert(text) from public;

do $$
begin
  if exists (select 1 from pg_extension where extname = 'pg_cron') then
    perform cron.schedule('kara-signup-alerts', '*/15 * * * *', 'select private.send_signup_alert()');
  end if;
exception when others then null;
end;
$$;


-- =====================================================================
-- Version 8.11 (20 Dec 2026): team WhatsApp suggestions from the Matches tab
-- The team opens WhatsApp with a ready message (nothing is sent automatically). These record when the
-- team last messaged someone, and who asked for no more messages (they replied «نه»).
-- =====================================================================
alter table public.workers add column if not exists team_msg_at timestamptz;
alter table public.workers add column if not exists no_msg boolean not null default false;
alter table public.jobs add column if not exists team_msg_at timestamptz;
alter table public.jobs add column if not exists no_msg boolean not null default false;



-- =====================================================================
-- Version 8.12 (20 Dec 2026): alert emails in batches
-- One email when 10 people (workers + jobs) have joined, at once when a job is held for checking,
-- or after 24 hours if fewer joined. Change the numbers with, for example:
--   update private.settings set value = '20' where key = 'alert_batch';
-- =====================================================================
insert into private.settings (key, value) values ('alert_batch', '10') on conflict (key) do nothing;
insert into private.settings (key, value) values ('alert_max_wait_hours', '24') on conflict (key) do nothing;
create or replace function private.send_signup_alert(p_to text default 'karajobs.media@gmail.com')
returns text
language plpgsql
security definer
set search_path = public
as $$
declare
  st record; v_key text; v_since timestamptz; v_now timestamptz := now();
  nw int; nj int; v_subject text; v_html text; w record; j record; v_result text;
  v_batch int; v_wait int; v_oldest timestamptz; v_held boolean;
begin
  select * into st from private.alert_state where id = 1 for update;
  if st.day <> current_date then
    update private.alert_state set day = current_date, sent_today = 0 where id = 1;
    st.sent_today := 0;
  end if;
  if st.sent_today >= 90 then
    update private.alert_state set last_result = 'daily cap reached' where id = 1;
    return 'daily cap reached';
  end if;
  v_since := st.last_sent_at;
  select count(*) into nw from public.workers where created_at > v_since and created_at <= v_now;
  select count(*) into nj from public.jobs where created_at > v_since and created_at <= v_now;
  if nw = 0 and nj = 0 then
    return 'nothing new';
  end if;
  -- 8.12: wait until enough people have joined, unless a held job needs the team or someone has waited a day
  v_batch := greatest(1, coalesce(nullif(private.setting('alert_batch'), '')::int, 10));
  v_wait := greatest(1, coalesce(nullif(private.setting('alert_max_wait_hours'), '')::int, 24));
  select least((select min(created_at) from public.workers where created_at > v_since and created_at <= v_now),
               (select min(created_at) from public.jobs where created_at > v_since and created_at <= v_now)) into v_oldest;
  v_held := exists (select 1 from public.jobs where created_at > v_since and created_at <= v_now and held and hold_reason is not null and hold_reason not in ('paused', 'maybe_worker'));
  if nw + nj < v_batch and not v_held and v_oldest > v_now - make_interval(hours => v_wait) then
    return 'waiting: ' || (nw + nj) || ' of ' || v_batch;
  end if;
  begin
    select decrypted_secret into v_key from vault.decrypted_secrets where name = 'resend_api_key' limit 1;
  exception when others then v_key := null;
  end;
  if v_key is null or v_key = '' then
    update private.alert_state set last_result = 'no key in Vault (resend_api_key)' where id = 1;
    return 'no key in Vault (resend_api_key)';
  end if;
  v_subject := 'Kara: ' || nw || ' new worker' || case when nw = 1 then '' else 's' end || ', ' || nj || ' new job' || case when nj = 1 then '' else 's' end;
  v_html := '<div style="font-family:Arial,sans-serif;font-size:14px;color:#111">'
    || '<p><b>' || private.html_text(v_subject) || '</b> since ' || to_char(v_since at time zone 'Asia/Kabul', 'DD Mon HH24:MI') || ' (Kabul time).</p>';
  if nw > 0 then
    v_html := v_html || '<p><b>Workers</b></p><ul>';
    for w in select member_no, name, trades, province, area, area_other, listed from public.workers
              where created_at > v_since and created_at <= v_now order by created_at limit 40 loop
      v_html := v_html || '<li>No. ' || coalesce(w.member_no::text, '?') || ' · ' || private.html_text(w.name) || ' · '
        || private.html_text(array_to_string(w.trades, ', ')) || ' · ' || private.html_text(coalesce(w.province, 'kabul')) || ' / '
        || private.html_text(case when w.area = 'other' then coalesce(w.area_other, 'other') else w.area end)
        || case when w.listed then '' else ' · team only' end || '</li>';
    end loop;
    if nw > 40 then v_html := v_html || '<li>… and ' || (nw - 40) || ' more</li>'; end if;
    v_html := v_html || '</ul>';
  end if;
  if nj > 0 then
    v_html := v_html || '<p><b>Jobs</b></p><ul>';
    for j in select job_no, trade, other_work, province, area, area_other, workers_needed, held, hold_reason, check_words from public.jobs
              where created_at > v_since and created_at <= v_now order by created_at limit 40 loop
      v_html := v_html || '<li>#' || coalesce(j.job_no::text, '?') || ' · ' || private.html_text(case when j.trade = 'other' then coalesce(j.other_work, 'other') else j.trade end)
        || ' × ' || coalesce(j.workers_needed, 1) || ' · ' || private.html_text(coalesce(j.province, 'kabul')) || ' / '
        || private.html_text(case when j.area = 'other' then coalesce(j.area_other, 'other') else j.area end)
        || case when j.held and j.hold_reason = 'money_words' then ' · <b style="color:#9B1C1C">HELD: mentions fees/visa, check it</b>'
                when j.held then ' · <b>held for checking</b>'
                when j.check_words then ' · 👀 take a quick look' else '' end || '</li>';
    end loop;
    if nj > 40 then v_html := v_html || '<li>… and ' || (nj - 40) || ' more</li>'; end if;
    v_html := v_html || '</ul>';
  end if;
  v_html := v_html || '<p><a href="https://karajobs.org/#admin">Open the team view</a> to see details and phone numbers.</p>'
    || '<p style="color:#777;font-size:12px">Kara sends this when ' || v_batch || ' people have joined, at once when a job is held for checking, or after ' || v_wait || ' hours if fewer joined. No phone numbers are put in emails.</p></div>';
  begin
    perform net.http_post(
      url := 'https://api.resend.com/emails',
      body := jsonb_build_object('from', 'Kara alerts <alerts@karajobs.org>', 'to', jsonb_build_array(p_to), 'subject', v_subject, 'html', v_html),
      headers := jsonb_build_object('Authorization', 'Bearer ' || v_key, 'Content-Type', 'application/json'));
    v_result := 'sent: ' || v_subject;
  exception when others then
    update private.alert_state set last_result = 'could not send (is pg_net switched on?): ' || left(sqlerrm, 120) where id = 1;
    return 'could not send (is pg_net switched on?)';
  end;
  update private.alert_state set last_sent_at = v_now, sent_today = sent_today + 1, last_result = v_result where id = 1;
  return v_result;
end;
$$;
revoke all on function private.send_signup_alert(text) from public;

-- =====================================================================
-- Version 8.13 (21 Dec 2026): team only. Nothing changes for workers or employers.
-- A "posted" mark so the team doesn't repeat an anonymous post, and alert emails that show
-- workers' typed "other work" and one "To do" line (counts only).
-- =====================================================================
alter table public.workers add column if not exists featured_at timestamptz;

create or replace function private.send_signup_alert(p_to text default 'karajobs.media@gmail.com')
returns text
language plpgsql
security definer
set search_path = public
as $$
declare
  st record; v_key text; v_since timestamptz; v_now timestamptz := now();
  nw int; nj int; v_subject text; v_html text; w record; j record; v_result text;
  v_batch int; v_wait int; v_oldest timestamptz; v_held boolean;
  v_photos int; v_check int; v_todo text;
begin
  select * into st from private.alert_state where id = 1 for update;
  if st.day <> current_date then
    update private.alert_state set day = current_date, sent_today = 0 where id = 1;
    st.sent_today := 0;
  end if;
  if st.sent_today >= 90 then
    update private.alert_state set last_result = 'daily cap reached' where id = 1;
    return 'daily cap reached';
  end if;
  v_since := st.last_sent_at;
  select count(*) into nw from public.workers where created_at > v_since and created_at <= v_now;
  select count(*) into nj from public.jobs where created_at > v_since and created_at <= v_now;
  if nw = 0 and nj = 0 then
    return 'nothing new';
  end if;
  -- 8.12: wait until enough people have joined, unless a held job needs the team or someone has waited a day
  v_batch := greatest(1, coalesce(nullif(private.setting('alert_batch'), '')::int, 10));
  v_wait := greatest(1, coalesce(nullif(private.setting('alert_max_wait_hours'), '')::int, 24));
  select least((select min(created_at) from public.workers where created_at > v_since and created_at <= v_now),
               (select min(created_at) from public.jobs where created_at > v_since and created_at <= v_now)) into v_oldest;
  v_held := exists (select 1 from public.jobs where created_at > v_since and created_at <= v_now and held and hold_reason is not null and hold_reason not in ('paused', 'maybe_worker'));
  if nw + nj < v_batch and not v_held and v_oldest > v_now - make_interval(hours => v_wait) then
    return 'waiting: ' || (nw + nj) || ' of ' || v_batch;
  end if;
  begin
    select decrypted_secret into v_key from vault.decrypted_secrets where name = 'resend_api_key' limit 1;
  exception when others then v_key := null;
  end;
  if v_key is null or v_key = '' then
    update private.alert_state set last_result = 'no key in Vault (resend_api_key)' where id = 1;
    return 'no key in Vault (resend_api_key)';
  end if;
  v_subject := 'Kara: ' || nw || ' new worker' || case when nw = 1 then '' else 's' end || ', ' || nj || ' new job' || case when nj = 1 then '' else 's' end;
  v_html := '<div style="font-family:Arial,sans-serif;font-size:14px;color:#111">'
    || '<p><b>' || private.html_text(v_subject) || '</b> since ' || to_char(v_since at time zone 'Asia/Kabul', 'DD Mon HH24:MI') || ' (Kabul time).</p>';
  if nw > 0 then
    v_html := v_html || '<p><b>Workers</b></p><ul>';
    for w in select member_no, name, trades, other_work, province, area, area_other, listed from public.workers
              where created_at > v_since and created_at <= v_now order by created_at limit 40 loop
      v_html := v_html || '<li>No. ' || coalesce(w.member_no::text, '?') || ' · ' || private.html_text(w.name) || ' · '
        || private.html_text(array_to_string(array_replace(w.trades, 'other', coalesce('other: ' || w.other_work, 'other')), ', ')) || ' · ' || private.html_text(coalesce(w.province, 'kabul')) || ' / '
        || private.html_text(case when w.area = 'other' then coalesce(w.area_other, 'other') else w.area end)
        || case when w.listed then '' else ' · team only' end || '</li>';
    end loop;
    if nw > 40 then v_html := v_html || '<li>… and ' || (nw - 40) || ' more</li>'; end if;
    v_html := v_html || '</ul>';
  end if;
  if nj > 0 then
    v_html := v_html || '<p><b>Jobs</b></p><ul>';
    for j in select job_no, trade, other_work, province, area, area_other, workers_needed, held, hold_reason, check_words from public.jobs
              where created_at > v_since and created_at <= v_now order by created_at limit 40 loop
      v_html := v_html || '<li>#' || coalesce(j.job_no::text, '?') || ' · ' || private.html_text(case when j.trade = 'other' then coalesce(j.other_work, 'other') else j.trade end)
        || ' × ' || coalesce(j.workers_needed, 1) || ' · ' || private.html_text(coalesce(j.province, 'kabul')) || ' / '
        || private.html_text(case when j.area = 'other' then coalesce(j.area_other, 'other') else j.area end)
        || case when j.held and j.hold_reason = 'money_words' then ' · <b style="color:#9B1C1C">HELD: mentions fees/visa, check it</b>'
                when j.held then ' · <b>held for checking</b>'
                when j.check_words then ' · 👀 take a quick look' else '' end || '</li>';
    end loop;
    if nj > 40 then v_html := v_html || '<li>… and ' || (nj - 40) || ' more</li>'; end if;
    v_html := v_html || '</ul>';
  end if;
  -- 8.13: one line with what waits for the team (counts only)
  select count(*) into v_photos from public.workers wk join public.work_photos ph on ph.id = wk.photo_id where not ph.approved;
  select count(*) into v_check from public.jobs where status = 'open' and (held or coalesce(check_words, false) or not coalesce(verified, true));
  v_todo := concat_ws(' · ',
    case when v_photos > 0 then v_photos || ' work photo' || case when v_photos = 1 then '' else 's' end || ' to check' end,
    case when v_check > 0 then v_check || ' job' || case when v_check = 1 then '' else 's' end || ' to check' end);
  if v_todo <> '' then
    v_html := v_html || '<p><b>To do:</b> ' || private.html_text(v_todo) || ' (see the To do tab)</p>';
  end if;
  v_html := v_html || '<p><a href="https://karajobs.org/#admin">Open the team view</a> to see details and phone numbers.</p>'
    || '<p style="color:#777;font-size:12px">Kara sends this when ' || v_batch || ' people have joined, at once when a job is held for checking, or after ' || v_wait || ' hours if fewer joined. No phone numbers are put in emails.</p></div>';
  begin
    perform net.http_post(
      url := 'https://api.resend.com/emails',
      body := jsonb_build_object('from', 'Kara alerts <alerts@karajobs.org>', 'to', jsonb_build_array(p_to), 'subject', v_subject, 'html', v_html),
      headers := jsonb_build_object('Authorization', 'Bearer ' || v_key, 'Content-Type', 'application/json'));
    v_result := 'sent: ' || v_subject;
  exception when others then
    update private.alert_state set last_result = 'could not send (is pg_net switched on?): ' || left(sqlerrm, 120) where id = 1;
    return 'could not send (is pg_net switched on?)';
  end;
  update private.alert_state set last_sent_at = v_now, sent_today = sent_today + 1, last_result = v_result where id = 1;
  return v_result;
end;
$$;
revoke all on function private.send_signup_alert(text) from public;

-- =====================================================================
-- Version 8.14 (21 Dec 2026): the true number of ready workers (a tiny count), and the workers list in pages (50 at a time, up to 200).
-- The old 3-argument list_workers stays, so phones with the previous app keep working.
-- =====================================================================
create or replace function public.count_workers(p_trade text default null, p_area text default null, p_province text default null)
returns integer
language sql
stable
security definer
set search_path = public
as $$
  select count(*)::int from public.workers w
   where w.listed and w.active and w.last_active > now() - (select private.worker_show())
     and (coalesce(p_trade, '') = '' or p_trade = any (w.trades))
     and (coalesce(p_area, '') = '' or w.area = p_area)
     and (coalesce(p_province, '') = '' or w.province = p_province);
$$;
revoke all on function public.count_workers(text, text, text) from public;
grant execute on function public.count_workers(text, text, text) to anon, authenticated;

create or replace function public.list_workers(p_trade text, p_area text, p_province text, p_offset integer, p_limit integer)
returns table (id uuid, name text, trades text[], area text, joined timestamptz, last_active timestamptz, other_work text, voice_id uuid,
               experience text, intro text, own_tools boolean, kara_checked boolean, photo_id uuid, province text, area_other text)
language sql
stable
security definer
set search_path = public
as $$
  select w.id, w.name, w.trades, w.area, w.created_at, w.last_active, w.other_work, w.voice_id,
         w.experience, w.intro, w.own_tools, w.kara_checked_at is not null,
         case when exists (select 1 from public.work_photos p where p.id = w.photo_id and p.approved) then w.photo_id end,
         w.province, w.area_other
    from public.workers w
   where w.listed and w.active and w.last_active > now() - (select private.worker_show())
     and (coalesce(p_trade, '') = '' or p_trade = any (w.trades))
     and (coalesce(p_area, '') = '' or w.area = p_area)
     and (coalesce(p_province, '') = '' or w.province = p_province)
   order by (w.last_active > now() - interval '30 days') desc, w.last_viewed_at asc nulls first, w.last_active desc, w.id
   limit least(greatest(coalesce(p_limit, 200), 1), 200) offset least(greatest(coalesce(p_offset, 0), 0), 10000);
$$;
revoke all on function public.list_workers(text, text, text, integer, integer) from public;
grant execute on function public.list_workers(text, text, text, integer, integer) to anon, authenticated;

-- =====================================================================
-- Version 8.15 (22 Dec 2026): safety without extra steps.
-- * Worker numbers: 3 a day per phone; 20 a day for a phone that has an active job (it shows its job's secret token).
--   Opening the same worker again the same day is free. The old 2-argument call follows the same rule.
-- * Job numbers: free for workers, but one job opens to at most 15 different phones per worker needed per day.
-- * One-tap reports, only from a phone that really opened that number; 2 different phones hide a job or a profile
--   until the team checks it. Workers report a caller's number from their own profile; 2 different workers block it,
--   and a phone that opened the numbers of 2 workers who both reported harassment can no longer open numbers.
-- * Network-marketing and "work in Iran / Turkey / Dubai" wording sends a job to the team's "To check".
-- Nothing earlier is removed; old app versions keep working.
-- =====================================================================
alter table public.reports add column if not exists device text check (char_length(device) <= 64);
alter table public.reports drop constraint if exists reports_reason_check;
alter table public.reports add constraint reports_reason_check check (reason in ('fake_or_scam', 'not_paid', 'unsafe', 'asked_money', 'bothered', 'lied', 'seeker'));
alter table public.workers add column if not exists hidden_reason text check (hidden_reason is null or hidden_reason in ('reports'));

create table if not exists public.safety_reports (
  id bigint generated always as identity primary key,
  created_at timestamptz not null default now(),
  kind text not null check (kind in ('worker', 'caller')),
  worker_id uuid references public.workers (id) on delete cascade,
  caller_phone text check (caller_phone is null or caller_phone ~ '^\+93[0-9]{9}$'),
  reporter_worker uuid references public.workers (id) on delete cascade,
  reason text not null check (reason in ('asked_money', 'bothered', 'lied')),
  device text check (char_length(device) <= 64),
  handled_at timestamptz
);
create index if not exists safety_reports_worker on public.safety_reports (worker_id);
create index if not exists safety_reports_caller on public.safety_reports (caller_phone);
alter table public.safety_reports enable row level security;
drop policy if exists "team reads safety reports" on public.safety_reports;
create policy "team reads safety reports" on public.safety_reports for select to authenticated using (private.is_admin());
drop policy if exists "team updates safety reports" on public.safety_reports;
create policy "team updates safety reports" on public.safety_reports for update to authenticated using (private.is_admin()) with check (private.is_admin());
revoke all on public.safety_reports from anon, authenticated;
grant select, update on public.safety_reports to authenticated;

create table if not exists public.blocked_devices (
  device text primary key check (char_length(device) <= 64),
  created_at timestamptz not null default now(),
  reason text check (char_length(reason) <= 200)
);
alter table public.blocked_devices enable row level security;
drop policy if exists "team manages blocked devices" on public.blocked_devices;
create policy "team manages blocked devices" on public.blocked_devices for all to authenticated using (private.is_admin()) with check (private.is_admin());
revoke all on public.blocked_devices from anon, authenticated;
grant select, insert, delete on public.blocked_devices to authenticated;
create index if not exists worker_reveals_device_time on public.worker_reveals (device, created_at);
alter table public.worker_reveals add column if not exists with_job boolean not null default false;   -- opened by a phone that showed an active job's token (an employer we can reach by phone)
create index if not exists contact_reveals_job_time on public.contact_reveals (job_id, created_at);

-- a phone number typed by a worker: Persian or Latin digits, 07…, 93…, +93… → +93XXXXXXXXX (or null)
create or replace function private.norm_af_phone(p text)
returns text
language sql
immutable
as $$
  select case when d ~ '^07[0-9]{8}$' then '+93' || substr(d, 2)
              when d ~ '^7[0-9]{8}$' then '+93' || d
              when d ~ '^937[0-9]{8}$' then '+' || d
              when d ~ '^00937[0-9]{8}$' then '+' || substr(d, 3) end
    from (select regexp_replace(translate(coalesce(p, ''), '۰۱۲۳۴۵۶۷۸۹٠١٢٣٤٥٦٧٨٩', '01234567890123456789'), '[^0-9]', '', 'g') as d) x;
$$;

-- worker numbers: the new rule (3 a day; 20 with an active job's token)
alter table public.worker_reveals add column if not exists job_id uuid references public.jobs(id) on delete cascade;   -- 8.34: which job opened which number
alter table public.worker_reveals add column if not exists called_at timestamptz;
alter table public.worker_reveals add column if not exists said text check (said in ('real', 'no_call', 'asked_money'));          -- 8.34: what the worker says about it
alter table public.worker_reveals add column if not exists said_at timestamptz;
create index if not exists worker_reveals_job on public.worker_reveals (job_id, created_at);
alter table public.jobs add column if not exists numbers_stopped_at timestamptz;   -- 8.34: no more numbers for this job
alter table public.jobs add column if not exists stop_reason text;                 -- asked_money, risk
alter table public.jobs add column if not exists moved_after_open int not null default 0;   -- trade or province changed after numbers were opened
-- trust only comes from other people: two different workers, registered for at least three days, whose number this job opened and called
create or replace function private.job_trust(p_job uuid) returns int language sql stable security definer set search_path = public as $$
  select count(distinct r.worker_id)::int from public.worker_reveals r join public.workers w on w.id = r.worker_id where r.job_id = p_job and r.said = 'real' and r.called_at is not null and w.created_at < r.created_at - interval '3 days'; $$;
create or replace function private.job_cap(p_job uuid) returns int language sql stable security definer set search_path = public as $$
  select case when j.verified or private.job_trust(j.id) >= 2 then 30 when j.trade = 'other' then 5 else 10 end from public.jobs j where j.id = p_job; $$;
-- behaviour can only make Kara more careful, never more trusting
create or replace function private.job_risk(p_job uuid) returns int language sql stable security definer set search_path = public as $$
  select case when j.verified or private.job_trust(j.id) >= 2 then 0 else
      least(j.moved_after_open, 2) * 2   -- new trade or province after numbers were opened
    + (case when (select count(*) from public.worker_reveals r where r.job_id = j.id and r.called_at < r.created_at + interval '4 seconds') >= 3 then 2 else 0 end)   -- taps «call» faster than anyone can read a profile
    + (case when (select count(distinct x.employer_phone) from public.worker_reveals r join public.worker_reveals o on o.device = r.device and o.created_at > now() - interval '1 day' join public.jobs x on x.id = o.job_id where r.job_id = j.id and r.created_at > now() - interval '1 day') >= 3 then 2 else 0 end)   -- three employers' numbers on one phone in a day
    + (case when (select count(*) from public.worker_reveals r where r.job_id = j.id and r.said = 'no_call') >= 3 then 2 else 0 end) end   -- collected, but nobody was called
  from public.jobs j where j.id = p_job; $$;
revoke execute on function private.job_trust(uuid), private.job_cap(uuid), private.job_risk(uuid) from public, anon, authenticated;
create or replace function public.worker_contact(p_worker uuid, p_device text, p_job_token uuid)
returns json language plpgsql security definer set search_path = public as $$
declare v_dev text := left(nullif(p_device, ''), 64); v_ip text := public.client_ip_hash(); j record; w record; l record; v_cap int; v_risk int; v_ready boolean; v_wait interval := interval '60 seconds';
begin   -- 8.34: the one gate for every worker's number
  if v_dev is not null and exists (select 1 from public.blocked_devices where device = v_dev) then raise exception 'blocked_device'; end if;
  select * into j from public.jobs where owner_token = p_job_token and p_job_token is not null and status = 'open' and (not held or hold_reason = 'paused') and created_at > now() - interval '30 days' for update;
  if not found then raise exception 'need_job'; end if;
  select id, phone, trades, coalesce(province, 'kabul') as province into w from public.workers where id = p_worker and listed and active and last_active > now() - (select private.worker_show());
  if not found then raise exception 'worker_gone'; end if;
  if exists (select 1 from public.worker_reveals where job_id = j.id and worker_id = w.id) then return json_build_object('phone', w.phone); end if;   -- already opened for this job
  if j.numbers_stopped_at is not null then raise exception 'numbers_stopped'; end if;
  v_ready := exists (select 1 from public.job_ready where job_id = j.id and worker_id = w.id);
  if not v_ready and (w.province <> coalesce(j.province, 'kabul') or (j.trade <> 'other' and not j.trade = any (w.trades))) then raise exception 'not_fitting'; end if;
  v_cap := private.job_cap(j.id); v_risk := private.job_risk(j.id);
  if v_risk >= 4 then update public.jobs set numbers_stopped_at = now(), stop_reason = 'risk' where id = j.id; return json_build_object('stopped', true); end if;
  if v_risk >= 2 then v_wait := interval '5 minutes'; end if;
  select r.created_at, r.called_at, exists (select 1 from public.job_ready a where a.job_id = j.id and a.worker_id = r.worker_id and a.answer = 'no') as passed into l from public.worker_reveals r where r.job_id = j.id order by r.created_at desc limit 1;
  -- someone may dial on another phone or decide against a person: «not suitable» or ten minutes also open the way
  if found and l.called_at is null and not l.passed and l.created_at > now() - interval '10 minutes' then raise exception 'call_first'; end if;
  if found and l.created_at > now() - v_wait then raise exception 'wait'; end if;
  -- the day's limit counts the job, and every other job of the same number or the same phone with it
  if (select count(distinct r.worker_id) from public.worker_reveals r join public.jobs x on x.id = r.job_id where r.created_at > now() - interval '1 day' and (r.job_id = j.id or x.employer_phone = j.employer_phone or (v_dev is not null and r.device = v_dev))) >= v_cap then raise exception 'too_many_views'; end if;
  insert into public.worker_reveals (worker_id, device, ip_hash, with_job, job_id) values (w.id, v_dev, v_ip, true, j.id);
  update public.workers set last_viewed_at = now() where id = w.id;
  return json_build_object('phone', w.phone);
end; $$;
revoke all on function public.worker_contact(uuid, text, uuid) from public;
grant execute on function public.worker_contact(uuid, text, uuid) to anon, authenticated;
-- the old call (phones with the previous app, or anyone calling the API directly) follows the same rule, without a job
create or replace function public.worker_contact(p_worker uuid, p_device text)
returns json
language sql
security definer
set search_path = public
as $$ select public.worker_contact(p_worker, p_device, null::uuid); $$;
revoke all on function public.worker_contact(uuid, text) from public;
grant execute on function public.worker_contact(uuid, text) to anon, authenticated;

create or replace function private.job_daily_opens()
returns int language sql stable security definer set search_path = public as $f$ select greatest(1, least(50, coalesce(nullif(regexp_replace(coalesce(private.setting('job_daily_opens'), ''), '[^0-9]', '', 'g'), '')::int, 5))); $f$;
revoke execute on function private.job_daily_opens() from public, anon, authenticated;
-- job numbers: free for workers, but at most 5 different phones per worker needed per day
create or replace function public.job_contact(p_job uuid, p_device text)
returns json
language plpgsql
security definer
set search_path = public
as $$
declare
  j record;
  v_dev text := left(nullif(p_device, ''), 64);
  v_ip text := public.client_ip_hash();
begin
  select id, employer_phone, contact_pref, workers_needed, contact_mode into j from public.jobs
   where id = p_job and status = 'open' and not held and public.job_showing_until(shown_at, when_day) > now();
  if not found then
    raise exception 'job_closed';
  end if;
  if j.contact_mode = 'choose' then raise exception 'choose_first'; end if;   -- 8.22
  if v_dev is not null and exists (select 1 from public.blocked_devices where device = v_dev) then
    raise exception 'blocked_device';
  end if;
  if (v_dev is not null and (select count(*) from public.contact_reveals
        where device = v_dev and created_at > now() - interval '1 hour') >= 40)
     or (select count(*) from public.contact_reveals
        where ip_hash = v_ip and created_at > now() - interval '1 hour') >= 3000 then
    raise exception 'too_many_views';
  end if;
  if (v_dev is null or not exists (select 1 from public.contact_reveals where job_id = p_job and device = v_dev and created_at > now() - interval '1 day'))
     and (select count(distinct coalesce(device, ip_hash)) from public.contact_reveals
           where job_id = p_job and created_at > now() - interval '1 day') >= private.job_daily_opens() * greatest(coalesce(j.workers_needed, 1), 1) then
    raise exception 'job_full';
  end if;
  insert into public.contact_reveals (job_id, device, ip_hash) values (p_job, v_dev, v_ip);
  if random() < 0.02 then
    delete from public.contact_reveals where created_at < now() - interval '30 days';
  end if;
  return json_build_object('phone', j.employer_phone, 'pref', j.contact_pref);
end;
$$;
revoke all on function public.job_contact(uuid, text) from public;
grant execute on function public.job_contact(uuid, text) to anon, authenticated;

-- one-tap report on a job, only from a phone that opened its number; 2 different phones hide it for the team to check
create or replace function public.report_job2(p_job uuid, p_reason text, p_device text)
returns json
language plpgsql
security definer
set search_path = public
as $$
declare
  v_dev text := left(nullif(p_device, ''), 64);
  v_hidden boolean := false;
begin
  if v_dev is null or p_reason not in ('asked_money', 'bothered', 'lied', 'seeker') then
    raise exception 'bad_report';
  end if;
  if not exists (select 1 from public.contact_reveals where job_id = p_job and device = v_dev) then
    raise exception 'not_contacted';
  end if;
  if exists (select 1 from public.reports where job_id = p_job and device = v_dev) then
    return json_build_object('ok', true, 'hidden', false);
  end if;
  insert into public.reports (job_id, reason, device) values (p_job, p_reason, v_dev);
  if p_reason = 'seeker' then   -- 8.20: «this person is looking for work too»: two different callers hide the job and the poster is asked
    if (select count(distinct device) from public.reports where job_id = p_job and reason = 'seeker' and device is not null) >= 2 then
      update public.jobs set held = true, hold_reason = case when role_ok then 'both_sides' else 'maybe_worker' end, side_asked_at = now() where id = p_job and status = 'open' and not held;
      v_hidden := found;
    end if;
    return json_build_object('ok', true, 'hidden', v_hidden);
  end if;
  if (select count(distinct device) from public.reports where job_id = p_job and reason <> 'seeker' and device is not null) >= 2 then
    update public.jobs set held = true, hold_reason = 'reports' where id = p_job and status = 'open' and not held;
    v_hidden := found;
  end if;
  return json_build_object('ok', true, 'hidden', v_hidden);
end;
$$;
revoke all on function public.report_job2(uuid, text, text) from public;
grant execute on function public.report_job2(uuid, text, text) to anon, authenticated;

-- one-tap report on a worker profile, only from a phone that opened that worker's number; 2 different phones hide it
create or replace function public.report_worker(p_worker uuid, p_reason text, p_device text)
returns json
language plpgsql
security definer
set search_path = public
as $$
declare
  v_dev text := left(nullif(p_device, ''), 64);
  v_hidden boolean := false;
begin
  if v_dev is null or p_reason not in ('asked_money', 'bothered', 'lied') then
    raise exception 'bad_report';
  end if;
  if not exists (select 1 from public.worker_reveals where worker_id = p_worker and device = v_dev) then
    raise exception 'not_contacted';
  end if;
  if exists (select 1 from public.safety_reports where kind = 'worker' and worker_id = p_worker and device = v_dev) then
    return json_build_object('ok', true, 'hidden', false);
  end if;
  if (select count(*) from public.safety_reports where created_at > now() - interval '1 hour') >= 300 then
    raise exception 'too_many_reports';
  end if;
  insert into public.safety_reports (kind, worker_id, reason, device) values ('worker', p_worker, p_reason, v_dev);
  if (select count(distinct device) from public.safety_reports where kind = 'worker' and worker_id = p_worker and device is not null) >= 2 then
    update public.workers set active = false, hidden_reason = 'reports' where id = p_worker and active;
    v_hidden := found;
  end if;
  return json_build_object('ok', true, 'hidden', v_hidden);
end;
$$;
revoke all on function public.report_worker(uuid, text, text) from public;
grant execute on function public.report_worker(uuid, text, text) to anon, authenticated;

-- «کسی اذیتتان کرد؟»: a worker reports a caller's number from their own phone (their token)
create or replace function public.report_caller(p_token uuid, p_phone text, p_reason text, p_device text)
returns json
language plpgsql
security definer
set search_path = public
as $$
declare
  v_me record;
  v_phone text := private.norm_af_phone(p_phone);
  v_dev text := left(nullif(p_device, ''), 64);
  v_workers int;
begin
  select id, phone into v_me from public.workers where owner_token = p_token;
  if not found then
    raise exception 'not_worker';
  end if;
  if v_phone is null or v_phone = v_me.phone or coalesce(p_reason, '') not in ('asked_money', 'bothered', 'lied') then
    raise exception 'bad_phone';
  end if;
  if exists (select 1 from public.safety_reports where kind = 'caller' and reporter_worker = v_me.id and caller_phone = v_phone) then
    return json_build_object('ok', true, 'blocked', false);
  end if;
  if (select count(*) from public.safety_reports where kind = 'caller' and reporter_worker = v_me.id and created_at > now() - interval '1 day') >= 5 then
    raise exception 'too_many_reports';
  end if;
  insert into public.safety_reports (kind, caller_phone, reporter_worker, reason, device) values ('caller', v_phone, v_me.id, p_reason, v_dev);
  select count(distinct reporter_worker) into v_workers from public.safety_reports where kind = 'caller' and caller_phone = v_phone;
  if v_workers >= 2 then
    insert into public.blocked_phones (phone, reason) values (v_phone, 'reported by ' || v_workers || ' workers') on conflict (phone) do nothing;
    update public.jobs set held = true, hold_reason = 'reports' where employer_phone = v_phone and status = 'open' and not held;
  end if;
  -- an anonymous phone (no job, so no number we know) that opened the numbers of 2 different workers who then reported
  -- the SAME caller number (within 14 days): very likely that caller's own phone, so it can no longer open numbers
  insert into public.blocked_devices (device, reason)
    select r.device, 'opened the numbers of 2 workers who reported the same caller'
      from public.worker_reveals r
      join public.safety_reports s on s.kind = 'caller' and s.reporter_worker = r.worker_id
                                  and r.created_at between s.created_at - interval '14 days' and s.created_at
     where r.device is not null and not r.with_job
     group by r.device, s.caller_phone
    having count(distinct r.worker_id) >= 2
    on conflict (device) do nothing;
  return json_build_object('ok', true, 'blocked', v_workers >= 2);
end;
$$;
revoke all on function public.report_caller(uuid, text, text, text) from public;
grant execute on function public.report_caller(uuid, text, text, text) to anon, authenticated;

-- for the safety card: how many numbers or phones were blocked this week (a number, nothing else)
create or replace function public.safety_stats()
returns json
language sql
stable
security definer
set search_path = public
as $$
  select json_build_object('blocked_week',
    (select count(*) from public.blocked_phones where created_at > now() - interval '7 days')
  + (select count(*) from public.blocked_devices where created_at > now() - interval '7 days'));
$$;
revoke all on function public.safety_stats() from public;
grant execute on function public.safety_stats() to anon, authenticated;

-- network marketing and work-abroad wording: to the team's "To check" (👀), like the soft money words
create or replace function private.soft_money_words(t text)
returns boolean
language sql
immutable
as $$
  select coalesce(t, '') ~* ('کمیشن|کمیسیون|کمېشن|پاسپورت|پیش ?‌?پرداخت|ودیعه|فیس|\mcommission|\mpassport|\madvance\M|\mdeposit|\mfees?\M'
    || '|بازاریابی ?‌?(ی )?شبکه|نت ?‌?ورک ?‌?مارکت|نتورک|تیم ?پویا|کسب ?درآمد ?(بالا|نامحدود|عالی)|درآمد ?نامحدود|network ?marketing|\mmlm\M|direct ?selling'
    || '|کار ?در ?(ایران|ترکیه|دبی|دوبی|امارات|پاکستان)|(ایران|ترکیه|دبی|دوبی|امارات)ی? ?(می‌?فرستیم|اعزام)');
$$;

-- Alert emails as in 8.13, plus new reports in the To do line
create or replace function private.send_signup_alert(p_to text default 'karajobs.media@gmail.com')
returns text
language plpgsql
security definer
set search_path = public
as $$
declare
  st record; v_key text; v_since timestamptz; v_now timestamptz := now();
  nw int; nj int; v_subject text; v_html text; w record; j record; v_result text;
  v_batch int; v_wait int; v_oldest timestamptz; v_held boolean;
  v_photos int; v_check int; v_todo text; v_reports int;
begin
  select * into st from private.alert_state where id = 1 for update;
  if st.day <> current_date then
    update private.alert_state set day = current_date, sent_today = 0 where id = 1;
    st.sent_today := 0;
  end if;
  if st.sent_today >= 90 then
    update private.alert_state set last_result = 'daily cap reached' where id = 1;
    return 'daily cap reached';
  end if;
  v_since := st.last_sent_at;
  select count(*) into nw from public.workers where created_at > v_since and created_at <= v_now;
  select count(*) into nj from public.jobs where created_at > v_since and created_at <= v_now;
  if nw = 0 and nj = 0 then
    return 'nothing new';
  end if;
  -- 8.12: wait until enough people have joined, unless a held job needs the team or someone has waited a day
  v_batch := greatest(1, coalesce(nullif(private.setting('alert_batch'), '')::int, 10));
  v_wait := greatest(1, coalesce(nullif(private.setting('alert_max_wait_hours'), '')::int, 24));
  select least((select min(created_at) from public.workers where created_at > v_since and created_at <= v_now),
               (select min(created_at) from public.jobs where created_at > v_since and created_at <= v_now)) into v_oldest;
  v_held := exists (select 1 from public.jobs where created_at > v_since and created_at <= v_now and held and hold_reason is not null and hold_reason not in ('paused', 'maybe_worker'));
  if nw + nj < v_batch and not v_held and v_oldest > v_now - make_interval(hours => v_wait) then
    return 'waiting: ' || (nw + nj) || ' of ' || v_batch;
  end if;
  begin
    select decrypted_secret into v_key from vault.decrypted_secrets where name = 'resend_api_key' limit 1;
  exception when others then v_key := null;
  end;
  if v_key is null or v_key = '' then
    update private.alert_state set last_result = 'no key in Vault (resend_api_key)' where id = 1;
    return 'no key in Vault (resend_api_key)';
  end if;
  v_subject := 'Kara: ' || nw || ' new worker' || case when nw = 1 then '' else 's' end || ', ' || nj || ' new job' || case when nj = 1 then '' else 's' end;
  v_html := '<div style="font-family:Arial,sans-serif;font-size:14px;color:#111">'
    || '<p><b>' || private.html_text(v_subject) || '</b> since ' || to_char(v_since at time zone 'Asia/Kabul', 'DD Mon HH24:MI') || ' (Kabul time).</p>';
  if nw > 0 then
    v_html := v_html || '<p><b>Workers</b></p><ul>';
    for w in select member_no, name, trades, other_work, province, area, area_other, listed from public.workers
              where created_at > v_since and created_at <= v_now order by created_at limit 40 loop
      v_html := v_html || '<li>No. ' || coalesce(w.member_no::text, '?') || ' · ' || private.html_text(w.name) || ' · '
        || private.html_text(array_to_string(array_replace(w.trades, 'other', coalesce('other: ' || w.other_work, 'other')), ', ')) || ' · ' || private.html_text(coalesce(w.province, 'kabul')) || ' / '
        || private.html_text(case when w.area = 'other' then coalesce(w.area_other, 'other') else w.area end)
        || case when w.listed then '' else ' · team only' end || '</li>';
    end loop;
    if nw > 40 then v_html := v_html || '<li>… and ' || (nw - 40) || ' more</li>'; end if;
    v_html := v_html || '</ul>';
  end if;
  if nj > 0 then
    v_html := v_html || '<p><b>Jobs</b></p><ul>';
    for j in select job_no, trade, other_work, province, area, area_other, workers_needed, held, hold_reason, check_words from public.jobs
              where created_at > v_since and created_at <= v_now order by created_at limit 40 loop
      v_html := v_html || '<li>#' || coalesce(j.job_no::text, '?') || ' · ' || private.html_text(case when j.trade = 'other' then coalesce(j.other_work, 'other') else j.trade end)
        || ' × ' || coalesce(j.workers_needed, 1) || ' · ' || private.html_text(coalesce(j.province, 'kabul')) || ' / '
        || private.html_text(case when j.area = 'other' then coalesce(j.area_other, 'other') else j.area end)
        || case when j.held and j.hold_reason = 'money_words' then ' · <b style="color:#9B1C1C">HELD: mentions fees/visa, check it</b>'
                when j.held then ' · <b>held for checking</b>'
                when j.check_words then ' · 👀 take a quick look' else '' end || '</li>';
    end loop;
    if nj > 40 then v_html := v_html || '<li>… and ' || (nj - 40) || ' more</li>'; end if;
    v_html := v_html || '</ul>';
  end if;
  -- 8.13: one line with what waits for the team (counts only)
  select count(*) into v_photos from public.workers wk join public.work_photos ph on ph.id = wk.photo_id where not ph.approved;
  select count(*) into v_check from public.jobs where status = 'open' and (held or coalesce(check_words, false) or not coalesce(verified, true));
  select (select count(*) from public.reports where device is not null and created_at > v_since)
       + (select count(*) from public.safety_reports where created_at > v_since) into v_reports;
  v_todo := concat_ws(' · ',
    case when v_reports > 0 then v_reports || ' new report' || case when v_reports = 1 then '' else 's' end end,
    case when v_photos > 0 then v_photos || ' work photo' || case when v_photos = 1 then '' else 's' end || ' to check' end,
    case when v_check > 0 then v_check || ' job' || case when v_check = 1 then '' else 's' end || ' to check' end);
  if v_todo <> '' then
    v_html := v_html || '<p><b>To do:</b> ' || private.html_text(v_todo) || ' (see the To do tab)</p>';
  end if;
  v_html := v_html || '<p><a href="https://karajobs.org/#admin">Open the team view</a> to see details and phone numbers.</p>'
    || '<p style="color:#777;font-size:12px">Kara sends this when ' || v_batch || ' people have joined, at once when a job is held for checking, or after ' || v_wait || ' hours if fewer joined. No phone numbers are put in emails.</p></div>';
  begin
    perform net.http_post(
      url := 'https://api.resend.com/emails',
      body := jsonb_build_object('from', 'Kara alerts <alerts@karajobs.org>', 'to', jsonb_build_array(p_to), 'subject', v_subject, 'html', v_html),
      headers := jsonb_build_object('Authorization', 'Bearer ' || v_key, 'Content-Type', 'application/json'));
    v_result := 'sent: ' || v_subject;
  exception when others then
    update private.alert_state set last_result = 'could not send (is pg_net switched on?): ' || left(sqlerrm, 120) where id = 1;
    return 'could not send (is pg_net switched on?)';
  end;
  update private.alert_state set last_sent_at = v_now, sent_today = sent_today + 1, last_result = v_result where id = 1;
  return v_result;
end;
$$;
revoke all on function private.send_signup_alert(text) from public;

-- =====================================================================
-- Version 8.16 (22 Dec 2026): smart search and professional kinds of work.
-- * Six new kinds: engineer, teacher, office & computer, health, shop & sales, mechanic. A worker who typed one of these
--   under «other work» also gets the matching kind (their own words stay); a job typed that way gets that kind.
-- * Search: the phone sends kinds of work and words (already widened with Afghan synonyms); the database matches them
--   against kinds of work, typed work and the short line, ignoring spaces and Arabic/Persian letter variants.
-- * Busy jobs: one tiny list of the jobs that reached today's limit, so their card can say so before anyone taps.
-- =====================================================================
create or replace function private.norm_txt(t text)
returns text
language sql
immutable
as $$
  select lower(translate(regexp_replace(coalesce(t, ''), '[[:space:]‌‍‎‏ـ-]+', '', 'g'), 'يكۀةأإآىئؤ', 'یکههاااییو'));
$$;

create or replace function private.auto_trades(p_trades text[], p_other text)
returns text[]
language plpgsql
immutable
as $$
declare
  v text[] := coalesce(p_trades, '{}');
begin
  if p_other is not null and 'other' = any (v) and cardinality(v) < 16 then
    if cardinality(v) < 16 and p_other ~* 'شب ?مزد|شب ?کار' and not ('night' = any (v)) then v := v || 'night'::text; end if;
    if cardinality(v) < 16 and p_other ~* 'گارسون|گرسون|\mwaiter' and not ('waiter' = any (v)) then v := v || 'waiter'::text; end if;
    if cardinality(v) < 16 and p_other ~* 'خیاط ?(ی ?)?زنانه|زنانه ?دوز' and not ('ltailor' = any (v)) then v := v || 'ltailor'::text; end if;
    if cardinality(v) < 16 and p_other ~* 'نانوا|نان ?وا|خباز|\mbaker' and not ('baker' = any (v)) then v := v || 'baker'::text; end if;
    if cardinality(v) < 16 and p_other ~* 'قصاب|\mbutcher' and not ('butcher' = any (v)) then v := v || 'butcher'::text; end if;
    if cardinality(v) < 16 and p_other ~* 'سلمان|دلاک|آرایشگر|\mbarber' and not ('barber' = any (v)) then v := v || 'barber'::text; end if;
    if cardinality(v) < 16 and p_other ~* 'سنگ ?کار|سنگ ?نما' and not ('stone' = any (v)) then v := v || 'stone'::text; end if;
    if cardinality(v) < 16 and p_other ~* 'المونیم|آلومینیوم|المینیوم|alumin' and not ('aluminium' = any (v)) then v := v || 'aluminium'::text; end if;
    if cardinality(v) < 16 and p_other ~* 'سولر|سولار|\msolar' and not ('solar' = any (v)) then v := v || 'solar'::text; end if;
    if cardinality(v) < 16 and p_other ~* 'دلیوری|دیلیوری|\mdelivery' and not ('delivery' = any (v)) then v := v || 'delivery'::text; end if;
    if cardinality(v) < 16 and p_other ~* 'بیل ?(مکانیکی|میکانیکی)|اسکواتور|اکسکواتور|لودر|کرین|بلدوزر|excavator|loader|crane' and not ('operator' = any (v)) then v := v || 'operator'::text; end if;
    if cardinality(v) < 16 and p_other ~* 'موبایل ?ساز|ترمیم ?موبایل|موبایل ?کار' and not ('mobile' = any (v)) then v := v || 'mobile'::text; end if;
    if cardinality(v) < 16 and p_other ~* 'قالین|فرش ?باف' and not ('carpet' = any (v)) then v := v || 'carpet'::text; end if;
    if cardinality(v) < 16 and p_other ~* 'دهقان|بزگر|کشاورز|زراعت|زمیندار|\mfarm' and not ('farmer' = any (v)) then v := v || 'farmer'::text; end if;
    if cardinality(v) < 16 and p_other ~* 'چوپان|مالدار|پرورش ?(گاو|گوسفند|حیوان)|shepherd' and not ('shepherd' = any (v)) then v := v || 'shepherd'::text; end if;
    if cardinality(v) < 16 and p_other ~* 'حساب ?دار|محاسب|account' and not ('accountant' = any (v)) then v := v || 'accountant'::text; end if;
    if cardinality(v) < 16 and p_other ~* 'ترجمان|مترجم|translat|interpret' and not ('translator' = any (v)) then v := v || 'translator'::text; end if;
    if cardinality(v) < 16 and p_other ~* 'گرافیک|دیزاین|دزاین|graphic|design' and not ('graphic' = any (v)) then v := v || 'graphic'::text; end if;
    if cardinality(v) < 16 and p_other ~* 'چپراسی|پیاده ?دفتر|\mpeon' and not ('peon' = any (v)) then v := v || 'peon'::text; end if;
    if p_other ~* 'انجن|انجین|مهندس|engineer' and not ('engineer' = any (v)) then v := v || 'engineer'::text; end if;
    if p_other ~* 'نرس|پرستار|فارمس|دواخانه|لابران|لابرات|داکتر|واکسین|قابله|صحی|nurse|pharmac|laborat|doctor' and not ('health' = any (v)) then v := v || 'health'::text; end if;
    if p_other ~* 'معلم|مدرس|آموزگار|اموزگار|تدریس|ښوونک|teacher|tutor' and not ('teacher' = any (v)) then v := v || 'teacher'::text; end if;
    if p_other ~* 'دفتر|اداری|کمپیوتر|کامپیوتر|کمپیوټر|تایپ|حساب ?دار|حسابدار|محاسب|منشی|مدیریت|برنامه ?نویس|دیتابیس|گرافیک|office|admin|account|computer|programm' and not ('office' = any (v)) then v := v || 'office'::text; end if;
    if p_other ~* 'فروش|دکان|دوکان|ویزیتور|sales|shop' and not ('sales' = any (v)) then v := v || 'sales'::text; end if;
    if p_other ~* 'میکانیک|میخانیک|مستری ?موتر|mechanic' and not ('mechanic' = any (v)) then v := v || 'mechanic'::text; end if;
    if cardinality(v) < 16 and p_other ~* 'چوکیدار|چوکی ?دار|نگهبان|نگاهبان|محافظ|گارد|\mguard' and not ('guard' = any (v)) then v := v || 'guard'::text; end if;
    if cardinality(v) < 16 and p_other ~* 'دریور|درایور|ډرېور|راننده|\mdriver' and not ('driver' = any (v)) then v := v || 'driver'::text; end if;
    if cardinality(v) < 16 and p_other ~* 'خیاط|\mtailor' and not ('tailor' = any (v)) then v := v || 'tailor'::text; end if;
    if cardinality(v) < 16 and p_other ~* 'آشپز|اشپز|کباب|\mcook|\mchef' and not ('cook' = any (v)) then v := v || 'cook'::text; end if;
    if cardinality(v) < 16 and p_other ~* 'صفا ?کار|پاک ?کار|\mcleaner' and not ('cleaner' = any (v)) then v := v || 'cleaner'::text; end if;
    if cardinality(v) < 16 and p_other ~* 'گل ?کار|بنایی|خشت ?کار|\mmason' and not ('mason' = any (v)) then v := v || 'mason'::text; end if;
    if cardinality(v) < 16 and p_other ~* 'گچ ?کار|ګچ ?کار|پلستر|راویز' and not ('plaster' = any (v)) then v := v || 'plaster'::text; end if;
    if cardinality(v) < 16 and p_other ~* 'رنگ ?مال|رنګ ?مال' and not ('painter' = any (v)) then v := v || 'painter'::text; end if;
    if cardinality(v) < 16 and p_other ~* 'برق ?کار|برق ?‌کار|سیم ?کش|وایرنگ|ویرنگ|ويرنګ|electric' and not ('electric' = any (v)) then v := v || 'electric'::text; end if;
    if cardinality(v) < 16 and p_other ~* 'نل ?دوان|لوله ?کش|plumb' and not ('plumber' = any (v)) then v := v || 'plumber'::text; end if;
    if cardinality(v) < 16 and p_other ~* 'نجار|ترکاڼ|carpenter' and not ('carpenter' = any (v)) then v := v || 'carpenter'::text; end if;
    if cardinality(v) < 16 and p_other ~* 'جوش ?کار|ولدنگ|ویلدنگ|ویلدینگ|آهنگر|\mweld' and not ('welder' = any (v)) then v := v || 'welder'::text; end if;
    if cardinality(v) < 16 and p_other ~* 'کاشی|سنگ ?کار|\mtile' and not ('tiler' = any (v)) then v := v || 'tiler'::text; end if;
    if cardinality(v) < 16 and p_other ~* 'باغ ?بان|باغوان|دهقان|زراعت|\mgarden|\mfarm' and not ('garden' = any (v)) then v := v || 'garden'::text; end if;
    if cardinality(v) < 16 and p_other ~* 'روز ?مزد|مزدور' and not ('labour' = any (v)) then v := v || 'labour'::text; end if;
  end if;
  return v;
end;
$$;

create or replace function private.auto_job_trade(p_trade text, p_other text)
returns text
language sql
immutable
as $$
  select case when p_trade = 'other' and p_other is not null then
    case
    when p_other ~* 'انجن|انجین|مهندس|engineer' then 'engineer'
    when p_other ~* 'نرس|پرستار|فارمس|دواخانه|لابران|لابرات|داکتر|واکسین|قابله|صحی|nurse|pharmac|laborat|doctor' then 'health'
    when p_other ~* 'معلم|مدرس|آموزگار|اموزگار|تدریس|ښوونک|teacher|tutor' then 'teacher'
    when p_other ~* 'دفتر|اداری|کمپیوتر|کامپیوتر|کمپیوټر|تایپ|حساب ?دار|حسابدار|محاسب|منشی|مدیریت|برنامه ?نویس|دیتابیس|گرافیک|office|admin|account|computer|programm' then 'office'
    when p_other ~* 'فروش|دکان|دوکان|ویزیتور|sales|shop' then 'sales'
    when p_other ~* 'میکانیک|میخانیک|مستری ?موتر|mechanic' then 'mechanic'
    else p_trade end
  else p_trade end;
$$;

create or replace function private.workers_auto_trades()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
begin
  new.trades := private.auto_trades(new.trades, new.other_work);
  return new;
end;
$$;
drop trigger if exists workers_auto_trades on public.workers;
drop trigger if exists zz_workers_auto_trades on public.workers;   -- zz: runs after the tidy-up triggers
create trigger zz_workers_auto_trades before insert or update of trades, other_work on public.workers
  for each row execute function private.workers_auto_trades();

create or replace function private.jobs_auto_trade()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
begin
  new.trade := private.auto_job_trade(new.trade, new.other_work);
  return new;
end;
$$;
drop trigger if exists jobs_auto_trade on public.jobs;
drop trigger if exists zz_jobs_auto_trade on public.jobs;
create trigger zz_jobs_auto_trade before insert on public.jobs for each row execute function private.jobs_auto_trade();
revoke execute on function private.workers_auto_trades(), private.jobs_auto_trade() from public, anon, authenticated;

-- the profiles and open jobs that were already typed this way (safe to run again: only adds what is missing)
update public.workers set trades = private.auto_trades(trades, other_work)
 where 'other' = any (trades) and other_work is not null and private.auto_trades(trades, other_work) <> trades;
update public.jobs set trade = private.auto_job_trade(trade, other_work)
 where trade = 'other' and status = 'open' and private.auto_job_trade(trade, other_work) <> trade;

-- search: any of the kinds of work, or any of the words in their typed work or short line
create or replace function private.worker_matches(w public.workers, p_trade_any text[], p_terms text[])
returns boolean
language sql
stable
as $$
  select (p_trade_any is null and p_terms is null)
      or (p_trade_any is not null and w.trades && p_trade_any)
      or (p_terms is not null and exists (
            select 1 from unnest(p_terms) q
             where char_length(private.norm_txt(q)) >= 2
               and private.norm_txt(coalesce(w.other_work, '') || ' ' || coalesce(w.intro, '')) like '%' || private.norm_txt(q) || '%'));
$$;

create or replace function public.count_workers(p_trade text, p_area text, p_province text, p_trade_any text[], p_terms text[])
returns integer
language sql
stable
security definer
set search_path = public
as $$
  select count(*)::int from public.workers w
   where w.listed and w.active and w.last_active > now() - (select private.worker_show())
     and (coalesce(p_trade, '') = '' or p_trade = any (w.trades))
     and (coalesce(p_area, '') = '' or w.area = p_area)
     and (coalesce(p_province, '') = '' or w.province = p_province)
     and private.worker_matches(w, p_trade_any[1:30], p_terms[1:60]);
$$;
revoke all on function public.count_workers(text, text, text, text[], text[]) from public;
grant execute on function public.count_workers(text, text, text, text[], text[]) to anon, authenticated;

create or replace function public.list_workers(p_trade text, p_area text, p_province text, p_offset integer, p_limit integer, p_trade_any text[], p_terms text[])
returns table (id uuid, name text, trades text[], area text, joined timestamptz, last_active timestamptz, other_work text, voice_id uuid,
               experience text, intro text, own_tools boolean, kara_checked boolean, photo_id uuid, province text, area_other text)
language sql
stable
security definer
set search_path = public
as $$
  select w.id, w.name, w.trades, w.area, w.created_at, w.last_active, w.other_work, w.voice_id,
         w.experience, w.intro, w.own_tools, w.kara_checked_at is not null,
         case when exists (select 1 from public.work_photos p where p.id = w.photo_id and p.approved) then w.photo_id end,
         w.province, w.area_other
    from public.workers w
   where w.listed and w.active and w.last_active > now() - (select private.worker_show())
     and (coalesce(p_trade, '') = '' or p_trade = any (w.trades))
     and (coalesce(p_area, '') = '' or w.area = p_area)
     and (coalesce(p_province, '') = '' or w.province = p_province)
     and private.worker_matches(w, p_trade_any[1:30], p_terms[1:60])
   order by (w.last_active > now() - interval '30 days') desc, w.last_viewed_at asc nulls first, w.last_active desc, w.id
   limit least(greatest(coalesce(p_limit, 200), 1), 200) offset least(greatest(coalesce(p_offset, 0), 0), 10000);
$$;
revoke all on function public.list_workers(text, text, text, integer, integer, text[], text[]) from public;
grant execute on function public.list_workers(text, text, text, integer, integer, text[], text[]) to anon, authenticated;

-- busy jobs: the ids of open jobs whose number reached today's limit (15 phones per worker needed)
create or replace function public.full_jobs()
returns json
language sql
stable
security definer
set search_path = public
as $$
  select coalesce(json_agg(j.id), '[]'::json) from public.jobs j
   where j.status = 'open' and not j.held
     and (select count(distinct coalesce(c.device, c.ip_hash)) from public.contact_reveals c
           where c.job_id = j.id and c.created_at > now() - interval '1 day') >= private.job_daily_opens() * greatest(coalesce(j.workers_needed, 1), 1);
$$;
revoke all on function public.full_jobs() from public;
grant execute on function public.full_jobs() to anon, authenticated;

-- =====================================================================
-- Version 8.17 (22 Dec 2026): people manage their own jobs and profiles from a personal link, on any phone.
-- * A job's or profile's secret owner token in a link (karajobs.org/#my-job-… or #my-profile-…) is enough to manage it.
-- * Employers: pause (stop calls) and resume, edit, close or delete. An edit is checked again like a new job.
-- * Workers: change their kinds of work and area (hide, show and delete already exist).
-- =====================================================================
alter table public.jobs drop constraint if exists jobs_hold_reason_check;
alter table public.jobs add constraint jobs_hold_reason_check check (hold_reason is null or hold_reason in ('money_words', 'reports', 'paused', 'maybe_worker', 'both_sides', 'odd_pay', 'repeat'));

-- the job behind a manage link (token only), with what the manage page needs
create or replace function public.my_job_by_token(p_token uuid)
returns json
language plpgsql
stable
security definer
set search_path = public
as $$
declare
  j record;
begin
  select contact_mode, calls_closed, id, job_no, status, held, hold_reason, trade, other_work, area, area_other, province, when_day, workers_needed, wage, pay_unit,
         details, contact_pref, shown_at, created_at, times_shown
    into j from public.jobs where owner_token = p_token and p_token is not null;
  if not found then
    return null;
  end if;
  return json_build_object('contact_mode', j.contact_mode, 'calls_closed', j.calls_closed, 'ready', (select count(*) from public.job_ready r where r.job_id = j.id and r.answer is null), 'ready_all', (select count(*) from public.job_ready r where r.job_id = j.id), 'id', j.id, 'job_no', j.job_no, 'status', j.status, 'paused', j.held and j.hold_reason = 'paused',
    'held', j.held and coalesce(j.hold_reason, '') <> 'paused', 'ask_side', j.held and coalesce(j.hold_reason, '') = 'maybe_worker', 'trade', j.trade, 'other_work', j.other_work, 'area', j.area,
    'area_other', j.area_other, 'province', j.province, 'when_day', j.when_day, 'workers_needed', j.workers_needed, 'wage', j.wage,
    'pay_unit', j.pay_unit, 'details', j.details, 'contact_pref', j.contact_pref, 'shown_at', j.shown_at, 'created_at', j.created_at,
    'showing', j.status = 'open' and not j.held and public.job_showing_until(j.shown_at, j.when_day) > now(),
    'can_show_again', j.status = 'open' and not j.held and public.job_showing_until(j.shown_at, j.when_day) <= now()
                      and j.times_shown < 10 and j.created_at > now() - interval '30 days');
end;
$$;
revoke all on function public.my_job_by_token(uuid) from public;
grant execute on function public.my_job_by_token(uuid) to anon, authenticated;

-- pause = hidden and no new calls (uses the same «held» switch as the team, with its own reason); resume = shown again
create or replace function public.pause_my_job(p_token uuid, p_pause boolean)
returns json
language plpgsql
security definer
set search_path = public
as $$
declare
  j record;
begin
  select id, status, held, hold_reason into j from public.jobs where owner_token = p_token and p_token is not null for update;
  if not found or j.status <> 'open' then
    raise exception 'job_closed';
  end if;
  if p_pause then
    if j.held and coalesce(j.hold_reason, '') <> 'paused' then
      raise exception 'job_held';            -- held by the team: the owner can't change it
    end if;
    update public.jobs set held = true, hold_reason = 'paused' where id = j.id;
  else
    if j.held and j.hold_reason = 'paused' then
      update public.jobs set held = false, hold_reason = null where id = j.id;
    end if;
  end if;
  return public.my_job_by_token(p_token);
end;
$$;
revoke all on function public.pause_my_job(uuid, boolean) from public;
grant execute on function public.pause_my_job(uuid, boolean) to anon, authenticated;

-- edit: details, pay, number of workers, how to contact. Checked again like a new job.
create or replace function public.edit_my_job(p_token uuid, p_details text, p_wage int, p_pay_unit text, p_workers_needed int, p_contact_pref text)
returns json
language plpgsql
security definer
set search_path = public
as $$
declare
  j record;
  v_details text := nullif(btrim(regexp_replace(coalesce(p_details, ''), '\s+', ' ', 'g')), '');
begin
  select id, status into j from public.jobs where owner_token = p_token and p_token is not null for update;
  if not found or j.status <> 'open' then
    raise exception 'job_closed';
  end if;
  if (v_details is not null and char_length(v_details) > 300) or (p_wage is not null and p_wage not between 1 and 1000000)
     or coalesce(p_pay_unit, 'day') not in ('day', 'hour', 'job', 'month') or coalesce(p_workers_needed, 1) not between 1 and 50
     or coalesce(p_contact_pref, 'both') not in ('both', 'call', 'whatsapp') then
    raise exception 'bad_edit';
  end if;
  update public.jobs set details = v_details, wage = p_wage, pay_unit = coalesce(p_pay_unit, 'day'),
         workers_needed = coalesce(p_workers_needed, 1), contact_pref = coalesce(p_contact_pref, 'both'), verified = false,
         check_words = private.soft_money_words(coalesce(other_work, '') || ' ' || coalesce(v_details, ''))
   where id = j.id;
  if private.money_words(coalesce(v_details, '')) then
    update public.jobs set held = true, hold_reason = 'money_words' where id = j.id;
  end if;
  return public.my_job_by_token(p_token);
end;
$$;
revoke all on function public.edit_my_job(uuid, text, int, text, int, text) from public;
grant execute on function public.edit_my_job(uuid, text, int, text, int, text) to anon, authenticated;

-- workers: change kinds of work and area (same rules as registering)
create or replace function public.edit_my_worker_basics(p_token uuid, p_trades text[], p_area text, p_area_other text default null)
returns json
language plpgsql
security definer
set search_path = public
as $$
declare
  w record;
begin
  select id, trades into w from public.workers where owner_token = p_token and p_token is not null for update;
  if not found then
    raise exception 'not_worker';
  end if;
  if p_trades is null or cardinality(p_trades) not between 1 and 16 or coalesce(btrim(p_area), '') = '' or char_length(p_area) > 40
     or exists (select 1 from unnest(p_trades) t where t !~ '^[a-z]{2,20}$') then
    raise exception 'bad_edit';
  end if;
  update public.workers set trades = p_trades, area = p_area,
         area_other = case when p_area = 'other' then nullif(btrim(left(coalesce(p_area_other, ''), 40)), '') else null end,
         other_work = case when 'other' = any (p_trades) then other_work else null end
   where id = w.id;
  return public.my_worker(p_token);
end;
$$;
revoke all on function public.edit_my_worker_basics(uuid, text[], text, text) from public;
grant execute on function public.edit_my_worker_basics(uuid, text[], text, text) to anon, authenticated;

-- Alert emails as in 8.15; a job its owner paused is not «to check»
create or replace function private.send_signup_alert(p_to text default 'karajobs.media@gmail.com')
returns text
language plpgsql
security definer
set search_path = public
as $$
declare
  st record; v_key text; v_since timestamptz; v_now timestamptz := now();
  nw int; nj int; v_subject text; v_html text; w record; j record; v_result text;
  v_batch int; v_wait int; v_oldest timestamptz; v_held boolean;
  v_photos int; v_check int; v_todo text; v_reports int;
begin
  select * into st from private.alert_state where id = 1 for update;
  if st.day <> current_date then
    update private.alert_state set day = current_date, sent_today = 0 where id = 1;
    st.sent_today := 0;
  end if;
  if st.sent_today >= 90 then
    update private.alert_state set last_result = 'daily cap reached' where id = 1;
    return 'daily cap reached';
  end if;
  v_since := st.last_sent_at;
  select count(*) into nw from public.workers where created_at > v_since and created_at <= v_now;
  select count(*) into nj from public.jobs where created_at > v_since and created_at <= v_now;
  if nw = 0 and nj = 0 then
    return 'nothing new';
  end if;
  -- 8.12: wait until enough people have joined, unless a held job needs the team or someone has waited a day
  v_batch := greatest(1, coalesce(nullif(private.setting('alert_batch'), '')::int, 10));
  v_wait := greatest(1, coalesce(nullif(private.setting('alert_max_wait_hours'), '')::int, 24));
  select least((select min(created_at) from public.workers where created_at > v_since and created_at <= v_now),
               (select min(created_at) from public.jobs where created_at > v_since and created_at <= v_now)) into v_oldest;
  v_held := exists (select 1 from public.jobs where created_at > v_since and created_at <= v_now and held and hold_reason is not null and hold_reason not in ('paused', 'maybe_worker'));
  if nw + nj < v_batch and not v_held and v_oldest > v_now - make_interval(hours => v_wait) then
    return 'waiting: ' || (nw + nj) || ' of ' || v_batch;
  end if;
  begin
    select decrypted_secret into v_key from vault.decrypted_secrets where name = 'resend_api_key' limit 1;
  exception when others then v_key := null;
  end;
  if v_key is null or v_key = '' then
    update private.alert_state set last_result = 'no key in Vault (resend_api_key)' where id = 1;
    return 'no key in Vault (resend_api_key)';
  end if;
  v_subject := 'Kara: ' || nw || ' new worker' || case when nw = 1 then '' else 's' end || ', ' || nj || ' new job' || case when nj = 1 then '' else 's' end;
  v_html := '<div style="font-family:Arial,sans-serif;font-size:14px;color:#111">'
    || '<p><b>' || private.html_text(v_subject) || '</b> since ' || to_char(v_since at time zone 'Asia/Kabul', 'DD Mon HH24:MI') || ' (Kabul time).</p>';
  if nw > 0 then
    v_html := v_html || '<p><b>Workers</b></p><ul>';
    for w in select member_no, name, trades, other_work, province, area, area_other, listed from public.workers
              where created_at > v_since and created_at <= v_now order by created_at limit 40 loop
      v_html := v_html || '<li>No. ' || coalesce(w.member_no::text, '?') || ' · ' || private.html_text(w.name) || ' · '
        || private.html_text(array_to_string(array_replace(w.trades, 'other', coalesce('other: ' || w.other_work, 'other')), ', ')) || ' · ' || private.html_text(coalesce(w.province, 'kabul')) || ' / '
        || private.html_text(case when w.area = 'other' then coalesce(w.area_other, 'other') else w.area end)
        || case when w.listed then '' else ' · team only' end || '</li>';
    end loop;
    if nw > 40 then v_html := v_html || '<li>… and ' || (nw - 40) || ' more</li>'; end if;
    v_html := v_html || '</ul>';
  end if;
  if nj > 0 then
    v_html := v_html || '<p><b>Jobs</b></p><ul>';
    for j in select job_no, trade, other_work, province, area, area_other, workers_needed, held, hold_reason, check_words from public.jobs
              where created_at > v_since and created_at <= v_now order by created_at limit 40 loop
      v_html := v_html || '<li>#' || coalesce(j.job_no::text, '?') || ' · ' || private.html_text(case when j.trade = 'other' then coalesce(j.other_work, 'other') else j.trade end)
        || ' × ' || coalesce(j.workers_needed, 1) || ' · ' || private.html_text(coalesce(j.province, 'kabul')) || ' / '
        || private.html_text(case when j.area = 'other' then coalesce(j.area_other, 'other') else j.area end)
        || case when j.held and j.hold_reason = 'money_words' then ' · <b style="color:#9B1C1C">HELD: mentions fees/visa, check it</b>'
                when j.held then ' · <b>held for checking</b>'
                when j.check_words then ' · 👀 take a quick look' else '' end || '</li>';
    end loop;
    if nj > 40 then v_html := v_html || '<li>… and ' || (nj - 40) || ' more</li>'; end if;
    v_html := v_html || '</ul>';
  end if;
  -- 8.13: one line with what waits for the team (counts only)
  select count(*) into v_photos from public.workers wk join public.work_photos ph on ph.id = wk.photo_id where not ph.approved;
  select count(*) into v_check from public.jobs where coalesce(hold_reason, '') not in ('paused', 'maybe_worker') and status = 'open' and (held or coalesce(check_words, false) or not coalesce(verified, true));
  select (select count(*) from public.reports where device is not null and created_at > v_since)
       + (select count(*) from public.safety_reports where created_at > v_since) into v_reports;
  v_todo := concat_ws(' · ',
    case when v_reports > 0 then v_reports || ' new report' || case when v_reports = 1 then '' else 's' end end,
    case when v_photos > 0 then v_photos || ' work photo' || case when v_photos = 1 then '' else 's' end || ' to check' end,
    case when v_check > 0 then v_check || ' job' || case when v_check = 1 then '' else 's' end || ' to check' end);
  if v_todo <> '' then
    v_html := v_html || '<p><b>To do:</b> ' || private.html_text(v_todo) || ' (see the To do tab)</p>';
  end if;
  v_html := v_html || '<p><a href="https://karajobs.org/#admin">Open the team view</a> to see details and phone numbers.</p>'
    || '<p style="color:#777;font-size:12px">Kara sends this when ' || v_batch || ' people have joined, at once when a job is held for checking, or after ' || v_wait || ' hours if fewer joined. No phone numbers are put in emails.</p></div>';
  begin
    perform net.http_post(
      url := 'https://api.resend.com/emails',
      body := jsonb_build_object('from', 'Kara alerts <alerts@karajobs.org>', 'to', jsonb_build_array(p_to), 'subject', v_subject, 'html', v_html),
      headers := jsonb_build_object('Authorization', 'Bearer ' || v_key, 'Content-Type', 'application/json'));
    v_result := 'sent: ' || v_subject;
  exception when others then
    update private.alert_state set last_result = 'could not send (is pg_net switched on?): ' || left(sqlerrm, 120) where id = 1;
    return 'could not send (is pg_net switched on?)';
  end;
  update private.alert_state set last_sent_at = v_now, sent_today = sent_today + 1, last_result = v_result where id = 1;
  return v_result;
end;
$$;
revoke all on function private.send_signup_alert(text) from public;

-- ===== 8.19: monthly pay (above), no phone numbers inside names, typed work sorted into every kind (above) =====
create or replace function private.name_without_number(p text)
returns text
language sql
immutable
as $$
  select nullif(btrim(regexp_replace(regexp_replace(coalesce(p, ''), '[+]?[0-9۰-۹٠-٩]([ .()-]?[0-9۰-۹٠-٩]){6,}', ' ', 'g'), '\s+', ' ', 'g'), ' -.,،:'), '');
$$;

create or replace function private.clean_worker_name()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
begin
  new.name := coalesce(private.name_without_number(new.name), 'کارگر');
  return new;
end;
$$;
drop trigger if exists aa_clean_worker_name on public.workers;
create trigger aa_clean_worker_name before insert or update of name on public.workers for each row execute function private.clean_worker_name();

create or replace function private.clean_job_names()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
begin
  new.employer_name := private.name_without_number(new.employer_name);
  return new;
end;
$$;
drop trigger if exists aa_clean_job_names on public.jobs;
create trigger aa_clean_job_names before insert or update of employer_name on public.jobs for each row execute function private.clean_job_names();
revoke execute on function private.name_without_number(text), private.clean_worker_name(), private.clean_job_names() from public, anon, authenticated;

-- names already saved with a number inside
update public.workers set name = coalesce(private.name_without_number(name), 'کارگر') where name is distinct from coalesce(private.name_without_number(name), 'کارگر') and name ~ '[0-9۰-۹٠-٩]([ .()-]?[0-9۰-۹٠-٩]){6,}';
update public.jobs set employer_name = private.name_without_number(employer_name) where employer_name ~ '[0-9۰-۹٠-٩]([ .()-]?[0-9۰-۹٠-٩]){6,}';

-- ===== 8.20: people who post on the wrong side, and people who disturb: found, asked, and tidied up automatically =====
create or replace function private.seek_words(t text)   -- «I am looking for work» written in a job
returns boolean language sql immutable as $$
  select replace(coalesce(t, ''), '‌', ' ') ~* ('دنبال ?(ی ?)?(کار|وظیفه)(?! ?گر)|(کار|وظیفه) ?(می|مې) ?خواه[مي]|کار ?غواړم|بی ?کار ?(هستم|استم|می ?باشم|یم)|(کار|وظیفه) ?پیدا ?(کنم|شود)|به ?(کار|وظیفه)(?! ?گر) ?(نیاز|ضرورت|احتیاج)|(نیاز|ضرورت|احتیاج) ?به ?(کار|وظیفه)(?! ?گر)|استخدام ?شوم|هر ?(نوع )?(کار|وظیفه)[یي]?( ?ا[یي])? ?((هم|که) ?)*(باش[ده]|بود)'
    || '|i (need|want|am looking for|look for) (a |any )?(job|work)|looking for (a |any )?(job|work)|jobless');
$$;
create or replace function private.capital_words(t text)   -- asks the worker to bring money or become a partner: not a job
returns boolean language sql immutable as $$
  select replace(coalesce(t, ''), '‌', ' ') ~* '(دالر|دلار|افغانی|هزار|لک|پول)[^.،\n]{0,25}سرمایه|سرمایه ?(داشته|لازم|بیاور|بگذار)|شراکت|شریک ?(می ?خواه|شود|شوید|لازم|ضرورت)|invest(or|ment)|business partner';
$$;
create or replace function private.odd_pay(p_wage int, p_unit text)
returns boolean language sql immutable as $$
  select coalesce(p_wage, 0) > case coalesce(p_unit, 'day') when 'day' then 6000 when 'hour' then 1500 when 'month' then 200000 else 1000000 end;
$$;
create or replace function private.job_side_reason(p_id uuid, p_phone text, p_trade text, p_text text, p_wage int, p_unit text, p_company_ok boolean)
returns text language plpgsql stable security definer set search_path = public as $$
declare v_trades text[];
begin
  if private.capital_words(p_text) then return 'money_words'; end if;
  if (select count(*) from public.jobs where employer_phone = p_phone and id <> p_id and status = 'removed' and hold_reason in ('reports', 'money_words') and created_at > now() - interval '60 days') >= 1 then return 'repeat'; end if;
  if private.odd_pay(p_wage, p_unit) then return 'odd_pay'; end if;
  if coalesce(p_company_ok, false) or exists (select 1 from public.jobs where employer_phone = p_phone and role_ok) then return null; end if;
  if private.seek_words(p_text) then return 'maybe_worker'; end if;
  select trades into v_trades from public.workers where phone = p_phone and active order by created_at desc limit 1;
  if v_trades is not null and p_trade = any (v_trades) then return 'maybe_worker'; end if;
  return null;
end; $$;

create or replace function private.jobs_side_check()
returns trigger language plpgsql security definer set search_path = public as $$
declare v text;
begin
  if not new.held then
    v := private.job_side_reason(new.id, new.employer_phone, new.trade, concat_ws(' ', new.details, new.other_work, new.employer_name, new.landmark), new.wage, new.pay_unit, new.company_verified);
    if v is not null then new.held := true; new.hold_reason := v; new.side_asked_at := now(); end if;
  end if;
  -- the same person posting the same job again: the older copy steps aside
  update public.jobs set status = 'removed', auto_removed = 'posted again' where employer_phone = new.employer_phone and id <> new.id and status = 'open' and trade = new.trade
     and coalesce(other_work, '') = coalesce(new.other_work, '') and coalesce(province, 'kabul') = coalesce(new.province, 'kabul') and area = new.area and created_at > now() - interval '7 days';
  return new;
end; $$;
drop trigger if exists zzz_jobs_side_check on public.jobs;
create trigger zzz_jobs_side_check before insert on public.jobs for each row execute function private.jobs_side_check();

-- the other order: the job came first, then the same number registered as a worker of the same kind
create or replace function private.workers_side_check()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  update public.jobs set held = true, hold_reason = 'maybe_worker', side_asked_at = now()
   where employer_phone = new.phone and status = 'open' and not held and not role_ok and not coalesce(company_verified, false) and trade = any (new.trades) and created_at > now() - interval '7 days';
  return null;
end; $$;
drop trigger if exists zzz_workers_side_check on public.workers;
create trigger zzz_workers_side_check after insert on public.workers for each row execute function private.workers_side_check();

-- once the team (or the poster) says «this is a real employer», that number is never asked again
create or replace function private.jobs_clear_hold_reason()
returns trigger language plpgsql as $$
begin
  if old.held and not new.held then
    if old.hold_reason in ('maybe_worker', 'both_sides', 'odd_pay', 'repeat') then new.role_ok := true; end if;
    new.hold_reason := null;
  end if;
  return new;
end; $$;

-- the poster answers with one tap (manage key only)
create or replace function public.answer_job_side(p_token uuid, p_side text)
returns json language plpgsql security definer set search_path = public as $$
declare j record; v_worker boolean;
begin
  select id, employer_phone, trade, hold_reason, status into j from public.jobs where owner_token = p_token and p_token is not null for update;
  if not found or j.status <> 'open' then raise exception 'job_closed'; end if;
  if p_side = 'work' then
    update public.jobs set status = 'removed', outcome = 'not_needed', auto_removed = 'wanted work' where id = j.id;
    return json_build_object('result', 'removed');
  elsif p_side = 'hire' then
    if j.hold_reason is distinct from 'maybe_worker' then return json_build_object('result', 'same'); end if;
    v_worker := exists (select 1 from public.workers where phone = j.employer_phone and active and j.trade = any (trades)) or exists (select 1 from public.reports where job_id = j.id and reason = 'seeker');
    if v_worker then
      update public.jobs set hold_reason = 'both_sides' where id = j.id;   -- same number, same work on both sides: the team looks first
      return json_build_object('result', 'team');
    end if;
    update public.jobs set held = false where id = j.id;
    return json_build_object('result', 'live');
  end if;
  raise exception 'bad_side';
end; $$;
revoke all on function public.answer_job_side(uuid, text) from public;
grant execute on function public.answer_job_side(uuid, text) to anon, authenticated;

-- every night: what nobody answered is taken down, and a number the team removed twice for money or scam reports is blocked
create or replace function private.side_cleanup()
returns json language plpgsql security definer set search_path = public as $$
declare n1 int; n2 int; n3 int;
begin
  update public.jobs set status = 'removed', auto_removed = 'no answer: wrong side' where status = 'open' and held and hold_reason = 'maybe_worker' and coalesce(side_asked_at, created_at) < now() - interval '2 days';
  get diagnostics n1 = row_count;
  update public.jobs set status = 'removed', auto_removed = 'not confirmed in 7 days' where status = 'open' and held and hold_reason in ('both_sides', 'odd_pay', 'repeat') and coalesce(side_asked_at, created_at) < now() - interval '7 days';
  get diagnostics n2 = row_count;
  insert into public.blocked_phones (phone, reason)
    select employer_phone, 'automatic: removed ' || count(*) || ' times for money or scam reports' from public.jobs
     where status = 'removed' and auto_removed is null and hold_reason in ('reports', 'money_words') and employer_phone is not null and created_at > now() - interval '60 days' group by employer_phone having count(*) >= 2
    on conflict (phone) do nothing;
  get diagnostics n3 = row_count;
  return json_build_object('wrong_side', n1, 'unconfirmed', n2, 'blocked', n3);
end; $$;
do $$ begin
  if exists (select 1 from pg_extension where extname = 'pg_cron') then
    perform cron.schedule('kara-side-cleanup', '15 22 * * *', 'select private.side_cleanup()');
  end if;
exception when others then raise notice 'side cleanup not scheduled: %', sqlerrm;
end $$;
revoke execute on function private.seek_words(text), private.capital_words(text), private.odd_pay(int, text), private.job_side_reason(uuid, text, text, text, int, text, boolean), private.jobs_side_check(), private.workers_side_check(), private.side_cleanup() from public, anon, authenticated;

-- 23 Dec 2026: the form used to choose «daily» by itself. Employers confirmed that 10,000-20,000 was meant per month: those jobs become monthly and stay visible
update public.jobs set pay_unit = 'month' where status = 'open' and pay_unit = 'day' and wage between 5000 and 200000 and created_at < timestamptz '2026-12-24 12:00+00';
update public.jobs set held = false where status = 'open' and held and hold_reason = 'odd_pay' and not private.odd_pay(wage, pay_unit);
-- once over the jobs that are open now (a job the team releases is never picked up again)
update public.jobs j set held = true, side_asked_at = now(), hold_reason = private.job_side_reason(j.id, j.employer_phone, j.trade, concat_ws(' ', j.details, j.other_work, j.employer_name, j.landmark), j.wage, j.pay_unit, j.company_verified)
 where j.status = 'open' and not j.held and not j.role_ok
   and private.job_side_reason(j.id, j.employer_phone, j.trade, concat_ws(' ', j.details, j.other_work, j.employer_name, j.landmark), j.wage, j.pay_unit, j.company_verified) is not null;
-- and once over work that people typed by hand
update public.workers set trades = private.auto_trades(trades, other_work) where 'other' = any (trades) and other_work is not null and private.auto_trades(trades, other_work) <> trades;

-- ===== 8.21: notifications. A phone that said yes gets: new jobs in the worker's province and kinds of work; for employers, new matching workers and questions about their job =====
-- 8.28: the database's own clock (the rest of it stands at the end of this file)
create table if not exists private.clock_state (id int primary key default 1 check (id = 1), last_check timestamptz, last_wake timestamptz, req_id bigint, last_status int, fails int not null default 0);
insert into private.clock_state (id) values (1) on conflict do nothing;
alter table private.clock_state enable row level security; revoke all on private.clock_state from public, anon, authenticated;
alter table public.workers add column if not exists wage_want text;          -- 8.33: what they expect: d1-d3 a day, m1-m3 a month, talk
alter table public.workers add column if not exists free_days text;          -- 8.33: all, some, weekend
alter table public.workers add column if not exists number_doubt_at timestamptz;   -- 8.33: two different employers said the number is wrong
create or replace function private.worker_level(p_exp text, p_tools boolean, p_days text) returns int language sql immutable as $$ select case when p_exp is not null and p_tools is not null and p_days is not null then 2 when p_exp is not null then 1 else 0 end; $$;
revoke execute on function private.worker_level(text, boolean, text) from public, anon, authenticated;
create or replace function private.clock_key() returns text language plpgsql stable security definer set search_path = public as $$   -- kept in the vault, like the email key: in no file and in no backup
declare k text; begin execute 'select decrypted_secret from vault.decrypted_secrets where name = ''github_clock_key'' limit 1' into k; return nullif(k, ''); exception when others then return null; end; $$;
revoke execute on function private.clock_key() from public, anon, authenticated;
create table if not exists public.push_subs (
  id bigint generated always as identity primary key,
  endpoint text not null unique check (char_length(endpoint) between 20 and 1000 and endpoint ~ '^https://'),
  p256dh text not null check (char_length(p256dh) between 40 and 200),
  auth text not null check (char_length(auth) between 10 and 100),
  worker_id uuid references public.workers(id) on delete cascade,
  employer_phone text,
  lang text not null default 'fa' check (lang in ('fa', 'ps', 'en')),
  created_at timestamptz not null default now(),
  jobs_seen_at timestamptz not null default now(),
  workers_seen_at timestamptz not null default now(),
  last_sent_at timestamptz,
  sent_day date,
  sent_today int not null default 0
);
alter table public.push_subs add column if not exists morning_on date;   -- 8.28
alter table public.push_subs add column if not exists tip_at timestamptz;
alter table public.push_subs enable row level security;
revoke all on public.push_subs from public, anon, authenticated;
create index if not exists push_subs_worker on public.push_subs (worker_id);
create table if not exists private.push_once (sub_id bigint not null references public.push_subs(id) on delete cascade, kind text not null, ref text not null, at timestamptz not null default now(), primary key (sub_id, kind, ref));

create or replace function public.save_push(p_endpoint text, p_p256dh text, p_auth text, p_lang text default 'fa', p_worker_token uuid default null, p_job_token uuid default null)
returns json language plpgsql security definer set search_path = public as $$
declare w uuid; e text;
begin
  if p_worker_token is not null then select id into w from public.workers where owner_token = p_worker_token; end if;
  if p_job_token is not null then select employer_phone into e from public.jobs where owner_token = p_job_token; end if;
  if w is null and e is null then raise exception 'not_registered'; end if;   -- only for people who registered or posted
  if (select count(*) from public.push_subs) >= 50000 then raise exception 'busy'; end if;
  insert into public.push_subs (endpoint, p256dh, auth, lang, worker_id, employer_phone) values (p_endpoint, p_p256dh, p_auth, coalesce(p_lang, 'fa'), w, e)
    on conflict (endpoint) do update set p256dh = excluded.p256dh, auth = excluded.auth, lang = excluded.lang, worker_id = coalesce(excluded.worker_id, push_subs.worker_id), employer_phone = coalesce(excluded.employer_phone, push_subs.employer_phone);
  return json_build_object('on', true, 'worker', w is not null, 'employer', e is not null);
end; $$;
create or replace function public.drop_push(p_endpoint text)
returns boolean language plpgsql security definer set search_path = public as $$
declare v boolean;
begin delete from public.push_subs where endpoint = p_endpoint; v := found; perform private.choose_needs_bell(); return v; end; $$;
revoke all on function public.save_push(text, text, text, text, uuid, uuid), public.drop_push(text) from public;
grant execute on function public.save_push(text, text, text, text, uuid, uuid), public.drop_push(text) to anon, authenticated;

-- What should be sent now. Each answer is marked as sent here, so nothing is ever sent twice. Sent at any hour, silent at night; at most 2 a day per phone, 4 hours apart (a question about someone's own job may come once at any time of day)
create or replace function private.push_due(p_now timestamptz default now(), p_max int default 500)
returns json language plpgsql security definer set search_path = public as $$
declare s record; j record; o jsonb := '[]'::jsonb; v_hour int := extract(hour from p_now at time zone 'Asia/Kabul'); v_day date := (p_now at time zone 'Asia/Kabul')::date; n int := 0; m jsonb; v_calm boolean; v_last timestamptz; v_today int; v_silent int;
begin
  perform pg_advisory_xact_lock(828);   -- 8.28.1: never at the same time as a database update
  -- 8.22.2: messages go out at any hour; from 22:00 to 6:00 Kabul time they arrive without sound
  for s in select p.*, w.trades, w.province as wprov, w.phone as wphone, (w.active and coalesce(w.listed, true)) as wok, w.owner_token as wtoken, w.voice_id as wvoice, w.photo_id as wphoto from public.push_subs p left join public.workers w on w.id = p.worker_id order by p.last_sent_at nulls first, p.id loop
    exit when n >= p_max; m := null;
    v_calm := (s.last_sent_at is null or s.last_sent_at < p_now - interval '4 hours') and (s.sent_day is distinct from v_day or s.sent_today < 2);
    -- 1. a question about their own job
    if s.employer_phone is not null then
      select id, job_no, trade, province, owner_token into j from public.jobs where employer_phone = s.employer_phone and status = 'open' and held and hold_reason = 'maybe_worker' and coalesce(side_asked_at, created_at) between p_now - interval '40 hours' and p_now - interval '10 minutes'
         and not exists (select 1 from private.push_once where sub_id = s.id and kind = 'ask' and ref = jobs.id::text) order by created_at desc limit 1;
      if found then insert into private.push_once (sub_id, kind, ref) values (s.id, 'ask', j.id::text); m := jsonb_build_object('kind', 'ask', 'trade', j.trade, 'province', j.province, 'url', '#my-job-' || j.owner_token); end if;
    end if;
    -- 8.22: the employer said «call me»: the worker hears it once, straight away
    if m is null and s.worker_id is not null then
      select r.id, x.job_no, x.trade, x.province into j from public.job_ready r join public.jobs x on x.id = r.job_id where r.worker_id = s.worker_id and r.answer = 'call_me' and x.status = 'open' and r.answered_at > p_now - interval '14 hours' and r.answered_at <= p_now
         and not exists (select 1 from private.push_once where sub_id = s.id and kind = 'callme' and ref = r.id::text) order by r.answered_at desc limit 1;
      if found then insert into private.push_once (sub_id, kind, ref) values (s.id, 'callme', j.id::text); m := jsonb_build_object('kind', 'callme', 'trade', j.trade, 'province', coalesce(j.province, 'kabul'), 'url', '#j-' || j.job_no); end if;
    end if;
    -- 8.34: a worker reported this employer for asking for money: warn the others he reached, once and at once
    if m is null and s.worker_id is not null then
      insert into private.push_once (sub_id, kind, ref) select s.id, 'warn', r.id::text from public.worker_reveals r join public.jobs y on y.id = r.job_id where r.worker_id = s.worker_id and y.stop_reason = 'asked_money' and r.said is distinct from 'asked_money' and r.created_at > p_now - interval '14 days' order by r.id desc limit 1 on conflict do nothing;
      if found then m := jsonb_build_object('kind', 'warn', 'n', 1, 'province', coalesce(s.wprov, 'kabul'), 'url', '#me'); end if;
    end if;
    -- 8.34: the day after, in the daytime: did he call? This shows real contact and catches scams
    if m is null and s.worker_id is not null and v_hour between 9 and 19 then
      insert into private.push_once (sub_id, kind, ref) select s.id, 'asked', r.id::text from public.worker_reveals r join public.jobs y on y.id = r.job_id where r.worker_id = s.worker_id and r.said is null and y.stop_reason is distinct from 'asked_money' and r.created_at < p_now - interval '18 hours' and r.created_at > p_now - interval '3 days' order by r.id desc limit 1 on conflict do nothing;
      if found then m := jsonb_build_object('kind', 'asked', 'n', 1, 'province', coalesce(s.wprov, 'kabul'), 'url', '#me'); end if;
    end if;
    -- 8.33: two employers said this worker's number is wrong: tell them once, their profile is paused until they confirm
    if m is null and s.worker_id is not null then
      insert into private.push_once (sub_id, kind, ref) select s.id, 'number', x.number_doubt_at::text from public.workers x where x.id = s.worker_id and x.number_doubt_at is not null on conflict do nothing;
      if found then m := jsonb_build_object('kind', 'number', 'n', 1, 'province', coalesce(s.wprov, 'kabul'), 'url', '#me'); end if;
    end if;
    -- 8.31.1: people are ready for the employer's job. The first message at once; then in the daytime only, at least six hours apart, two a day; after three without any reaction one a day
    v_last := null; v_today := 0; v_silent := 0;
    if m is null and s.employer_phone is not null then
      select max(at), count(*) filter (where (at at time zone 'Asia/Kabul')::date = v_day), count(*) filter (where at > coalesce((select max(a.answered_at) from public.job_ready a join public.jobs y on y.id = a.job_id where y.employer_phone = s.employer_phone), '-infinity'::timestamptz))
        into v_last, v_today, v_silent from private.push_once where sub_id = s.id and kind = 'ready';
    end if;
    if m is null and s.employer_phone is not null and (v_last is null or (v_last < p_now - interval '24 hours' and (v_silent < 3 or v_hour between 8 and 20)) or (v_silent < 3 and v_today < 2 and v_hour between 8 and 20 and v_last < p_now - interval '6 hours')) then
      select x.owner_token, x.trade, x.province, count(*) as c, max(r.id) as top into j from public.job_ready r join public.jobs x on x.id = r.job_id where x.employer_phone = s.employer_phone and x.status = 'open' and not x.held and r.answer is null and r.created_at <= p_now
         and r.id > coalesce((select max(ref::bigint) from private.push_once where sub_id = s.id and kind = 'ready'), 0) group by x.id, x.owner_token, x.trade, x.province order by max(r.id) desc limit 1;
      if found then insert into private.push_once (sub_id, kind, ref, at) values (s.id, 'ready', j.top::text, p_now) on conflict do nothing; m := jsonb_build_object('kind', 'ready', 'n', j.c, 'trade', j.trade, 'province', coalesce(j.province, 'kabul'), 'url', '#my-job-' || j.owner_token); end if;
    end if;
    -- 2. a worker: new jobs of their kind in their province
    if m is null and v_calm and s.worker_id is not null and s.wok then
      select count(*) as c, (array_agg(x.trade order by x.created_at desc))[1] as trade, (array_agg(x.job_no order by x.created_at desc))[1] as job_no, max(x.created_at) as latest into j from public.jobs x
       where x.status = 'open' and not x.held and not x.calls_closed and x.created_at > greatest(s.jobs_seen_at, p_now - interval '2 days') and x.created_at < p_now - interval '3 minutes' and coalesce(x.province, 'kabul') = coalesce(s.wprov, 'kabul')
         and x.trade <> 'other' and x.trade = any (s.trades) and x.employer_phone is distinct from s.wphone;
      if j.c > 0 then update public.push_subs set jobs_seen_at = j.latest where id = s.id; m := jsonb_build_object('kind', 'jobs', 'n', j.c, 'trade', j.trade, 'province', coalesce(s.wprov, 'kabul'), 'url', case when j.c = 1 and j.job_no is not null then '#j-' || j.job_no else '#mj' end); end if;
    end if;
    -- 3. an employer: new workers of the kind they need (once a day)
    if m is null and v_calm and s.employer_phone is not null and s.workers_seen_at < p_now - interval '20 hours' then
      select x.id, x.trade, x.province, (select count(*) from public.workers w where w.active and coalesce(w.listed, true) and x.trade = any (w.trades) and coalesce(w.province, 'kabul') = coalesce(x.province, 'kabul') and w.created_at > greatest(s.workers_seen_at, x.created_at) and w.phone <> s.employer_phone) as c into j
        from public.jobs x where x.employer_phone = s.employer_phone and x.status = 'open' and not x.held and x.trade <> 'other' order by x.created_at desc limit 1;
      if found and j.c > 0 then update public.push_subs set workers_seen_at = p_now where id = s.id; m := jsonb_build_object('kind', 'workers', 'n', j.c, 'trade', j.trade, 'province', coalesce(j.province, 'kabul'), 'url', '#mw-' || j.id); end if;
    end if;
    -- 4. an employer: still looking? (once per job, after three days)
    if m is null and v_calm and s.employer_phone is not null then
      select id, trade, province, owner_token into j from public.jobs where employer_phone = s.employer_phone and status = 'open' and not held and created_at between p_now - interval '10 days' and p_now - interval '3 days'
         and not exists (select 1 from private.push_once where sub_id = s.id and kind = 'still' and ref = jobs.id::text) order by created_at desc limit 1;
      if found then insert into private.push_once (sub_id, kind, ref) values (s.id, 'still', j.id::text); m := jsonb_build_object('kind', 'still', 'trade', j.trade, 'province', coalesce(j.province, 'kabul'), 'url', '#my-job-' || j.owner_token); end if;
    end if;
    -- 5. 8.28: good morning (8 to 11 o'clock in Kabul, once a day): what is really open near this worker; without news a small tip, every third day. It never delays a real job message
    if m is null and v_hour between 8 and 10 and s.worker_id is not null and s.wok and s.morning_on is distinct from v_day and (s.last_sent_at is null or s.last_sent_at < p_now - interval '10 hours') then
      select count(*) filter (where coalesce(x.province, 'kabul') = coalesce(s.wprov, 'kabul')) as near, count(*) filter (where x.created_at > p_now - interval '1 day') as fresh into j
        from public.jobs x where x.status = 'open' and not x.held and not x.calls_closed and x.employer_phone is distinct from s.wphone and public.job_showing_until(x.shown_at, x.when_day) > p_now;
      if j.near > 0 then m := jsonb_build_object('kind', 'morning', 'n', j.near, 'province', coalesce(s.wprov, 'kabul'), 'url', '#jobs');
      elsif j.fresh > 0 then m := jsonb_build_object('kind', 'country', 'n', j.fresh, 'province', coalesce(s.wprov, 'kabul'), 'url', '#jobs');
      elsif s.tip_at is null or s.tip_at < p_now - interval '70 hours' then m := jsonb_build_object('kind', 'tip', 'n', case when s.wvoice is null then 1 when s.wphoto is null then 2 else 3 end, 'province', coalesce(s.wprov, 'kabul'), 'url', '#me'); end if;
      if m is not null then update public.push_subs set morning_on = v_day, tip_at = case when m ->> 'kind' = 'tip' then p_now else tip_at end where id = s.id; end if;
    end if;
    if m is not null then
      if m ->> 'kind' not in ('morning', 'country', 'tip') then update public.push_subs set last_sent_at = p_now, sent_today = case when sent_day = v_day then sent_today + 1 else 1 end, sent_day = v_day where id = s.id; end if;
      o := o || jsonb_build_array(m || jsonb_build_object('quiet', v_hour >= 22 or v_hour < 6, 'id', s.id, 'endpoint', s.endpoint, 'p256dh', s.p256dh, 'auth', s.auth, 'lang', s.lang)); n := n + 1;
    end if;
  end loop;
  return o::json;
end; $$;
create or replace function private.push_gone(p_ids bigint[])   -- the phone removed Kara or switched notifications off
returns int language plpgsql security definer set search_path = public as $$ declare n int; begin delete from public.push_subs where id = any (p_ids); get diagnostics n = row_count; perform private.choose_needs_bell(); return n; end; $$;
revoke execute on function private.push_due(timestamptz, int), private.push_gone(bigint[]) from public, anon, authenticated;
create or replace function public.team_push_count()
returns json language sql stable security definer set search_path = public as $$
  select case when private.is_owner() then (select json_build_object('phones', count(*), 'workers', count(worker_id), 'employers', count(employer_phone), 'today', coalesce(sum(sent_today) filter (where sent_day = (now() at time zone 'Asia/Kabul')::date), 0), 'morning', count(*) filter (where morning_on = (now() at time zone 'Asia/Kabul')::date),
    'clock', (select json_build_object('key', private.clock_key() is not null, 'check', last_check, 'wake', last_wake, 'status', last_status, 'fails', fails) from private.clock_state where id = 1)) from public.push_subs) end;
$$;
revoke all on function public.team_push_count() from public; grant execute on function public.team_push_count() to authenticated;

-- ===== 8.22: «I am ready». The employer may choose who calls: workers send their profile with one tap, the employer answers with one tap, and nobody waits for ever =====
grant select (contact_mode) on public.jobs to anon, authenticated;
create table if not exists public.job_ready (
  id bigint generated always as identity primary key,
  job_id uuid not null references public.jobs(id) on delete cascade,
  worker_id uuid not null references public.workers(id) on delete cascade,
  created_at timestamptz not null default now(),
  answer text check (answer in ('called', 'call_me', 'no')),
  answered_at timestamptz,
  unique (job_id, worker_id)
);
alter table public.job_ready enable row level security;
revoke all on public.job_ready from public, anon, authenticated;
create index if not exists job_ready_worker on public.job_ready (worker_id, created_at desc);

create or replace function private.ready_opens(p timestamptz)   -- no answer: the number opens after 4 hours in the daytime, or at 11:00 the next morning
returns timestamptz language sql immutable as $$
  select case when h < 7 then (d + interval '11 hours') at time zone 'Asia/Kabul' when h >= 17 then (d + interval '35 hours') at time zone 'Asia/Kabul' else p + interval '4 hours' end
    from (select extract(hour from p at time zone 'Asia/Kabul') as h, date_trunc('day', p at time zone 'Asia/Kabul') as d) x;
$$;
create or replace function private.choose_needs_bell()   -- «I choose first» only works while the employer can hear Kara: bell off = direct calls again
returns void language sql security definer set search_path = public as $$
  update public.jobs j set contact_mode = 'direct' where contact_mode = 'choose' and status = 'open' and not exists (select 1 from public.push_subs p where p.employer_phone = j.employer_phone);
$$;
create or replace function public.set_contact_mode(p_token uuid, p_mode text)
returns json language plpgsql security definer set search_path = public as $$
declare j record;
begin
  select id, employer_phone, status into j from public.jobs where owner_token = p_token and p_token is not null for update;
  if not found or j.status <> 'open' then raise exception 'job_closed'; end if;
  if p_mode not in ('direct', 'choose') then raise exception 'bad_mode'; end if;
  if p_mode = 'choose' and not exists (select 1 from public.push_subs where employer_phone = j.employer_phone) then raise exception 'need_bell'; end if;
  update public.jobs set contact_mode = p_mode where id = j.id;
  return public.my_job_by_token(p_token);
end; $$;

create or replace function public.say_ready(p_job uuid, p_worker_token uuid)
returns json language plpgsql security definer set search_path = public as $$
declare w record; j record; r record;
begin
  select id, phone, active into w from public.workers where owner_token = p_worker_token and p_worker_token is not null;
  if not found or not w.active then raise exception 'not_worker'; end if;
  select id, employer_phone, workers_needed, contact_mode into j from public.jobs where id = p_job and status = 'open' and not held and public.job_showing_until(shown_at, when_day) > now();
  if not found then raise exception 'job_closed'; end if;
  if j.employer_phone = w.phone then raise exception 'own_job'; end if;
  if j.contact_mode <> 'choose' then raise exception 'direct_calls'; end if;
  select * into r from public.job_ready where job_id = j.id and worker_id = w.id;
  if not found then
    if (select count(*) from public.job_ready where worker_id = w.id and created_at > now() - interval '1 day') >= 10 then raise exception 'too_many_ready'; end if;
    if (select count(*) from public.job_ready where job_id = j.id) >= 20 * greatest(coalesce(j.workers_needed, 1), 1) then raise exception 'job_full'; end if;
    insert into public.job_ready (job_id, worker_id) values (j.id, w.id) returning * into r;
  end if;
  return json_build_object('job_id', r.job_id, 'answer', r.answer, 'opens_at', private.ready_opens(r.created_at));
end; $$;
create or replace function public.my_ready(p_worker_token uuid)
returns json language sql stable security definer set search_path = public as $$
  select coalesce(json_agg(json_build_object('job_id', r.job_id, 'answer', r.answer, 'opens_at', private.ready_opens(r.created_at), 'open', r.answer = 'call_me' or (r.answer is null and private.ready_opens(r.created_at) <= now()))), '[]'::json)
    from public.job_ready r join public.workers w on w.id = r.worker_id where w.owner_token = p_worker_token and p_worker_token is not null and r.created_at > now() - interval '14 days';
$$;
-- the number, for a worker who said «ready»: when the employer said «call me», or when nobody answered in time (then the usual daily limit counts)
create or replace function public.job_contact_ready(p_job uuid, p_worker_token uuid, p_device text)
returns json language plpgsql security definer set search_path = public as $$
declare j record; r record; v_dev text := left(nullif(p_device, ''), 64);
begin
  select id, employer_phone, contact_pref, workers_needed into j from public.jobs where id = p_job and status = 'open' and not held;
  if not found then raise exception 'job_closed'; end if;
  if v_dev is not null and exists (select 1 from public.blocked_devices where device = v_dev) then raise exception 'blocked_device'; end if;
  select x.* into r from public.job_ready x join public.workers w on w.id = x.worker_id where x.job_id = p_job and w.owner_token = p_worker_token and p_worker_token is not null;
  if not found then raise exception 'choose_first'; end if;
  if r.answer is distinct from 'call_me' then
    if r.answer is not null or private.ready_opens(r.created_at) > now() then raise exception 'wait_answer'; end if;
    if not exists (select 1 from public.contact_reveals where job_id = p_job and device = v_dev and created_at > now() - interval '1 day')
       and (select count(distinct coalesce(device, ip_hash)) from public.contact_reveals where job_id = p_job and created_at > now() - interval '1 day') >= private.job_daily_opens() * greatest(coalesce(j.workers_needed, 1), 1) then raise exception 'job_full'; end if;
  end if;
  insert into public.contact_reveals (job_id, device, ip_hash) values (p_job, v_dev, public.client_ip_hash());
  return json_build_object('phone', j.employer_phone, 'pref', j.contact_pref);
end; $$;
-- the employer's list (their own key only; no phone numbers in it)
create or replace function public.job_ready_list(p_token uuid)
returns json language sql stable security definer set search_path = public as $$
  select coalesce(json_agg(json_build_object('id', w.id, 'member_no', w.member_no, 'name', w.name, 'trades', w.trades, 'other_work', w.other_work, 'area', w.area, 'area_other', w.area_other, 'province', w.province, 'experience', w.experience, 'intro', w.intro, 'own_tools', w.own_tools, 'wage', w.wage_want, 'days', w.free_days,
      'voice_id', w.voice_id, 'photo_id', (select ph.id from public.work_photos ph where ph.id = w.photo_id and ph.approved), 'last_active', w.last_active, 'joined', w.created_at, 'at', r.created_at, 'answer', r.answer,
      'phone', case when j.status = 'open' and (not j.held or j.hold_reason = 'paused') and exists (select 1 from public.worker_reveals o where o.job_id = j.id and o.worker_id = w.id) then w.phone end)   -- 8.31: they offered themselves for this very job, so its employer sees the number at once
      order by (r.answer is not null), private.worker_level(w.experience, w.own_tools, w.free_days) desc, (w.area = j.area) desc, r.created_at), '[]'::json)
    from public.job_ready r join public.jobs j on j.id = r.job_id join public.workers w on w.id = r.worker_id and w.active where j.owner_token = p_token and p_token is not null;
$$;
create or replace function public.answer_ready(p_token uuid, p_worker uuid, p_answer text)
returns json language plpgsql security definer set search_path = public as $$
declare r record;
begin
  if p_answer not in ('called', 'call_me', 'no') then raise exception 'bad_answer'; end if;
  select x.id, w.phone into r from public.job_ready x join public.jobs j on j.id = x.job_id join public.workers w on w.id = x.worker_id where j.owner_token = p_token and p_token is not null and j.status = 'open' and x.worker_id = p_worker for update of x;
  if not found then raise exception 'job_closed'; end if;
  update public.job_ready set answer = p_answer, answered_at = now() where id = r.id;
  return json_build_object('answer', p_answer, 'phone', null);   -- 8.34: numbers only come through the one gate
end; $$;
revoke all on function public.set_contact_mode(uuid, text), public.say_ready(uuid, uuid), public.my_ready(uuid), public.job_contact_ready(uuid, uuid, text), public.job_ready_list(uuid), public.answer_ready(uuid, uuid, text) from public;
grant execute on function public.set_contact_mode(uuid, text), public.say_ready(uuid, uuid), public.my_ready(uuid), public.job_contact_ready(uuid, uuid, text), public.job_ready_list(uuid), public.answer_ready(uuid, uuid, text) to anon, authenticated;
revoke execute on function private.ready_opens(timestamptz), private.choose_needs_bell() from public, anon, authenticated;

-- =====================================================================
-- Version 8.27 (26 Dec 2026): employers' numbers are hidden. The employer chooses among the workers;
-- if they want calls, five different phones at most, then the number closes for good.
-- =====================================================================
do $$ begin
  if not exists (select 1 from information_schema.columns where table_schema = 'public' and table_name = 'jobs' and column_name = 'calls_closed') then
    alter table public.jobs add column calls_closed boolean not null default false;
    -- once only: every job that was open before this version stays visible, but its number is closed
    update public.jobs set held = false, hold_reason = null where status = 'open' and held and hold_reason = 'paused' and job_no in (8, 11, 12, 4, 10, 26, 18);
    update public.jobs set calls_closed = true where status = 'open' and contact_mode = 'direct';
  end if;
end $$;
alter table public.jobs alter column contact_mode set default 'choose';
alter table public.push_subs alter column jobs_seen_at set default now() - interval '2 days';   -- a new 🔔 also hears about jobs of the last two days
grant select (calls_closed) on public.jobs to anon, authenticated;

create or replace function private.ready_opens(p timestamptz)   -- 8.27: a number never opens by itself any more, only when the employer says «call me»
returns timestamptz language sql immutable as $$ select p + interval '10 years'; $$;
create or replace function private.choose_needs_bell()   -- 8.27: «I choose» no longer needs the bell, so nothing falls back to open numbers
returns void language plpgsql security definer set search_path = public as $$ begin return; end; $$;
revoke execute on function private.ready_opens(timestamptz), private.choose_needs_bell() from public, anon, authenticated;

create or replace function public.set_contact_mode(p_token uuid, p_mode text)
returns json language plpgsql security definer set search_path = public as $$
declare j record;
begin
  select id, status, calls_closed into j from public.jobs where owner_token = p_token and p_token is not null for update;
  if not found or j.status <> 'open' then raise exception 'job_closed'; end if;
  if p_mode not in ('direct', 'choose') then raise exception 'bad_mode'; end if;
  if p_mode = 'direct' and (j.calls_closed or (select count(distinct coalesce(device, ip_hash)) from public.contact_reveals where job_id = j.id) >= private.job_daily_opens()) then raise exception 'calls_closed'; end if;
  update public.jobs set contact_mode = p_mode, calls_closed = false where id = j.id;
  return public.my_job_by_token(p_token);
end; $$;

create or replace function public.job_contact(p_job uuid, p_device text)
returns json language plpgsql security definer set search_path = public as $$
declare j record; v_dev text := left(nullif(p_device, ''), 64); v_ip text := public.client_ip_hash(); n int;
begin
  select id, employer_phone, contact_pref, contact_mode, calls_closed into j from public.jobs
   where id = p_job and status = 'open' and not held and public.job_showing_until(shown_at, when_day) > now() for update;   -- one at a time: never a sixth
  if not found then raise exception 'job_closed'; end if;
  if j.contact_mode = 'choose' then raise exception 'choose_first'; end if;
  if v_dev is not null and exists (select 1 from public.blocked_devices where device = v_dev) then raise exception 'blocked_device'; end if;
  if j.calls_closed then raise exception 'job_full'; end if;
  if (v_dev is not null and (select count(*) from public.contact_reveals where device = v_dev and created_at > now() - interval '1 hour') >= 40)
     or (select count(*) from public.contact_reveals where ip_hash = v_ip and created_at > now() - interval '1 hour') >= 3000 then raise exception 'too_many_views'; end if;
  insert into public.contact_reveals (job_id, device, ip_hash) values (p_job, v_dev, v_ip);
  select count(distinct coalesce(device, ip_hash)) into n from public.contact_reveals where job_id = p_job;
  if n >= private.job_daily_opens() then update public.jobs set contact_mode = 'choose', calls_closed = false where id = p_job; end if;   -- 8.33: the fifth phone still gets it; from then on the number is hidden and workers say «I am ready»
  if random() < 0.02 then delete from public.contact_reveals where created_at < now() - interval '30 days'; end if;
  return json_build_object('phone', j.employer_phone, 'pref', j.contact_pref);
end; $$;
create or replace function public.full_jobs()
returns json language sql stable security definer set search_path = public as $$
  select coalesce(json_agg(j.id), '[]'::json) from public.jobs j where j.status = 'open' and not j.held and j.calls_closed;
$$;

-- =====================================================================
-- Version 8.28 (26 Dec 2026): the reliable clock. Every two minutes the database looks whether a message is
-- waiting, and only then wakes the sender on GitHub. GitHub's own schedule stays as a reserve.
-- =====================================================================

create or replace function private.push_waiting(p_now timestamptz default now())   -- asks the real rules, then takes everything back: nothing is marked as sent
returns boolean language plpgsql security definer set search_path = public as $$
declare r json;
begin
  if not exists (select 1 from public.push_subs) then return false; end if;
  begin r := private.push_due(p_now, 1); raise exception 'only looking' using errcode = 'P8280';
  exception when sqlstate 'P8280' then null; end;
  return coalesce(json_array_length(r), 0) > 0;
end; $$;

create or replace function private.wake_sender(p_now timestamptz default now())
returns text language plpgsql security definer set search_path = public as $$
declare c record; k text; v_status int; v_req bigint;
begin
  if not pg_try_advisory_xact_lock(828) then return 'busy'; end if;   -- the database is being updated, or the sender is working: next time
  select * into c from private.clock_state where id = 1 for update skip locked;
  if not found then return 'busy'; end if;
  update private.clock_state set last_check = p_now where id = 1;
  if c.req_id is not null then   -- what did GitHub answer last time?
    begin execute 'select status_code from net._http_response where id = $1' into v_status using c.req_id; exception when others then v_status := null; end;
    if v_status is not null then
      update private.clock_state set last_status = v_status, fails = case when v_status between 200 and 299 then 0 else fails + 1 end, req_id = null where id = 1 returning fails into c.fails;
    end if;
  end if;
  if c.last_wake > p_now - interval '3 minutes' then return 'just woken'; end if;
  if c.fails >= 5 and c.last_wake > p_now - interval '1 hour' then return 'resting'; end if;   -- GitHub says no: ask once an hour, not every two minutes
  if not private.push_waiting(p_now) then return 'nothing waiting'; end if;
  k := private.clock_key();
  if k is null then return 'no key'; end if;
  begin
    v_req := net.http_post(url := 'https://api.github.com/repos/kaaryab/kaaryab.github.io/actions/workflows/notify.yml/dispatches', body := '{"ref":"main","inputs":{"why":"clock"}}'::jsonb,
      headers := jsonb_build_object('Authorization', 'Bearer ' || k, 'Accept', 'application/vnd.github+json', 'X-GitHub-Api-Version', '2022-11-28', 'User-Agent', 'kara-clock', 'Content-Type', 'application/json'));
  exception when others then return 'could not wake it'; end;
  update private.clock_state set last_wake = p_now, req_id = v_req where id = 1;
  return 'woken';
end; $$;
revoke execute on function private.push_waiting(timestamptz), private.wake_sender(timestamptz) from public, anon, authenticated;
do $$ begin
  if exists (select 1 from pg_extension where extname = 'pg_cron') then
    perform cron.schedule('kara-clock', '*/2 * * * *', 'select private.wake_sender()');
    perform cron.schedule('kara-clock-tidy', '10 22 * * *', 'delete from cron.job_run_details where jobid in (select jobid from cron.job where jobname = ''kara-clock'') and start_time < now() - interval ''1 day''');
  end if;
end $$;

-- =====================================================================
-- Version 8.29 (26 Dec 2026): the team desk. A team member runs the daily work (jobs, workers, reports, blocking and
-- unblocking); limits, figures, downloads, the team list and the activity list belong to the owner.
-- =====================================================================
drop policy if exists "team manages jobs" on public.jobs;
drop policy if exists "team reads jobs" on public.jobs; drop policy if exists "team adds jobs" on public.jobs; drop policy if exists "team updates jobs" on public.jobs; drop policy if exists "owner erases jobs" on public.jobs;
create policy "team reads jobs" on public.jobs for select to authenticated using (private.is_admin());
create policy "team adds jobs" on public.jobs for insert to authenticated with check (private.is_admin());
create policy "team updates jobs" on public.jobs for update to authenticated using (private.is_admin()) with check (private.is_admin());
create policy "owner erases jobs" on public.jobs for delete to authenticated using (private.is_owner());
drop policy if exists "owner unblocks numbers" on public.blocked_phones; drop policy if exists "team unblocks numbers" on public.blocked_phones;
create policy "team unblocks numbers" on public.blocked_phones for delete to authenticated using (private.is_admin());

create table if not exists private.team_log (id bigint generated always as identity primary key, at timestamptz not null default now(), who text not null, what text not null, ref int, target text, label text, did text not null);
create index if not exists team_log_at on private.team_log (at desc);
alter table private.team_log enable row level security; revoke all on private.team_log from public, anon, authenticated;
create or replace function private.team_log_it()   -- writes down what a signed-in team member changes; people using the public site are never logged here
returns trigger language plpgsql security definer set search_path = public as $$
declare em text := lower(coalesce(auth.jwt() ->> 'email', '')); d text; r int; t text; l text;
begin
  if em = '' then return null; end if;
  if tg_table_name = 'jobs' then
    r := coalesce(new.job_no, old.job_no); t := coalesce(new.id, old.id)::text; l := coalesce(new.trade, old.trade);
    d := case when tg_op = 'INSERT' then 'added' when tg_op = 'DELETE' then 'erased'
      when new.status is distinct from old.status then case new.status when 'open' then 'reopened' else new.status end
      when old.held and not new.held then 'shown' when new.held and not old.held then 'hidden' when new.verified and not old.verified then 'checked'
      when (new.details, new.wage, new.pay_unit, new.trade, new.area, new.province) is distinct from (old.details, old.wage, old.pay_unit, old.trade, old.area, old.province) then 'edited' end;
  elsif tg_table_name = 'workers' then
    r := coalesce(new.member_no, old.member_no); t := coalesce(new.id, old.id)::text; l := coalesce(new.name, old.name);
    d := case when tg_op = 'INSERT' then 'added' when tg_op = 'DELETE' then 'erased'
      when new.last_answer_at is distinct from old.last_answer_at then case new.last_answer when 'still_looking' then 'still looking' else 'found work' end
      when old.active and not new.active then 'paused' when new.active and not old.active then 'made active'
      when old.listed and not new.listed then 'hidden' when new.listed and not old.listed then 'shown'
      when old.photo_id is not null and new.photo_id is null then 'photo removed' when (new.intro, new.other_work, new.name) is distinct from (old.intro, old.other_work, old.name) then 'edited' end;
  else
    t := coalesce(new.phone, old.phone); l := t; d := case when tg_op = 'INSERT' then 'blocked' when tg_op = 'DELETE' then 'unblocked' end;
  end if;
  if d is not null then insert into private.team_log (who, what, ref, target, label, did) values (em, case tg_table_name when 'jobs' then 'job' when 'workers' then 'worker' else 'number' end, r, t, left(l, 60), d); end if;
  if random() < 0.02 then delete from private.team_log where at < now() - interval '90 days'; end if;
  return null;
end; $$;
drop trigger if exists team_log_jobs on public.jobs; create trigger team_log_jobs after insert or update or delete on public.jobs for each row execute function private.team_log_it();
drop trigger if exists team_log_workers on public.workers; create trigger team_log_workers after insert or update or delete on public.workers for each row execute function private.team_log_it();
drop trigger if exists team_log_blocked on public.blocked_phones; create trigger team_log_blocked after insert or delete on public.blocked_phones for each row execute function private.team_log_it();

create or replace function public.team_activity(p_n int default 150)
returns json language sql stable security definer set search_path = public as $$
  select case when private.is_owner() then (select coalesce(json_agg(x), '[]'::json) from (select at, who, what, ref, target, label, did from private.team_log order by at desc limit least(greatest(p_n, 1), 500)) x) end; $$;
create or replace function public.team_people()
returns json language sql stable security definer set search_path = public as $$
  select case when private.is_owner() then (select coalesce(json_agg(json_build_object('email', email, 'role', role) order by role, email), '[]'::json) from public.admins) end; $$;
create or replace function public.team_set(p_email text, p_on boolean)   -- the owner adds or removes a team member; an owner can never be changed here
returns json language plpgsql security definer set search_path = public as $$
declare e text := lower(btrim(coalesce(p_email, '')));
begin
  if not private.is_owner() then raise exception 'not_team'; end if;
  if e !~ '^[^@[:space:]]+@[^@[:space:]]+\.[a-z]{2,}$' then raise exception 'bad_email'; end if;
  if p_on then insert into public.admins (email, role) select e, 'team' where not exists (select 1 from public.admins where lower(email) = e);
  else delete from public.admins where lower(email) = e and role <> 'owner'; end if;
  return public.team_people();
end; $$;
revoke execute on function private.team_log_it(), public.team_activity(int), public.team_people(), public.team_set(text, boolean) from public, anon;
grant execute on function public.team_activity(int), public.team_people(), public.team_set(text, boolean) to authenticated;

-- Version 8.29.1 (26 Dec 2026): the growth period
insert into private.settings (key, value) values ('worker_show_days', '180'), ('worker_keep_days', '210') on conflict (key) do nothing;

-- =====================================================================
-- Version 8.32 (30 Dec 2026): data we can rely on. Neutral questions, anonymous counts, one row per day, and matches that need two sides.
-- =====================================================================
alter table public.workers add column if not exists found_how text;                                   -- only filled by the neutral question of 8.32
alter table public.jobs add column if not exists outcome_asked boolean not null default false;        -- true: the employer was asked where, without a hint
create or replace function public.answer_work(p_token uuid, p_answer text, p_how text default null)
returns json language plpgsql security definer set search_path = public as $$
begin
  if public.answer_worker_followup(p_token, p_answer) is null then return null; end if;
  update public.workers set found_how = case when p_answer = 'found_here' and p_how in ('called_me', 'i_called') then p_how when p_answer = 'found_elsewhere' then 'elsewhere' end where owner_token = p_token;
  return public.my_worker(p_token);
end; $$;
create or replace function public.close_my_job2(p_id uuid, p_token uuid, p_outcome text)
returns boolean language plpgsql security definer set search_path = public as $$
begin
  if not public.close_my_job(p_id, p_token, p_outcome) then return false; end if;
  update public.jobs set outcome_asked = true where id = p_id; return true;
end; $$;
revoke execute on function public.answer_work(uuid, text, text), public.close_my_job2(uuid, uuid, text) from public;
grant execute on function public.answer_work(uuid, text, text), public.close_my_job2(uuid, uuid, text) to anon, authenticated;

-- anonymous counts: only a day, what happened and the ad code. No phone, no address, no person
create table if not exists private.counts (day date not null, what text not null, ad text not null default '', n int not null default 0, primary key (day, what, ad));
alter table private.counts enable row level security; revoke all on private.counts from public, anon, authenticated;
create or replace function public.count_it(p_what text, p_ad text default null)
returns void language plpgsql security definer set search_path = public as $$
declare d date := (now() at time zone 'Asia/Kabul')::date; a text := case when p_ad ~ '^[A-Za-z0-9_-]{1,30}$' then p_ad else '' end;
begin
  if p_what is null or p_what not in ('visit', 'reg_open', 'post_open', 'post_2', 'post_3', 'list_open', 'channel', 'push_open', 'inapp', 'came_over', 'wa_self', 'wa_notify') then return; end if;
  if a <> '' and not exists (select 1 from private.counts where day = d and what = p_what and ad = a) and (select count(*) from private.counts where day = d) >= 400 then a := 'other'; end if;
  insert into private.counts (day, what, ad, n) values (d, p_what, a, 1) on conflict (day, what, ad) do update set n = private.counts.n + 1;
end; $$;
revoke execute on function public.count_it(text, text) from public; grant execute on function public.count_it(text, text) to anon, authenticated;

-- a proven match needs the trail: the worker said «I am ready», the employer tapped call, and afterwards one of them says «found through Kara» to the neutral question
create or replace function private.matches_on(p_day date) returns int language sql stable security definer set search_path = public as $$
  with c as (select r.job_id, r.worker_id, r.answered_at from public.job_ready r where r.answer = 'called'),
  w as (select distinct c.worker_id, c.job_id from c join public.workers x on x.id = c.worker_id where x.found_how in ('called_me', 'i_called') and x.last_answer = 'found_here' and x.last_answer_at > c.answered_at and (x.last_answer_at at time zone 'Asia/Kabul')::date = p_day),
  j as (select distinct c.job_id from c join public.jobs x on x.id = c.job_id where x.outcome = 'found_here' and x.outcome_asked and (x.filled_at at time zone 'Asia/Kabul')::date = p_day
         and not exists (select 1 from c c2 join public.workers y on y.id = c2.worker_id where c2.job_id = c.job_id and y.found_how in ('called_me', 'i_called') and y.last_answer = 'found_here' and y.last_answer_at > c2.answered_at))
  select (select count(distinct worker_id) from w)::int + (select count(*) from j)::int; $$;
create or replace function private.day_stats(p_day date) returns jsonb language sql stable security definer set search_path = public as $$
  select jsonb_build_object('day', p_day,
    'visits', (select coalesce(sum(n), 0) from private.counts where day = p_day and what = 'visit'), 'reg_open', (select coalesce(sum(n), 0) from private.counts where day = p_day and what = 'reg_open'),
    'workers', (select count(*) from public.workers where (created_at at time zone 'Asia/Kabul')::date = p_day), 'post_open', (select coalesce(sum(n), 0) from private.counts where day = p_day and what = 'post_open'),
    'jobs', (select count(*) from public.jobs where (created_at at time zone 'Asia/Kabul')::date = p_day), 'ready', (select count(*) from public.job_ready where (created_at at time zone 'Asia/Kabul')::date = p_day),
    'called', (select count(*) from public.job_ready where answer = 'called' and (answered_at at time zone 'Asia/Kabul')::date = p_day),
    'w_kara', (select count(*) from public.workers where found_how in ('called_me', 'i_called') and (last_answer_at at time zone 'Asia/Kabul')::date = p_day), 'w_else', (select count(*) from public.workers where found_how = 'elsewhere' and (last_answer_at at time zone 'Asia/Kabul')::date = p_day),
    'j_kara', (select count(*) from public.jobs where outcome = 'found_here' and outcome_asked and (filled_at at time zone 'Asia/Kabul')::date = p_day), 'j_else', (select count(*) from public.jobs where outcome = 'found_elsewhere' and outcome_asked and (filled_at at time zone 'Asia/Kabul')::date = p_day),
    'post_2', (select coalesce(sum(n), 0) from private.counts where day = p_day and what = 'post_2'), 'post_3', (select coalesce(sum(n), 0) from private.counts where day = p_day and what = 'post_3'), 'list_open', (select coalesce(sum(n), 0) from private.counts where day = p_day and what = 'list_open'),
    'with_exp', (select count(*) from public.workers where experience is not null and (created_at at time zone 'Asia/Kabul')::date = p_day),
    'channel', (select coalesce(sum(n), 0) from private.counts where day = p_day and what = 'channel'),   -- 8.33.1
    'inapp', (select coalesce(sum(n), 0) from private.counts where day = p_day and what = 'inapp'),
    'came_over', (select coalesce(sum(n), 0) from private.counts where day = p_day and what = 'came_over'),
    'wa_self', (select coalesce(sum(n), 0) from private.counts where day = p_day and what = 'wa_self'),
    'wa_notify', (select coalesce(sum(n), 0) from private.counts where day = p_day and what = 'wa_notify'),   -- 8.35
    'matches', private.matches_on(p_day), 'push_open', (select coalesce(sum(n), 0) from private.counts where day = p_day and what = 'push_open')); $$;
create table if not exists private.daily (day date primary key, s jsonb not null, at timestamptz not null default now());   -- kept, even when workers or jobs are deleted later
alter table private.daily enable row level security; revoke all on private.daily from public, anon, authenticated;
create or replace function private.keep_days() returns int language plpgsql security definer set search_path = public as $$
declare d date := (now() at time zone 'Asia/Kabul')::date; n int;
begin
  insert into private.daily (day, s) select x::date, private.day_stats(x::date) from generate_series(d - 20, d - 1, interval '1 day') x where not exists (select 1 from private.daily k where k.day = x::date and k.at > (x::date + 2)::timestamp at time zone 'Asia/Kabul')
    on conflict (day) do update set s = excluded.s, at = now();
  get diagnostics n = row_count; delete from private.counts where day < d - 400; return n;
end; $$;
create or replace function public.team_daily(p_days int default 14) returns json language sql stable security definer set search_path = public as $$
  select case when private.is_owner() then (select coalesce(json_agg(coalesce((select k.s from private.daily k where k.day = x::date and k.day < (now() at time zone 'Asia/Kabul')::date - 1), private.day_stats(x::date)) order by x desc), '[]'::json)
    from generate_series((now() at time zone 'Asia/Kabul')::date - least(greatest(p_days, 1), 60) + 1, (now() at time zone 'Asia/Kabul')::date, interval '1 day') x) end; $$;
revoke execute on function private.matches_on(date), private.day_stats(date), private.keep_days(), public.team_daily(int) from public, anon; revoke execute on function private.matches_on(date), private.day_stats(date), private.keep_days() from authenticated; grant execute on function public.team_daily(int) to authenticated;
do $$ begin
  if exists (select 1 from pg_extension where extname = 'pg_cron') then perform cron.schedule('kara-daily', '40 21 * * *', 'select private.keep_days()'); end if;   -- 2:10 at night in Kabul, before the clean-up
end $$;
select private.keep_days() is not null as kept;

-- Version 8.32.1: the team sees how many workers said «I am ready» for each job (numbers only)
create or replace function public.team_ready() returns json language sql stable security definer set search_path = public as $$
  select case when private.is_admin() then (select coalesce(json_object_agg(job_id, json_build_object('n', n, 'today', today, 'called', called, 'wait', waiting, 'last', last)), '{}'::json) from (
    select job_id, count(*) as n, count(*) filter (where (created_at at time zone 'Asia/Kabul')::date = (now() at time zone 'Asia/Kabul')::date) as today, count(*) filter (where answer = 'called') as called, count(*) filter (where answer is null) as waiting, max(created_at) as last from public.job_ready group by job_id) x) end; $$;
revoke execute on function public.team_ready() from public, anon; grant execute on function public.team_ready() to authenticated;

-- =====================================================================
-- Version 8.33 (31 Dec 2026): fuller profiles, one tap at a time; fuller profiles come first; wrong numbers; no dead end after five calls
-- =====================================================================
create or replace function public.find_workers(p_trade text, p_area text, p_province text, p_offset integer, p_limit integer, p_trade_any text[], p_terms text[])
returns table (id uuid, name text, trades text[], area text, joined timestamptz, last_active timestamptz, other_work text, voice_id uuid,
               experience text, intro text, own_tools boolean, kara_checked boolean, photo_id uuid, province text, area_other text, wage_want text, free_days text)
language sql
stable
security definer
set search_path = public
as $$
  select w.id, w.name, w.trades, w.area, w.created_at, w.last_active, w.other_work, w.voice_id,
         w.experience, w.intro, w.own_tools, w.kara_checked_at is not null,
         case when exists (select 1 from public.work_photos p where p.id = w.photo_id and p.approved) then w.photo_id end,
         w.province, w.area_other, w.wage_want, w.free_days
    from public.workers w
   where w.listed and w.active and w.last_active > now() - (select private.worker_show())
     and (coalesce(p_trade, '') = '' or p_trade = any (w.trades))
     and (coalesce(p_area, '') = '' or w.area = p_area)
     and (coalesce(p_province, '') = '' or w.province = p_province)
     and private.worker_matches(w, p_trade_any[1:30], p_terms[1:60])
   order by (w.last_active > now() - interval '30 days') desc, private.worker_level(w.experience, w.own_tools, w.free_days) desc, w.last_viewed_at asc nulls first, w.last_active desc, w.id
   limit least(greatest(coalesce(p_limit, 200), 1), 200) offset least(greatest(coalesce(p_offset, 0), 0), 10000);
$$;
revoke execute on function public.find_workers(text, text, text, integer, integer, text[], text[]) from public; grant execute on function public.find_workers(text, text, text, integer, integer, text[], text[]) to anon, authenticated;
create or replace function public.tell_more(p_token uuid, p_what text, p_value text)
returns json language plpgsql security definer set search_path = public as $$
begin
  if p_what = 'experience' and p_value in ('lt1', 'y1_3', 'y3_10', 'y10p') then update public.workers set experience = p_value, last_active = now() where owner_token = p_token;
  elsif p_what = 'tools' and p_value in ('yes', 'no') then update public.workers set own_tools = (p_value = 'yes'), last_active = now() where owner_token = p_token;
  elsif p_what = 'wage' and p_value in ('d1', 'd2', 'd3', 'm1', 'm2', 'm3', 'talk') then update public.workers set wage_want = p_value, last_active = now() where owner_token = p_token;
  elsif p_what = 'days' and p_value in ('all', 'some', 'weekend') then update public.workers set free_days = p_value, last_active = now() where owner_token = p_token;
  else raise exception 'bad_value'; end if;
  return public.my_worker(p_token);
end; $$;

create table if not exists private.wrong_numbers (worker_id uuid not null references public.workers(id) on delete cascade, employer_phone text not null, job_id uuid not null, at timestamptz not null default now(), primary key (worker_id, employer_phone));
alter table private.wrong_numbers enable row level security; revoke all on private.wrong_numbers from public, anon, authenticated;
create or replace function public.wrong_number(p_token uuid, p_worker uuid)   -- only an employer with an open job who could see this number; two different employers pause the profile until its owner confirms
returns boolean language plpgsql security definer set search_path = public as $$
declare j record;
begin
  select id, employer_phone into j from public.jobs where owner_token = p_token and p_token is not null and status = 'open' and (not held or hold_reason = 'paused') and created_at > now() - interval '30 days';
  if not found then raise exception 'need_job'; end if;
  if not exists (select 1 from public.job_ready where job_id = j.id and worker_id = p_worker) and not exists (select 1 from public.worker_reveals where worker_id = p_worker and with_job and created_at > now() - interval '7 days') then raise exception 'not_seen'; end if;
  if (select count(*) from private.wrong_numbers where job_id = j.id) >= 10 then raise exception 'too_many_views'; end if;
  insert into private.wrong_numbers (worker_id, employer_phone, job_id) values (p_worker, j.employer_phone, j.id) on conflict do nothing;
  if (select count(*) from private.wrong_numbers where worker_id = p_worker) >= 2 then update public.workers set listed = false, number_doubt_at = now() where id = p_worker and number_doubt_at is null; end if;
  return true;
end; $$;
create or replace function public.confirm_number(p_token uuid, p_phone text default null)
returns json language plpgsql security definer set search_path = public as $$
declare w record; v text := nullif(btrim(coalesce(p_phone, '')), '');
begin
  select id, phone into w from public.workers where owner_token = p_token and p_token is not null and number_doubt_at is not null for update;
  if not found then return public.my_worker(p_token); end if;
  if v is not null and v <> w.phone then
    if v !~ '^\+937[0-9]{8}$' then raise exception 'bad_phone'; end if;
    if exists (select 1 from public.workers where phone = v) then raise exception 'duplicate'; end if;
    if exists (select 1 from public.blocked_phones where phone = v) then raise exception 'blocked'; end if;
    update public.workers set phone = v where id = w.id;
  end if;
  delete from private.wrong_numbers where worker_id = w.id;
  update public.workers set number_doubt_at = null, listed = true, last_active = now() where id = w.id;
  return public.my_worker(p_token);
end; $$;
revoke execute on function public.tell_more(uuid, text, text), public.wrong_number(uuid, uuid), public.confirm_number(uuid, text) from public;
grant execute on function public.tell_more(uuid, text, text), public.wrong_number(uuid, uuid), public.confirm_number(uuid, text) to anon, authenticated;
-- jobs posted since the five-call rule and already closed by it: open for «I am ready» again (the older ones stay as they are)
update public.jobs set contact_mode = 'choose', calls_closed = false where status = 'open' and calls_closed and contact_mode = 'direct' and created_at > '2026-12-26 19:00+00';

-- =====================================================================
-- Version 8.34 (1 Jan 2027): one gate for workers' numbers. Only fitting workers, one at a time, and one alarm stops everything
-- =====================================================================
create or replace function private.job_moved() returns trigger language plpgsql security definer set search_path = public as $$
begin
  if (new.trade is distinct from old.trade or coalesce(new.province, 'kabul') is distinct from coalesce(old.province, 'kabul')) and not coalesce(private.is_admin(), false) and exists (select 1 from public.worker_reveals where job_id = old.id) then new.moved_after_open := old.moved_after_open + 1; end if;
  return new;
end; $$;
drop trigger if exists jobs_moved on public.jobs; create trigger jobs_moved before update of trade, province on public.jobs for each row execute function private.job_moved();
create or replace function public.number_called(p_token uuid, p_worker uuid) returns boolean language plpgsql security definer set search_path = public as $$
declare v_job uuid;
begin
  select id into v_job from public.jobs where owner_token = p_token and p_token is not null; if not found then return false; end if;
  update public.worker_reveals set called_at = now() where job_id = v_job and worker_id = p_worker and called_at is null;
  update public.job_ready set answer = 'called', answered_at = now() where job_id = v_job and worker_id = p_worker and answer is null;
  return true;
end; $$;
create or replace function public.my_opened(p_token uuid) returns json language sql stable security definer set search_path = public as $$   -- who opened my number? never the employer's own number or name
  select coalesce(json_agg(json_build_object('id', r.id, 'at', r.created_at, 'job_no', j.job_no, 'trade', j.trade, 'province', coalesce(j.province, 'kabul'), 'said', r.said, 'ask', r.said is null and r.created_at < now() - interval '3 hours', 'warn', j.stop_reason = 'asked_money') order by (j.stop_reason = 'asked_money') desc nulls last, r.created_at desc), '[]'::json)
  from public.worker_reveals r join public.jobs j on j.id = r.job_id join public.workers w on w.id = r.worker_id where w.owner_token = p_token and p_token is not null and r.created_at > now() - interval '14 days'; $$;
create or replace function public.say_opened(p_token uuid, p_id bigint, p_answer text) returns json language plpgsql security definer set search_path = public as $$
declare r record; n int;
begin
  if p_answer not in ('real', 'no_call', 'asked_money') then raise exception 'bad_answer'; end if;
  select o.id, o.job_id, o.said, j.employer_phone into r from public.worker_reveals o join public.workers w on w.id = o.worker_id join public.jobs j on j.id = o.job_id where o.id = p_id and w.owner_token = p_token and p_token is not null for update of o;
  if not found then raise exception 'not_seen'; end if;
  update public.worker_reveals set said = p_answer, said_at = now() where id = r.id;
  if p_answer = 'asked_money' and r.said is distinct from 'asked_money' then
    update public.jobs set numbers_stopped_at = coalesce(numbers_stopped_at, now()), stop_reason = 'asked_money' where id = r.job_id;
    select count(distinct o.worker_id) into n from public.worker_reveals o join public.jobs x on x.id = o.job_id where o.said = 'asked_money' and x.employer_phone = r.employer_phone;
    if n >= 2 then   -- a second, different worker says the same: the jobs of this number disappear and it can post no more
      update public.jobs set held = true, hold_reason = 'reports', numbers_stopped_at = coalesce(numbers_stopped_at, now()), stop_reason = 'asked_money' where employer_phone = r.employer_phone and status = 'open';
      insert into public.blocked_phones (phone) values (r.employer_phone) on conflict do nothing;
    end if;
  end if;
  return public.my_opened(p_token);
end; $$;
create or replace function public.trusted_jobs() returns json language sql stable security definer set search_path = public as $$ select coalesce(json_agg(j.id), '[]'::json) from public.jobs j where j.status = 'open' and not j.held and exists (select 1 from public.worker_reveals r where r.job_id = j.id and r.said = 'real') and private.job_trust(j.id) >= 2; $$;   -- the green badge: only other people can give it
revoke execute on function public.number_called(uuid, uuid), public.my_opened(uuid), public.say_opened(uuid, bigint, text), public.trusted_jobs() from public;
grant execute on function public.number_called(uuid, uuid), public.my_opened(uuid), public.say_opened(uuid, bigint, text), public.trusted_jobs() to anon, authenticated;

-- =====================================================================
-- Version 8.35 (2 Jan 2027): from Facebook's own browser into the phone's real one. A code for one use, valid fifteen minutes; the private key never stands in a web address
-- =====================================================================
create table if not exists private.handoff (code text primary key, kind text not null check (kind in ('job', 'worker')), token uuid not null, at timestamptz not null default now());
create index if not exists handoff_token on private.handoff (token); alter table private.handoff enable row level security; revoke all on private.handoff from public, anon, authenticated;
create or replace function public.make_handoff(p_kind text, p_token uuid) returns text language plpgsql security definer set search_path = public as $$
declare v text;
begin
  if p_kind = 'job' and not exists (select 1 from public.jobs where owner_token = p_token) then return null; end if;
  if p_kind = 'worker' and not exists (select 1 from public.workers where owner_token = p_token) then return null; end if;
  if p_token is null or p_kind is null or p_kind not in ('job', 'worker') then return null; end if;
  delete from private.handoff where token = p_token or at < now() - interval '15 minutes';   -- only the newest code of a person works
  v := replace(gen_random_uuid()::text, '-', ''); insert into private.handoff (code, kind, token) values (v, p_kind, p_token); return v;
end; $$;
create or replace function public.claim_handoff(p_code text) returns json language plpgsql security definer set search_path = public as $$
declare r record;
begin
  delete from private.handoff where code = p_code and at > now() - interval '15 minutes' returning kind, token into r;
  if not found then return null; end if;
  if r.kind = 'worker' then return json_build_object('kind', 'worker', 'token', r.token, 'worker', public.my_worker(r.token)); end if;
  return json_build_object('kind', 'job', 'token', r.token, 'job', public.my_job_by_token(r.token));
end; $$;
revoke execute on function public.make_handoff(text, uuid), public.claim_handoff(text) from public; grant execute on function public.make_handoff(text, uuid), public.claim_handoff(text) to anon, authenticated;

