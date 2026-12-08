-- League and cup fixtures alongside arranged friendlies.
--
-- Sync everything now also reads the league's and each cup's Fixtures page
-- (competition-ajax.php action=league, leaguecup, ...) the way it reads
-- Competitions > Friendlies, and saves those rows in the same table. Each row
-- names the action (Soccer Manager CompType) it came from, so:
--   * a competition only cancels its own fixtures: target_dates may now be
--     { "<action>": [days read in full] }; a plain array is still accepted and
--     means the friendlies' days (the earlier client);
--   * the World Club Cup arrangement check only looks at friendlies.
--
-- @permissions private public.soccer_manager_scheduled_fixtures: written by save_soccer_manager_scheduled_fixtures(), read by league_phase_sm_arrangements()

alter table public.soccer_manager_scheduled_fixtures
  add column if not exists source_action text not null default 'friendly';
create index if not exists soccer_manager_scheduled_fixtures_action_idx
  on public.soccer_manager_scheduled_fixtures (game_world_id, source_action, fixture_date);

-- target_rows: [{fixtureId, date, competition, action, homeClubId, awayClubId, homeName, awayName,
-- played, homeScore, awayScore}] (action defaults to 'friendly'); target_dates: { action: [days] }
-- or, as before, [days] for friendlies. Returns {saved, cancelled}.
create or replace function public.save_soccer_manager_scheduled_fixtures(target_setup_id text, target_rows jsonb, target_dates jsonb default '[]'::jsonb)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  setup_id text := nullif(trim(target_setup_id), '');
  v_dates jsonb := coalesce(target_dates, '[]'::jsonb);
  v_world_id bigint;
  v_now timestamptz := now();
  v_saved integer := 0;
  v_cancelled integer := 0;
