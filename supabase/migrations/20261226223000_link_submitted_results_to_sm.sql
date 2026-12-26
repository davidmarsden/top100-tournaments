-- Results managers submit themselves, once SM Sync has the match.
--
-- A score submitted before the sync made the match 'played', so the sync passed it over: it was never
-- linked to its Soccer Manager match, the submission waited for an administrator, and the Youth Cup
-- age check (which runs on linked results only) never saw it. Now, when a synced friendly is the match
-- a manager already submitted:
--   * same score: the match is linked, its stats are filled in, the submission is approved, and the
--     eligibility triggers then check the players as for any synced result;
--   * different score: nothing is changed and administrators get an alert.
-- Forfeits managers report, results an organiser ruled on and appealed submissions keep their review.

alter table public.admin_alert_log drop constraint if exists admin_alert_log_kind_check;
alter table public.admin_alert_log
  add constraint admin_alert_log_kind_check
  check (kind in ('gold', 'login', 'tournament_eligibility', 'tournament_result'));

create or replace function public.apply_sm_friendly_to_league_phase(snapshot_id bigint)
returns integer
language plpgsql
security definer
set search_path to 'public'
as $function$
declare
  s record;
  played date;
  target record;
  hp numeric; ap numeric; hst integer; ast integer;
  hs integer; aws integer;
  hside text; aside text;
  cur record;
  sub record;
  approved bigint;
