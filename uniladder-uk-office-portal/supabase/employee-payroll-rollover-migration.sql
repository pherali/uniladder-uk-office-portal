-- Employee-specific payroll cutoffs; preserve any prior office-wide cutoffs.
alter table public.employees add column if not exists payroll_advance_from date;
create table if not exists payroll_private.employee_cutoffs (
 employee_id uuid not null references public.employees(id) on delete cascade,
 work_month date not null,
 cutoff_date date not null,
 primary key(employee_id,work_month)
);
alter table payroll_private.employee_cutoffs enable row level security;
insert into payroll_private.employee_cutoffs(employee_id,work_month,cutoff_date)
select e.id,c.work_month,c.cutoff_date from public.employees e join payroll_private.cutoffs c on c.manager_id=e.manager_id
on conflict do nothing;
update public.employees e set payroll_advance_from = (select max(c.cutoff_date) from payroll_private.employee_cutoffs c where c.employee_id=e.id);
create or replace function public.assign_time_entry_payroll_month()
returns trigger language plpgsql security definer set search_path = '' as $$
declare v_work_month date; v_cutoff date;
begin
 if tg_op='UPDATE' then
   if new.date=old.date and new.employee_id=old.employee_id then return new; end if;
 end if;
 v_work_month := date_trunc('month',new.date)::date;
 select cutoff_date into v_cutoff from payroll_private.employee_cutoffs where employee_id=new.employee_id and work_month=v_work_month;
 new.payroll_month := case when v_cutoff is not null and new.date>=v_cutoff then (v_work_month+interval '1 month')::date else v_work_month end;
 return new;
end; $$;
revoke all on function public.assign_time_entry_payroll_month() from public,anon,authenticated;
create or replace function public.advance_employee_payroll_month(p_employee_id uuid)
returns date language plpgsql security definer set search_path = '' as $$
declare v_manager uuid := auth.uid(); v_today date := (now() at time zone 'Europe/London')::date; v_month date; v_next date;
begin
 if v_manager is null then raise exception 'Authentication required'; end if;
 perform 1 from public.employees where id=p_employee_id and manager_id=v_manager for update;
 if not found then raise exception 'Employee not found or not permitted'; end if;
 v_month := date_trunc('month',v_today)::date;
 v_next := (v_month+interval '1 month')::date;
 insert into payroll_private.employee_cutoffs(employee_id,work_month,cutoff_date) values(p_employee_id,v_month,v_today) on conflict do nothing;
 if not found then raise exception 'Payroll has already rolled over for this employee this month'; end if;
 update public.employees set payroll_advance_from=v_today where id=p_employee_id;
 update public.time_entries set payroll_month=v_next where employee_id=p_employee_id and date>=v_today and date<v_next;
 return v_next;
end; $$;
revoke all on function public.advance_employee_payroll_month(uuid) from public,anon;
grant execute on function public.advance_employee_payroll_month(uuid) to authenticated;
revoke execute on function public.advance_payroll_month() from public,anon,authenticated;
notify pgrst,'reload schema';