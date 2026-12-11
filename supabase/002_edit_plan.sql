-- Migration 002: add and delete WBS elements from the site.
-- Run once in the Supabase SQL Editor (already folded into schema.sql for fresh projects).

-- Members may delete WBS elements (children, comments and joins go with them).
create policy "wbs delete" on wbs for delete to authenticated using ((select public.is_member()));
grant delete on wbs to authenticated;

-- Keep the activity log when a WBS element is deleted (the row keeps its id and title in detail).
alter table activity drop constraint activity_wbs_id_fkey;
alter table activity add constraint activity_wbs_id_fkey
  foreign key (wbs_id) references wbs(id) on delete set null;

-- Ids must be the parent's id plus one more number, e.g. 1.3.2 -> 1.3.2.4.
alter table wbs add constraint wbs_id_format check (
  id ~ '^[0-9]+(\.[0-9]+)*$'
  and (parent_id is null or id ~ ('^' || replace(parent_id, '.', '\.') || '\.[0-9]+$'))
);

-- New elements get their subsystem from their id and go to the end of the plan order.
create function public.wbs_before_insert() returns trigger
language plpgsql set search_path = '' as $$
begin
  new.subsystem_id := case when new.parent_id is null then null
                           else array_to_string((string_to_array(new.id, '.'))[1:2], '.') end;
  if new.sort_order = 0 and new.parent_id is not null then
    select coalesce(max(sort_order), 0) + 1 into new.sort_order from public.wbs;
  end if;
  return new;
end $$;
create trigger wbs_before_insert before insert on wbs
  for each row execute function public.wbs_before_insert();

create function public.wbs_log_add_delete() returns trigger
language plpgsql security definer set search_path = '' as $$
begin
  if tg_op = 'INSERT' then
    perform public.log_activity(new.id, 'added', jsonb_build_object('id', new.id, 'title', new.title));
  else
    perform public.log_activity(null, 'deleted', jsonb_build_object('id', old.id, 'title', old.title));
  end if;
  return null;
end $$;
create trigger wbs_log_add after insert on wbs
  for each row execute function public.wbs_log_add_delete();
create trigger wbs_log_delete after delete on wbs
  for each row execute function public.wbs_log_add_delete();