begin
  select * into s from public.soccer_manager_match_snapshots where id = snapshot_id;
  if s.id is null or s.competition_code is distinct from 'friendly' then return 0; end if;
  if s.home_team_id is null or s.away_team_id is null or s.home_score is null or s.away_score is null then return 0; end if;
  -- Only the newest capture of a Soccer Manager match counts.
  if exists (select 1 from public.soccer_manager_match_snapshots n
             where n.game_world_id = s.game_world_id and n.source_fixture_id = s.source_fixture_id and n.source_version > s.source_version) then
    return 0;
  end if;

  played := coalesce(nullif(s.source_data #>> '{fixture,date}', '')::date, s.captured_at::date);

  select m.id, m.fixture_date, m.round, m.home_entry_id, m.away_entry_id, t.name as tournament_name,
         (he.team_id = s.away_team_id) as flipped into target
  from public.matches m
  join public.tournaments t on t.id = m.tournament_id
  join public.tournament_entries he on he.id = m.home_entry_id
  join public.tournament_entries ae on ae.id = m.away_entry_id
  where t.tournament_structure = 'league_knockout'
    and t.archived_at is null
    and t.game_world_id = s.game_world_id
    and ((he.team_id = s.home_team_id and ae.team_id = s.away_team_id)
         or (m.home_away_swapped_at is not null and he.team_id = s.away_team_id and ae.team_id = s.home_team_id))
    and coalesce(m.locked, false) = false
    and (m.status in ('scheduled', 'postponed')
         or (m.decided_by = 'sm_sync' and m.source_id = 'sm:' || s.source_fixture_id)
         -- A score a manager submitted before the sync, not yet linked to its SM match.
         or (m.status = 'played' and m.decided_by is null and m.source_id is null
             and exists (select 1 from public.manager_result_submissions r
                         where r.match_id = m.id and r.submission_ruling = 'played' and r.status <> 'withdrawn')))
    and (m.fixture_date is null or played between m.fixture_date - 7 and m.fixture_date + 28)
    -- A Soccer Manager match fills one fixture only.
    and not exists (select 1 from public.matches o where o.source_id = 'sm:' || s.source_fixture_id and o.id <> m.id)
  -- Nearest fixture date first (two-legged ties have both orientations a week apart), then the unswapped orientation.
  order by abs(coalesce(played - m.fixture_date, 0)), (he.team_id = s.away_team_id), m.fixture_date, m.id
  limit 1;

  if target.id is null then return 0; end if;
  -- Lock the match before its submission, the order submit_manager_result_with_ruling uses, and work
  -- from the locked row: a manager may have submitted or changed the score since it was picked.
  select m.status, m.decided_by, m.source_id, m.home_score, m.away_score, coalesce(m.locked, false) as locked into cur
  from public.matches m where m.id = target.id for update;
  if cur.locked or not (cur.status in ('scheduled', 'postponed')
                        or (cur.decided_by = 'sm_sync' and cur.source_id = 'sm:' || s.source_fixture_id)
                        or (cur.status = 'played' and cur.decided_by is null and cur.source_id is null)) then
    return 0;
  end if;
  -- The fixture's own home and away, whichever club hosted in Soccer Manager.
  hs := case when target.flipped then s.away_score else s.home_score end;
  aws := case when target.flipped then s.home_score else s.away_score end;
  if cur.source_id = 'sm:' || s.source_fixture_id and cur.home_score = hs and cur.away_score = aws then
    return 0; -- already filled from this capture
  end if;

  if cur.status = 'played' and cur.decided_by is null then
    select r.id, r.status into sub
    from public.manager_result_submissions r
    where r.match_id = target.id and r.submission_ruling = 'played' and r.status <> 'withdrawn'
    for update;
    if sub.id is null then return 0; end if;
    if cur.home_score is distinct from hs or cur.away_score is distinct from aws then
      -- The two disagree: leave the match alone and let an organiser decide.
      insert into public.admin_alert_log (kind, severity, title, body, dedupe_key)
      values ('tournament_result', 'warning',
              target.tournament_name || ': check the score of ' || public.top100_entry_club_name(target.home_entry_id)
                || ' v ' || public.top100_entry_club_name(target.away_entry_id),
              coalesce(target.round || '. ', '') || 'A manager submitted ' || cur.home_score || '-' || cur.away_score
                || ' but Soccer Manager has ' || hs || '-' || aws
                || case when target.flipped then ' (home and away swapped by agreement)' else '' end
                || '. The submitted score has been left in place and its players have not been checked. Soccer Manager fixture '
                || s.source_fixture_id || '.',
              'result-mismatch:' || target.id || ':' || s.source_fixture_id || ':' || cur.home_score || '-' || cur.away_score || ':' || hs || '-' || aws)
      on conflict (dedupe_key) do nothing;
      return 0;
    end if;
    -- They agree: the SM match confirms the submission. One a manager has appealed or disputed
    -- stays open for the organiser, as the appeal may be about more than the score.
    if sub.status in ('pending_confirmation', 'pending_admin_check', 'opponent_confirmed') then
      update public.manager_result_submissions
         set status = 'final', resolved_home_score = hs, resolved_away_score = aws, resolved_at = now(), updated_at = now(),
             resolution_note = 'Approved automatically: matches Soccer Manager fixture ' || s.source_fixture_id
       where id = sub.id;
      approved := sub.id;
    end if;
  end if;

  -- Soccer Manager's side for the fixture's home and away clubs.
  hside := case when target.flipped then 'away' else 'home' end;
  aside := case when target.flipped then 'home' else 'away' end;
  hp := nullif(s.source_data #>> array['stats', hside, 'possession'], '')::numeric;
  ap := nullif(s.source_data #>> array['stats', aside, 'possession'], '')::numeric;
  hst := nullif(s.source_data #>> array['stats', hside, 'shotsOnTarget'], '')::integer;
  ast := nullif(s.source_data #>> array['stats', aside, 'shotsOnTarget'], '')::integer;

  update public.matches m
     set home_score = hs,
         away_score = aws,
         home_normal_time_score = hs,
         away_normal_time_score = aws,
         home_possession = case when hp between 0 and 100 then hp end,
         away_possession = case when ap between 0 and 100 then ap end,
         home_shots_on_target = case when hst >= 0 then hst end,
         away_shots_on_target = case when ast >= 0 then ast end,
         winner_entry_id = case when hs > aws then m.home_entry_id when aws > hs then m.away_entry_id end,
         loser_entry_id = case when hs > aws then m.away_entry_id when aws > hs then m.home_entry_id end,
         status = 'played',
         decided_by = 'sm_sync',
         source_id = 'sm:' || s.source_fixture_id,
         played_at = played::timestamptz,
         notes = 'Result from SM Sync (Soccer Manager fixture ' || s.source_fixture_id || ')'
                 || case when target.flipped then '; home and away swapped by agreement' else '' end
   where m.id = target.id;

  insert into public.audit_log (action, entity_type, entity_id, new_data, changed_by, created_at)
  values ('sm_sync_result', 'match', target.id,
          jsonb_build_object('snapshot_id', s.id, 'fixture', s.source_fixture_id, 'home_score', hs, 'away_score', aws, 'played', played, 'swapped', target.flipped)
            || case when approved is not null then jsonb_build_object('approved_submission_id', approved) else '{}'::jsonb end,
          'sm_sync', now());
  return 1;
end;
$function$;

revoke all on function public.apply_sm_friendly_to_league_phase(bigint) from public, anon, authenticated;

-- Submitted results whose SM match is already archived: link them now.
do $$
declare
  snap record;
begin
  for snap in
    select distinct s.id, s.captured_at
    from public.manager_result_submissions r
    join public.matches m on m.id = r.match_id and m.status = 'played' and m.decided_by is null and m.source_id is null
    join public.tournaments t on t.id = m.tournament_id and t.tournament_structure = 'league_knockout' and t.archived_at is null
    join public.tournament_entries he on he.id = m.home_entry_id
    join public.tournament_entries ae on ae.id = m.away_entry_id
    join public.soccer_manager_match_snapshots s
      on s.game_world_id = t.game_world_id and s.competition_code = 'friendly'
     and ((s.home_team_id = he.team_id and s.away_team_id = ae.team_id)
          or (s.home_team_id = ae.team_id and s.away_team_id = he.team_id))
    where r.submission_ruling = 'played' and r.status <> 'withdrawn'
    order by s.captured_at, s.id
  loop
    perform public.apply_sm_friendly_to_league_phase(snap.id);
  end loop;
end;
$$;
