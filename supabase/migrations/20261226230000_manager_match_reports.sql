-- Short match reports by the managers involved, shown with the result on the public league-phase page.
--
-- They are stored as match_comments of a new type, 'manager_report', so the existing moderation page,
-- content reports and "match comments" notifications cover them. Unlike press-room comments, whose
-- name is typed in, a report can only be written through submit_match_report(), by the signed-in
-- manager of one of the two clubs: the insert policies do not allow the new type.

alter table public.match_comments
  add column if not exists manager_id bigint references public.managers(id) on delete cascade,
  add column if not exists entry_id bigint references public.tournament_entries(id) on delete cascade,
  add column if not exists updated_at timestamptz;

alter table public.match_comments drop constraint if exists match_comments_comment_type_check;
alter table public.match_comments add constraint match_comments_comment_type_check
  check (comment_type in ('pre_match', 'post_match', 'admin_preview', 'admin_report', 'manager_report'));

alter table public.match_comments drop constraint if exists match_comments_manager_report_check;
alter table public.match_comments add constraint match_comments_manager_report_check
  check ((comment_type = 'manager_report') = (manager_id is not null)
         and (comment_type = 'manager_report') = (entry_id is not null));

-- One report per manager per match. A hidden or removed one still counts, so it can't be posted again.
create unique index if not exists match_comments_one_report_per_manager
  on public.match_comments (match_id, manager_id) where comment_type = 'manager_report';
create index if not exists match_comments_entry_id_idx on public.match_comments (entry_id) where entry_id is not null;
create index if not exists match_comments_manager_id_idx on public.match_comments (manager_id) where manager_id is not null;

-- Write, or rewrite, the signed-in manager's report on a match their club played.
create or replace function public.submit_match_report(p_match_id bigint, p_report text)
returns bigint
language plpgsql
security definer
set search_path to ''
as $function$
declare
  v_manager_id bigint;
  v_manager_name text;
  v_match record;
  v_entry_id bigint;
  v_existing record;
  v_report text := trim(coalesce(p_report, ''));
  v_id bigint;
begin
  select account.manager_id, coalesce(nullif(trim(manager.display_name), ''), manager.name)
    into v_manager_id, v_manager_name
  from public.manager_portal_accounts account
  join public.managers manager on manager.id = account.manager_id
  where account.auth_user_id = auth.uid() and account.active;
  if v_manager_id is null then raise exception 'Sign in with your manager account to write a match report.'; end if;

  if length(v_report) < 20 then raise exception 'Write at least 20 characters.'; end if;
  if length(v_report) > 500 then raise exception 'Keep your match report to 500 characters.'; end if;

  select m.id, m.tournament_id, m.status, m.home_entry_id, m.away_entry_id into v_match
  from public.matches m
  join public.tournaments t on t.id = m.tournament_id
  where m.id = p_match_id
    and t.tournament_structure = 'league_knockout'
    and t.archived_at is null
    and public.tournament_is_public(t.id);
  if v_match.id is null then raise exception 'Match not found.'; end if;
  if v_match.status <> 'played' then raise exception 'You can write a report once the match has been played.'; end if;

  select e.id into v_entry_id
  from public.tournament_entries e
  where e.manager_id = v_manager_id and e.id in (v_match.home_entry_id, v_match.away_entry_id)
  limit 1;
  if v_entry_id is null then raise exception 'You can only report on your own matches.'; end if;

  select c.id, c.status into v_existing
  from public.match_comments c
  where c.match_id = p_match_id and c.manager_id = v_manager_id and c.comment_type = 'manager_report'
  for update;

  if v_existing.id is not null then
    if v_existing.status <> 'visible' then raise exception 'This report was taken down by an administrator and can''t be changed.'; end if;
    -- A headline quote or editor's pick was given to the old wording.
    update public.match_comments
       set comment = v_report, updated_at = now(), is_pinned = false, editor_pick = false
     where id = v_existing.id and comment is distinct from v_report;
    return v_existing.id;
  end if;

  insert into public.match_comments (match_id, tournament_id, manager_id, entry_id, manager_name, club_name, comment, comment_type, contribution_type, status)
  values (p_match_id, v_match.tournament_id, v_manager_id, v_entry_id, v_manager_name, public.top100_entry_club_name(v_entry_id), v_report, 'manager_report', 'statement', 'visible')
  returning id into v_id;
  return v_id;
end;
$function$;

revoke all on function public.submit_match_report(bigint, text) from public, anon;
grant execute on function public.submit_match_report(bigint, text) to authenticated;
