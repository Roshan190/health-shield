-- D-042. Not applied on the live project yet.
-- Run this in the SQL editor for project yodcqlkkmqssellzketa before the
-- GitHub Actions keepalive can succeed:
-- https://supabase.com/dashboard/project/yodcqlkkmqssellzketa/sql/new
--
-- One operational row. No health data. The scheduled ping calls
-- touch_ops_keepalive() (sets touched_at = now()) and reads that timestamp
-- back. Both are real Postgres statements. Do not point the ping at a vault
-- table, /auth/v1/health, or GET /rest/v1/ (those can succeed without a query).

create table public.ops_keepalive (
  id smallint primary key,
  touched_at timestamptz not null default now(),
  constraint ops_keepalive_singleton check (id = 1)
);

comment on table public.ops_keepalive is
  'D-042 singleton row for the free-plan keepalive. Not health data. Not used by the app.';

comment on column public.ops_keepalive.touched_at is
  'Last successful touch_ops_keepalive() call. Timestamp only.';

alter table public.ops_keepalive enable row level security;

-- New tables on this project can inherit broad default grants. Strip them,
-- then grant only the read and the single-column update the ping needs.
revoke all on table public.ops_keepalive from public, anon, authenticated, service_role;
grant select, update on table public.ops_keepalive to anon, authenticated;

create policy "ops_keepalive_select"
  on public.ops_keepalive
  for select
  to anon, authenticated
  using (id = 1);

create policy "ops_keepalive_update"
  on public.ops_keepalive
  for update
  to anon, authenticated
  using (id = 1)
  with check (id = 1);

insert into public.ops_keepalive (id, touched_at)
values (1, now());

create or replace function public.touch_ops_keepalive()
returns timestamptz
language sql
volatile
security invoker
set search_path = ''
as $$
  update public.ops_keepalive
  set touched_at = now()
  where id = 1
  returning touched_at;
$$;

comment on function public.touch_ops_keepalive() is
  'D-042. Sets ops_keepalive.touched_at = now() and returns it. No user data.';

revoke all on function public.touch_ops_keepalive() from public;
revoke all on function public.touch_ops_keepalive() from anon, authenticated, service_role;
grant execute on function public.touch_ops_keepalive() to anon, authenticated;

notify pgrst, 'reload schema';
