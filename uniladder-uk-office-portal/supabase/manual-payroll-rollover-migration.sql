-- Enable an office-wide, manual payroll rollover without changing worked dates.
-- Run this once in Supabase SQL Editor BEFORE deploying the associated frontend.
alter table public.manager_profiles
  add column if not exists payroll_advance_from date;

alter table public.time_entries
  add column if not exists payroll_month date;

-- Preserve all existing entries in the original calendar months.
update public.time_entries
set payroll_month = date_trunc('month', date)::date
where payroll_month is null;

alter table public.time_entries
  alter column payroll_month set not null;

create index if not exists time_entries_payroll_month_idx
  on public.time_entries (payroll_month, employee_id);

create schema if not exists payroll_private;
revoke all on schema payroll_private from public, anon, authenticated;
create table if not exists payroll_private.cutoffs (
  manager_id uuid not null references auth.users(id) on delete cascade,
  work_month date not null,
  cutoff_date date not null,
  primary key (manager_id, work_month)
);
alter table payroll_private.cutoffs enable row level security;

create or replace function public.assign_time_entry_payroll_month()
returns trigger
language plpgsql security definer set search_path = ''
as $$
declare
  v_rollover date;
  v_work_month date;
begin
  v_work_month := date_trunc('month', new.date)::date;
  if tg_op = 'UPDATE' then
    if new.date = old.date and new.employee_id = old.employee_id then
      return new;
    end if;
  end if;
  select c.cutoff_date into v_rollover
  from public.employees e
  join payroll_private.cutoffs c on c.manager_id = e.manager_id
  where e.id = new.employee_id and c.work_month = v_work_month;

  if v_rollover is not null
     and new.date >= v_rollover
     and new.date < (date_trunc('month', v_rollover) + interval '1 month')::date
  then
    new.payroll_month := (date_trunc('month', v_rollover) + interval '1 month')::date;
  else
    new.payroll_month := v_work_month;
  end if;
  return new;
end;
$$;

revoke all on function public.assign_time_entry_payroll_month() from public, anon, authenticated;

drop trigger if exists set_time_entry_payroll_month on public.time_entries;
create trigger set_time_entry_payroll_month
before insert or update of date, employee_id on public.time_entries
for each row execute function public.assign_time_entry_payroll_month();

-- Atomic manager-only action: cutoff begins TODAY in London, and today's
-- already-logged shifts are included. Earlier worked dates remain untouched.
create or replace function public.advance_payroll_month()
returns date language plpgsql security definer set search_path = ''
as $$
declare
  v_manager uuid := (select auth.uid());
  v_today date := (now() at time zone 'Europe/London')::date;
  v_from date;
  v_next_month date := (date_trunc('month', (now() at time zone 'Europe/London')) + interval '1 month')::date;
begin
  if v_manager is null then raise exception 'Authentication required'; end if;
  select payroll_advance_from into v_from
  from public.manager_profiles where id = v_manager for update;
  if not found then raise exception 'Manager profile not found'; end if;
  if v_from is not null and date_trunc('month', v_from) = date_trunc('month', v_today) then
    raise exception 'Payroll has already rolled over this month';
  end if;

  insert into payroll_private.cutoffs (manager_id, work_month, cutoff_date)
  values (v_manager, date_trunc('month', v_today)::date, v_today);
  update public.manager_profiles set payroll_advance_from = v_today where id = v_manager;
  update public.time_entries t
     set payroll_month = v_next_month
    from public.employees e
   where t.employee_id = e.id and e.manager_id = v_manager
     and t.date >= v_today
     and t.date < v_next_month;
  return v_next_month;
end;
$$;
revoke all on function public.advance_payroll_month() from public, anon;
grant execute on function public.advance_payroll_month() to authenticated;
notify pgrst, 'reload schema';