begin
  if (select auth.uid()) is null or not public.is_admin() then
    raise exception 'Global admin access required';
  end if;
  if setup_id is null or setup_id !~ '^[0-9]{1,18}$' then
    raise exception 'Soccer Manager setup id must be numeric';
  end if;
  if jsonb_typeof(target_rows) is distinct from 'array' or jsonb_typeof(v_dates) not in ('array', 'object') then
    raise exception 'target_rows must be an array and target_dates an array or an object';
  end if;
  if jsonb_array_length(target_rows) > 6000 then
    raise exception 'Save at most 6000 fixtures at a time';
  end if;
  if jsonb_typeof(v_dates) = 'array' then
    v_dates := jsonb_build_object('friendly', v_dates);
  end if;
  select id into v_world_id from public.game_worlds where external_world_id = setup_id::bigint order by id limit 1;
  if v_world_id is null then
    raise exception 'No archived Soccer Manager world %', setup_id;
  end if;

  with input as (
    select distinct on (r->>'fixtureId')
           r->>'fixtureId' fid, (r->>'date')::date d, nullif(r->>'competition', '') comp,
           case when r->>'action' ~ '^[a-z]{1,30}$' then r->>'action' else 'friendly' end act,
           r->>'homeClubId' hc, r->>'awayClubId' ac, nullif(r->>'homeName', '') hn, nullif(r->>'awayName', '') an,
           coalesce((r->>'played')::boolean, false) played,
           case when r->>'homeScore' ~ '^[0-9]{1,3}$' then (r->>'homeScore')::integer end hs,
           case when r->>'awayScore' ~ '^[0-9]{1,3}$' then (r->>'awayScore')::integer end aws
    from jsonb_array_elements(target_rows) r
    where r->>'fixtureId' ~ '^[1-9][0-9]{0,18}$' and r->>'date' ~ '^[0-9]{4}-[0-9]{2}-[0-9]{2}$'
      and r->>'homeClubId' ~ '^[1-9][0-9]{0,18}$' and r->>'awayClubId' ~ '^[1-9][0-9]{0,18}$'
  ),
  saved as (
    insert into public.soccer_manager_scheduled_fixtures as t (game_world_id, source_fixture_id, fixture_date, competition, source_action,
      home_source_club_id, away_source_club_id, home_team_id, away_team_id, home_name, away_name, played, home_score, away_score,
      first_seen_at, last_seen_at, cancelled_at)
    select v_world_id, i.fid, i.d, i.comp, i.act, i.hc, i.ac,
           (select cw.team_id from public.soccer_manager_club_crosswalk cw where cw.source_world_id = setup_id::bigint and cw.source_club_id = i.hc limit 1),
           (select cw.team_id from public.soccer_manager_club_crosswalk cw where cw.source_world_id = setup_id::bigint and cw.source_club_id = i.ac limit 1),
           i.hn, i.an, i.played, i.hs, i.aws, v_now, v_now, null
    from input i
    on conflict (game_world_id, source_fixture_id) do update set
      fixture_date = excluded.fixture_date, competition = excluded.competition, source_action = excluded.source_action,
      home_source_club_id = excluded.home_source_club_id, away_source_club_id = excluded.away_source_club_id,
      home_team_id = coalesce(excluded.home_team_id, t.home_team_id), away_team_id = coalesce(excluded.away_team_id, t.away_team_id),
      home_name = coalesce(excluded.home_name, t.home_name), away_name = coalesce(excluded.away_name, t.away_name),
      played = excluded.played, home_score = excluded.home_score, away_score = excluded.away_score,
      last_seen_at = v_now, cancelled_at = null
    returning 1
  )
  select count(*)::integer into v_saved from saved;

  -- A competition's fixtures no longer on one of its days that was read in full have been cancelled.
  update public.soccer_manager_scheduled_fixtures t
     set cancelled_at = v_now
   where t.game_world_id = v_world_id
     and t.cancelled_at is null
     and t.played = false
     and t.last_seen_at < v_now
     and exists (select 1 from jsonb_each(v_dates) a(action, days),
                   jsonb_array_elements(case when jsonb_typeof(a.days) = 'array' then a.days else '[]'::jsonb end) d
                 where a.action = t.source_action and case when (d #>> '{}') ~ '^[0-9]{4}-[0-9]{2}-[0-9]{2}$' then (d #>> '{}')::date end = t.fixture_date);
  get diagnostics v_cancelled = row_count;

  return jsonb_build_object('saved', v_saved, 'cancelled', v_cancelled);
end;
$$;

revoke all on function public.save_soccer_manager_scheduled_fixtures(text, jsonb, jsonb) from public;
grant execute on function public.save_soccer_manager_scheduled_fixtures(text, jsonb, jsonb) to authenticated;

-- World Club Cup fixtures are friendlies: two clubs' league or cup meeting near a
-- fixture's date is not its arrangement. As live (arrangement_status_swapped), plus
-- s.source_action = 'friendly'.
create or replace function public.league_phase_sm_arrangements(target_tournament_id bigint)
returns table (match_id bigint, sm_status text, sm_fixture_date date, sm_fixture_id text, sm_seen_at timestamptz)
language sql
stable
security definer
set search_path = ''
as $$
  select m.id,
         case when f.source_fixture_id is null then null
              when f.home_team_id = he.team_id and f.fixture_date = m.fixture_date then 'arranged'
              when f.home_team_id = ae.team_id and f.fixture_date = m.fixture_date
                then case when m.home_away_swapped_at is not null then 'swapped' else 'reversed' end
              else 'other_date' end,
         f.fixture_date, f.source_fixture_id, f.last_seen_at
  from public.matches m
  join public.tournaments t on t.id = m.tournament_id
  join public.tournament_entries he on he.id = m.home_entry_id
  join public.tournament_entries ae on ae.id = m.away_entry_id
  left join lateral (
    select s.* from public.soccer_manager_scheduled_fixtures s
    where s.game_world_id = t.game_world_id and s.cancelled_at is null and s.source_action = 'friendly'
      and ((s.home_team_id = he.team_id and s.away_team_id = ae.team_id)
           or (s.home_team_id = ae.team_id and s.away_team_id = he.team_id and s.fixture_date = m.fixture_date))
      and (m.fixture_date is null or s.fixture_date between m.fixture_date - 7 and m.fixture_date + 28)
    order by (s.home_team_id = case when m.home_away_swapped_at is not null then ae.team_id else he.team_id end and s.fixture_date = m.fixture_date) desc,
             (s.fixture_date = m.fixture_date) desc,
             abs(s.fixture_date - coalesce(m.fixture_date, s.fixture_date)), s.source_fixture_id
    limit 1
  ) f on true
  where m.tournament_id = target_tournament_id and (public.tournament_is_public(t.id) or public.can_assist_tournament(t.id));
$$;

revoke all on function public.league_phase_sm_arrangements(bigint) from public;
grant execute on function public.league_phase_sm_arrangements(bigint) to anon, authenticated;
