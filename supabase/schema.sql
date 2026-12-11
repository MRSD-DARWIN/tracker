-- Darwin WBS tracker: database schema.
-- Run once in the Supabase SQL Editor on a fresh project, then run seed.sql (made by tools/import_yaml.py).
--
-- Who can do what (enforced here, not in the page, because the page and its key are public):
--   Only signed-in GitHub users whose username is in the members table can read or change anything.
--   Any member can move any WBS, change its owner, and add new WBS elements.
--   You can only join or leave a WBS as yourself, and only delete your own comments.
--   Any member can resolve or reopen a blocker. The activity log is written by triggers only.

-- ---------- tables ----------

create table members (
  id     text primary key,            -- short id, e.g. 'andrew' (was team.yaml id)
  name   text not null,
  github text unique,                 -- GitHub username; null = can't sign in yet
  role   text
);

-- The signed-in user's member id, looked up from their GitHub identity.
-- Reads auth.identities, which users can't edit (user_metadata they can, so it isn't trusted).
create function public.current_member_id() returns text
language sql stable security definer set search_path = '' as $$
  select m.id
  from public.members m
  join auth.identities i
    on i.provider = 'github'
   and lower(coalesce(i.identity_data->>'user_name', i.identity_data->>'preferred_username')) = lower(m.github)
  where i.user_id = auth.uid()
  limit 1
$$;

create function public.is_member() returns boolean
language sql stable security definer set search_path = '' as $$
  select public.current_member_id() is not null
$$;

create table wbs (
  id            text primary key,       -- '1.3.2.1'
  parent_id     text references wbs(id) on delete cascade,
  subsystem_id  text references wbs(id),  -- level-2 ancestor, e.g. '1.3' (itself for a level-2 element)
  title         text not null check (char_length(title) between 1 and 200),
  description   text,
  owner_id      text references members(id) on delete set null,
  status        text not null default 'not_started' check (status in ('not_started', 'in_progress', 'done')),
  progress      int  not null default 0 check (progress between 0 and 100),
  milestone     text,
  depends_on    text[] not null default '{}',   -- '1.2.1' or '1.2.1:SS+3', kept from the old plan
  actual_start  date,
  actual_finish date,
  details       jsonb not null default '{}',     -- every other field from the old wbs.yaml
  sort_order    int not null default 0,
  updated_at    timestamptz not null default now()
);
create index on wbs (subsystem_id);
create index on wbs (parent_id);

create table contributors (             -- people working on a WBS besides (or as well as) its owner
  wbs_id    text not null references wbs(id) on delete cascade,
  member_id text not null references members(id) on delete cascade,
  joined_at timestamptz not null default now(),
  primary key (wbs_id, member_id)
);

create table comments (
  id          bigint generated always as identity primary key,
  wbs_id      text not null references wbs(id) on delete cascade,
  author_id   text references members(id) on delete set null default public.current_member_id(),
  kind        text not null default 'comment' check (kind in ('comment', 'blocker')),
  body        text not null check (char_length(body) between 1 and 4000),
  waiting_on  text references wbs(id) on delete set null,   -- optional: the WBS this blocker waits on
  resolved_at timestamptz,
  resolved_by text references members(id) on delete set null,
  created_at  timestamptz not null default now()
);
create index on comments (wbs_id);

create table activity (
  id         bigint generated always as identity primary key,
  wbs_id     text references wbs(id) on delete cascade,
  actor_id   text references members(id) on delete set null,
  action     text not null,   -- status | owner | join | leave | comment | blocker | resolve | reopen
  detail     jsonb not null default '{}',
  created_at timestamptz not null default now()
);
create index on activity (created_at desc);

-- ---------- triggers ----------

create function public.log_activity(p_wbs text, p_action text, p_detail jsonb default '{}')
returns void language sql security definer set search_path = '' as $$
  insert into public.activity (wbs_id, actor_id, action, detail)
  values (p_wbs, public.current_member_id(), p_action, p_detail)
$$;
revoke execute on function public.log_activity(text, text, jsonb) from public, anon, authenticated;

-- Keep dates in step with status, the way the old plan's rules did.
create function public.wbs_before_update() returns trigger
language plpgsql set search_path = '' as $$
declare today date := (now() at time zone 'America/New_York')::date;
begin
  new.updated_at := now();
  if new.status is distinct from old.status then
    if new.status = 'in_progress' then
      new.actual_start := coalesce(new.actual_start, today);
      new.actual_finish := null;
    elsif new.status = 'done' then
      new.actual_start := coalesce(new.actual_start, today);
      new.actual_finish := coalesce(new.actual_finish, today);
      new.progress := 100;
    else -- back to not_started
      new.actual_start := null;
      new.actual_finish := null;
    end if;
  end if;
  return new;
