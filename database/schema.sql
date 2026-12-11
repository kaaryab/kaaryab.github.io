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
alter table public.reports add constraint reports_reason_check check (reason in ('fake_or_scam', 'not_paid', 'unsafe'));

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
alter table public.jobs add constraint jobs_pay_unit_check check (pay_unit in ('day', 'hour', 'job'));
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
create or replace function public.list_workers(p_trade text default null, p_area text default null)
returns table (id uuid, name text, trades text[], area text, joined timestamptz, last_active timestamptz)
language sql
stable
security definer
set search_path = public
as $$
  select w.id, w.name, w.trades, w.area, w.created_at, w.last_active
    from public.workers w
   where w.listed and w.active and w.last_active > now() - interval '30 days'
     and (coalesce(p_trade, '') = '' or p_trade = any (w.trades))
     and (coalesce(p_area, '') = '' or w.area = p_area)
   order by w.last_viewed_at asc nulls first, w.last_active desc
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
   where id = p_worker and listed and active and last_active > now() - interval '30 days';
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
   where id = p_worker and listed and active and last_active > now() - interval '30 days';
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