end $$;
create trigger wbs_before_update before update on wbs
  for each row execute function public.wbs_before_update();

create function public.wbs_after_update() returns trigger
language plpgsql security definer set search_path = '' as $$
begin
  if new.status is distinct from old.status then
    perform public.log_activity(new.id, 'status', jsonb_build_object('from', old.status, 'to', new.status));
  end if;
  if new.owner_id is distinct from old.owner_id then
    perform public.log_activity(new.id, 'owner', jsonb_build_object('from', old.owner_id, 'to', new.owner_id));
  end if;
  return null;
end $$;
create trigger wbs_after_update after update on wbs
  for each row execute function public.wbs_after_update();

create function public.contributors_log() returns trigger
language plpgsql security definer set search_path = '' as $$
begin
  if tg_op = 'INSERT' then
    perform public.log_activity(new.wbs_id, 'join', jsonb_build_object('member', new.member_id));
  else
    perform public.log_activity(old.wbs_id, 'leave', jsonb_build_object('member', old.member_id));
  end if;
  return null;
end $$;
create trigger contributors_log after insert or delete on contributors
  for each row execute function public.contributors_log();

-- Whoever resolves a blocker is recorded from their login, not from what the page sends.
create function public.comments_before_update() returns trigger
language plpgsql security definer set search_path = '' as $$
begin
  if new.resolved_at is distinct from old.resolved_at then
    if new.resolved_at is null then
      new.resolved_by := null;
    else
      new.resolved_at := now();
      new.resolved_by := public.current_member_id();
    end if;
  end if;
  return new;
end $$;
create trigger comments_before_update before update on comments
  for each row execute function public.comments_before_update();

create function public.comments_log() returns trigger
language plpgsql security definer set search_path = '' as $$
begin
  if tg_op = 'INSERT' then
    perform public.log_activity(new.wbs_id, new.kind, jsonb_build_object('comment', new.id));
  elsif new.resolved_at is distinct from old.resolved_at then
    perform public.log_activity(new.wbs_id, case when new.resolved_at is null then 'reopen' else 'resolve' end,
                                jsonb_build_object('comment', new.id));
  end if;
  return null;
end $$;
create trigger comments_log after insert or update on comments
  for each row execute function public.comments_log();

-- ---------- row level security ----------

alter table members      enable row level security;
alter table wbs          enable row level security;
alter table contributors enable row level security;
alter table comments     enable row level security;
alter table activity     enable row level security;

create policy "members read"      on members      for select to authenticated using ((select public.is_member()));
create policy "wbs read"          on wbs          for select to authenticated using ((select public.is_member()));
create policy "contributors read" on contributors for select to authenticated using ((select public.is_member()));
create policy "comments read"     on comments     for select to authenticated using ((select public.is_member()));
create policy "activity read"     on activity     for select to authenticated using ((select public.is_member()));

create policy "wbs add"  on wbs for insert to authenticated with check ((select public.is_member()));
create policy "wbs edit" on wbs for update to authenticated
  using ((select public.is_member())) with check ((select public.is_member()));

create policy "join as yourself"  on contributors for insert to authenticated
  with check (member_id = (select public.current_member_id()));
create policy "leave as yourself" on contributors for delete to authenticated
  using (member_id = (select public.current_member_id()));

create policy "comment as yourself" on comments for insert to authenticated
  with check (author_id = (select public.current_member_id()));
create policy "resolve blockers"    on comments for update to authenticated
  using ((select public.is_member()) and kind = 'blocker');
create policy "delete own comments" on comments for delete to authenticated
  using (author_id = (select public.current_member_id()));

-- Table privileges: nothing for signed-out visitors; column limits for signed-in ones.
revoke all on all tables in schema public from anon, authenticated;
grant select on members, wbs, contributors, comments, activity to authenticated;
grant insert, update on wbs to authenticated;
grant insert, delete on contributors to authenticated;
grant insert (wbs_id, kind, body, waiting_on), delete on comments to authenticated;
grant update (resolved_at) on comments to authenticated;
grant execute on function public.current_member_id(), public.is_member() to authenticated;

-- Live updates in the page
alter publication supabase_realtime add table wbs, contributors, comments, activity;

-- ---------- migration 002: add and delete WBS from the site ----------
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
