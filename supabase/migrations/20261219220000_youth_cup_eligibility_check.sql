-- Youth Cup eligibility check.
--
-- A tournament can set an age limit (max_player_age) and the date ages are
-- measured on (player_age_reference_date). When the SM sync archives a match's
-- line-ups, every player who actually played (matchRating present) is checked:
--   * age on the reference date, taken from the player snapshot history;
--   * on loan at the time of the match, if the tournament bans loans.
-- A clear breach forfeits the match 0-3 against the offending side (a double
-- forfeit if both sides breach; the result stands if the offender already lost
-- by more than three), notifies both managers and raises an admin alert.
-- Cases the history can't settle only raise an alert.
--
-- @permissions private public.player_age_on_date(bigint, text, date, integer, integer, date): helper called only by the security-definer eligibility functions.
-- @permissions private public.tournament_match_eligibility(bigint): helper called only by the security-definer enforcement trigger and admin report.
-- @permissions private public.enforce_tournament_match_eligibility(bigint): run only by the deferred triggers on soccer_manager_match_players and matches.

alter table public.tournaments
  add column if not exists max_player_age integer,
  add column if not exists player_age_reference_date date,
  add column if not exists loans_allowed boolean not null default true;

update public.tournaments
   set max_player_age = 21,
       player_age_reference_date = date '2026-11-17',
       loans_allowed = false
 where id = 72;

-- Eligibility rulings raise their own kind of admin alert.
alter table public.admin_alert_log drop constraint if exists admin_alert_log_kind_check;
alter table public.admin_alert_log
  add constraint admin_alert_log_kind_check
  check (kind in ('gold', 'login', 'tournament_eligibility'));

create index if not exists matches_source_id_idx
  on public.matches (source_id)
  where source_id is not null;

-- Forfeits already recorded by hand must not be overwritten by a later sync of
-- the same fixture (apply_sm_friendly_to_league_phase re-applies sm_sync rows).
update public.matches
   set decided_by = 'eligibility_ruling',
       home_normal_time_score = home_score,
       away_normal_time_score = away_score
 where tournament_id = 72
   and forfeit
   and status = 'forfeit'
   and notes ilike 'Forfeit%ineligible player%';

-- Age of one player on a date, from the snapshot history.
-- Returns status 'ok', 'over' or 'unknown' plus the best age estimate.
create or replace function public.player_age_on_date(
  p_game_world_id bigint,
  p_source_player_id text,
  p_reference_date date,
  p_max_age integer,
  p_match_age integer,
  p_match_date date
)
returns table (status text, age integer, basis text)
language plpgsql
stable
security definer
set search_path to ''
as $function$
declare
  v_age integer;
  v_at timestamptz;
  v_lower integer;
  v_after_age integer;
  v_after_at timestamptz;
begin
  -- Latest snapshot on or before the reference date.
  select ps.age, ps.captured_at into v_age, v_at
  from public.soccer_manager_players sp
  join public.soccer_manager_player_snapshots ps on ps.player_id = sp.id
  -- A player's age is the same in every world, so use every world's history.
  where sp.game_world_id in (select gw.id from public.game_worlds gw)
    and sp.source_player_id = p_source_player_id
    and ps.age is not null
    and ps.captured_at < (p_reference_date + 1)::timestamptz
  order by ps.captured_at desc
  limit 1;

  -- Earliest snapshot after it. Ages only go up, so an age within the limit
  -- then was within it on the reference date too.
  select ps.age, ps.captured_at into v_after_age, v_after_at
  from public.soccer_manager_players sp
  join public.soccer_manager_player_snapshots ps on ps.player_id = sp.id
  -- A player's age is the same in every world, so use every world's history.
  where sp.game_world_id in (select gw.id from public.game_worlds gw)
    and sp.source_player_id = p_source_player_id
    and ps.age is not null
    and ps.captured_at >= (p_reference_date + 1)::timestamptz
  order by ps.captured_at
  limit 1;

  if v_age is not null then
    -- Over the limit before the date: over on it too.
    if v_age > p_max_age then
      return query select 'over'::text, v_age, 'snapshot ' || to_char(v_at, 'DD Mon YYYY');
      return;
    end if;
    -- Within the limit on the day itself, or on some later date.
    if v_at::date = p_reference_date then
      return query select 'ok'::text, v_age, 'snapshot ' || to_char(v_at, 'DD Mon YYYY');
      return;
    end if;
    if v_after_age is not null and v_after_age <= p_max_age then
      return query select 'ok'::text, v_after_age, 'snapshot ' || to_char(v_after_at, 'DD Mon YYYY');
      return;
    end if;
    -- Below the limit less than a year before: no birthday can take them over.
    if v_age < p_max_age and p_reference_date - v_at::date < 365 then
      return query select 'ok'::text, v_age, 'snapshot ' || to_char(v_at, 'DD Mon YYYY');
      return;
    end if;
    -- Within the limit before, over it after: the birthday may fall either side.
    return query select 'unknown'::text, v_age,
      'aged ' || v_age || ' on ' || to_char(v_at, 'DD Mon YYYY')
      || coalesce(', ' || v_after_age || ' on ' || to_char(v_after_at, 'DD Mon YYYY'), '');
    return;
  end if;

  v_age := v_after_age;
  v_at := v_after_at;

  if v_age is null then
    v_age := p_match_age;
    v_at := p_match_date::timestamptz;
  end if;

  if v_age is null then
    return query select 'unknown'::text, null::integer, 'no age recorded'::text;
    return;
  end if;

  if v_age <= p_max_age then
    return query select 'ok'::text, v_age, 'aged ' || v_age || ' later';
    return;
  end if;

  -- Lowest age they can have been on the reference date.
  v_lower := v_age - ceil(greatest(v_at::date - p_reference_date, 0) / 365.25)::integer;
  if v_lower > p_max_age then
    return query select 'over'::text, v_lower, 'aged ' || v_age || ' on ' || to_char(v_at, 'DD Mon YYYY');
  else
    return query select 'unknown'::text, v_age, 'aged ' || v_age || ' on ' || to_char(v_at, 'DD Mon YYYY') || ', no earlier record';
  end if;
end;
$function$;

-- Every player who played in a tournament match, with their eligibility.
create or replace function public.tournament_match_eligibility(p_match_id bigint)
returns table (
  team_side text,
  entry_id bigint,
  player_name text,
  source_player_id text,
  age_status text,
  age_on_reference integer,
  age_basis text,
  on_loan boolean
)
language sql
stable
security definer
set search_path to ''
as $function$
  with m as (
    select m.id, m.home_entry_id, m.away_entry_id, m.source_id,
           coalesce(m.fixture_date, m.played_at::date) as match_date,
           t.game_world_id, t.max_player_age, t.player_age_reference_date, t.loans_allowed,
           he.team_id as entry_home_team_id
    from public.matches m
    join public.tournaments t on t.id = m.tournament_id
    join public.tournament_entries he on he.id = m.home_entry_id
    where m.id = p_match_id
      and t.max_player_age is not null
      and t.player_age_reference_date is not null
      and m.source_id like 'sm:%'
  ),
  snap as (
    select distinct on (s.source_fixture_id)
           s.id as snapshot_id, s.home_team_id as sm_home_team_id, s.captured_at as snapshot_at, m.*
    from m
    join public.soccer_manager_match_snapshots s
      on s.game_world_id = m.game_world_id
     and s.source_fixture_id = substr(m.source_id, 4)
    order by s.source_fixture_id, s.source_version desc
  )
  select
    p.team_side,
    -- SM's home side is our away side when the fixture was played with home and away swapped.
    case when (p.team_side = 'h') = (snap.sm_home_team_id is not distinct from snap.entry_home_team_id)
         then snap.home_entry_id else snap.away_entry_id end,
    p.player_name,
    p.source_player_id,
    a.status,
    a.age,
    a.basis,
    coalesce((
      select ps.loaned
      from public.soccer_manager_players sp
      join public.soccer_manager_player_snapshots ps on ps.player_id = sp.id
      where sp.game_world_id = snap.game_world_id
        and sp.source_player_id = p.source_player_id
        and ps.captured_at < (snap.match_date + 1)::timestamptz
        and ps.captured_at >= (snap.match_date - 7)::timestamptz
      order by ps.captured_at desc
      limit 1
    ), false) and not snap.loans_allowed
  from snap
  join public.soccer_manager_match_players p on p.match_snapshot_id = snap.snapshot_id
  cross join lateral public.player_age_on_date(
    snap.game_world_id, p.source_player_id, snap.player_age_reference_date, snap.max_player_age,
    nullif(p.source_data->>'age', '')::integer, snap.match_date
  ) a
  where p.source_data->>'matchRating' is not null
    and p.source_player_id is not null;
$function$;

-- Apply the ruling to one synced match. Idempotent: it acts only on a result
-- the sync has just written (decided_by = 'sm_sync'), so a forfeit already
-- applied, or a result reinstated on appeal, is left alone.
create or replace function public.enforce_tournament_match_eligibility(p_match_id bigint)
returns text
language plpgsql
security definer
set search_path to ''
as $function$
declare
  m record;
  r record;
  home_bad text[] := '{}';
  away_bad text[] := '{}';
  unclear text[] := '{}';
  v_home text;
  v_away text;
  v_tournament text;
  v_deadline date;
  v_hs integer;
  v_as integer;
  v_offender bigint;
  v_note text;
  v_title text;
  v_body text;
  v_account bigint;
  v_entry bigint;
  v_manager bigint;
  v_outcome text;
begin
  select mt.*, t.name as tournament_name, t.max_player_age, t.player_age_reference_date
    into m
  from public.matches mt
  join public.tournaments t on t.id = mt.tournament_id
  where mt.id = p_match_id
    and t.max_player_age is not null
    and t.player_age_reference_date is not null
  for update of mt;

  if m.id is null or m.status <> 'played' or m.decided_by is distinct from 'sm_sync'
     or m.home_score is null or m.away_score is null then
    return 'skipped';
  end if;

  for r in select * from public.tournament_match_eligibility(p_match_id) loop
    if r.age_status = 'over' or r.on_loan then
      if r.entry_id = m.home_entry_id then
        home_bad := home_bad || (initcap(r.player_name) || case when r.on_loan then ' (on loan)' else ' (' || r.age_on_reference || ')' end);
      else
        away_bad := away_bad || (initcap(r.player_name) || case when r.on_loan then ' (on loan)' else ' (' || r.age_on_reference || ')' end);
      end if;
    elsif r.age_status = 'unknown' then
      unclear := unclear || (initcap(r.player_name) || ': ' || r.age_basis);
    end if;
  end loop;

  v_home := public.top100_entry_club_name(m.home_entry_id);
  v_away := public.top100_entry_club_name(m.away_entry_id);
  v_tournament := m.tournament_name;

  if cardinality(unclear) > 0 then
    insert into public.admin_alert_log (kind, severity, title, body, dedupe_key)
    values ('tournament_eligibility', 'warning',
            v_tournament || ': check ages in ' || v_home || ' v ' || v_away,
            'Could not confirm these players were within the age limit on '
              || to_char(m.player_age_reference_date, 'FMDD Mon YYYY') || ': '
              || array_to_string(unclear, '; ') || '. Soccer Manager fixture ' || substr(m.source_id, 4) || '.',
            'eligibility-unclear:' || m.id || ':' || m.source_id)
    on conflict (dedupe_key) do nothing;
  end if;

  if cardinality(home_bad) = 0 and cardinality(away_bad) = 0 then
    return case when cardinality(unclear) > 0 then 'unclear' else 'ok' end;
  end if;

  -- Appeals close at 10pm on the Monday after the match.
  v_deadline := coalesce(m.fixture_date, m.played_at::date);
  v_deadline := v_deadline + case when extract(isodow from v_deadline)::integer = 1 then 7
                                  else 8 - extract(isodow from v_deadline)::integer end;

  if cardinality(home_bad) > 0 and cardinality(away_bad) > 0 then
    v_note := 'Double forfeit 0-0: ineligible players on both sides. '
      || v_home || ' fielded ' || array_to_string(home_bad, ', ') || '; '
      || v_away || ' fielded ' || array_to_string(away_bad, ', ') || '.';
    update public.matches
       set status = 'forfeit', forfeit = true, home_score = 0, away_score = 0,
           home_normal_time_score = 0, away_normal_time_score = 0,
           home_extra_time_score = null, away_extra_time_score = null,
           home_penalty_score = null, away_penalty_score = null,
           winner_entry_id = null, loser_entry_id = null, decided_by = 'eligibility_ruling',
           notes = v_note || ' (in SM: ' || m.home_score || '-' || m.away_score || '). Soccer Manager fixture '
                   || substr(m.source_id, 4) || '. Appeals until 10pm Mon ' || to_char(v_deadline, 'FMDD Mon') || '.'
     where id = m.id;
    update public.forfeits set reason = 'Ineligible players', penalty = 'Double forfeit — 0 points'
     where match_id = m.id;
    v_outcome := 'double_forfeit';
  else
    v_offender := case when cardinality(home_bad) > 0 then m.home_entry_id else m.away_entry_id end;
    v_note := (case when v_offender = m.home_entry_id then v_home else v_away end) || ' fielded '
      || array_to_string(case when v_offender = m.home_entry_id then home_bad else away_bad end, ', ')
      || ', over the age limit on ' || to_char(m.player_age_reference_date, 'FMDD Mon YYYY') || ' or on loan.';

    if (v_offender = m.home_entry_id and m.away_score - m.home_score > 3)
       or (v_offender = m.away_entry_id and m.home_score - m.away_score > 3) then
      -- Lost by more than the forfeit margin: the result stands, the offence is recorded.
      update public.matches
         set decided_by = 'eligibility_ruling',
             notes = 'Result stands (lost by more than 3): ineligible player. ' || v_note
                     || ' Soccer Manager fixture ' || substr(m.source_id, 4) || '.'
       where id = m.id;
      select manager_id into v_manager from public.tournament_entries where id = v_offender;
      if v_manager is not null then
        insert into public.forfeits (match_id, forfeiting_entry_id, manager_id, reason, penalty, affects_prize_draw, source)
        values (m.id, v_offender, v_manager, 'Ineligible players: ' || cardinality(case when v_offender = m.home_entry_id then home_bad else away_bad end) || ' ineligible',
                'Result stands (lost by more than 3)', true, 'match_ruling');
      end if;
      v_outcome := 'result_stands';
    else
      v_hs := case when v_offender = m.home_entry_id then 0 else 3 end;
      v_as := case when v_offender = m.away_entry_id then 0 else 3 end;
      update public.matches
         set status = 'forfeit', forfeit = true, home_score = v_hs, away_score = v_as,
             home_normal_time_score = v_hs, away_normal_time_score = v_as,
             home_extra_time_score = null, away_extra_time_score = null,
             home_penalty_score = null, away_penalty_score = null,
             winner_entry_id = case when v_offender = m.home_entry_id then m.away_entry_id else m.home_entry_id end,
             loser_entry_id = v_offender,
             decided_by = 'eligibility_ruling',
             notes = 'Forfeit ' || v_hs || '-' || v_as || ': ineligible player. ' || v_note
                     || ' (in SM: ' || m.home_score || '-' || m.away_score || '). Soccer Manager fixture '
                     || substr(m.source_id, 4) || '. Appeals until 10pm Mon ' || to_char(v_deadline, 'FMDD Mon') || '.'
       where id = m.id;
      update public.forfeits
         set reason = 'Ineligible players: ' || cardinality(case when v_offender = m.home_entry_id then home_bad else away_bad end) || ' ineligible',
             penalty = 'Match forfeited 0–3'
       where match_id = m.id;
      v_outcome := 'forfeit';
    end if;
  end if;

  v_title := v_tournament || ': ' || v_home || ' v ' || v_away || ' ruled on eligibility';
  v_body := v_note || case when v_outcome = 'result_stands' then ' The result stands as they lost by more than 3.'
                           else ' The match is recorded as a forfeit.' end
            || ' Appeals until 10pm Mon ' || to_char(v_deadline, 'FMDD Mon') || '.';

  foreach v_entry in array array[m.home_entry_id, m.away_entry_id] loop
    for v_account in select public.top100_entry_accounts(v_entry) loop
      perform public.enqueue_manager_notification(
        v_account, 'results', v_title, v_body, '/', 'eligibility:' || m.id || ':' || v_account
      );
    end loop;
  end loop;

  insert into public.admin_alert_log (kind, severity, title, body, dedupe_key)
  values ('tournament_eligibility', 'warning', v_title,
          v_body || ' Managers were notified in the app; send the emails.',
          'eligibility-ruling:' || m.id || ':' || m.source_id)
  on conflict (dedupe_key) do nothing;

  insert into public.audit_log (action, entity_type, entity_id, new_data, changed_by, created_at)
  values ('eligibility_ruling', 'match', m.id,
          jsonb_build_object('outcome', v_outcome, 'home', home_bad, 'away', away_bad, 'unclear', unclear,
                             'sm_score', jsonb_build_array(m.home_score, m.away_score)),
          'sm_sync', now());

  return v_outcome;
end;
$function$;

-- Runs at commit, once the whole line-up and the synced result are in.
create or replace function public.sm_match_players_eligibility()
returns trigger
language plpgsql
security definer
set search_path to ''
as $function$
declare
  v_match bigint;
  v_seen text := coalesce(current_setting('top100.eligibility_checked', true), '');
begin
  -- One check per snapshot per transaction, not one per player row.
  if position(',' || new.match_snapshot_id || ',' in v_seen) > 0 then
    return null;
  end if;
  perform set_config('top100.eligibility_checked',
                     coalesce(nullif(v_seen, ''), ',') || new.match_snapshot_id || ',', true);

  for v_match in
    select m.id
    from public.soccer_manager_match_snapshots s
    join public.matches m on m.source_id = 'sm:' || s.source_fixture_id
    join public.tournaments t on t.id = m.tournament_id and t.game_world_id = s.game_world_id
    where s.id = new.match_snapshot_id
      and t.max_player_age is not null
      and m.status = 'played'
      and m.decided_by = 'sm_sync'
  loop
    perform public.enforce_tournament_match_eligibility(v_match);
  end loop;
  return null;
end;
$function$;

drop trigger if exists sm_match_players_eligibility on public.soccer_manager_match_players;
create constraint trigger sm_match_players_eligibility
  after insert on public.soccer_manager_match_players
  deferrable initially deferred
  for each row execute function public.sm_match_players_eligibility();

-- Results can also reach a fixture later, from a snapshot archived earlier
-- (apply_sm_results_to_tournament), with no new line-up rows. Check those too,
-- at commit. The ruling's own update sets decided_by = 'eligibility_ruling',
-- so it does not trigger another check.
create or replace function public.sm_synced_result_eligibility()
returns trigger
language plpgsql
security definer
set search_path to ''
as $function$
begin
  if new.status = 'played' and new.decided_by = 'sm_sync' and new.source_id like 'sm:%'
     and exists (select 1 from public.tournaments t
                 where t.id = new.tournament_id and t.max_player_age is not null) then
    perform public.enforce_tournament_match_eligibility(new.id);
  end if;
  return null;
end;
$function$;

drop trigger if exists sm_synced_result_eligibility on public.matches;
create constraint trigger sm_synced_result_eligibility
  after insert or update of status, home_score, away_score, decided_by, source_id on public.matches
  deferrable initially deferred
  for each row execute function public.sm_synced_result_eligibility();

-- Admin view of every played match in an age-limited tournament.
create or replace function public.tournament_eligibility_report(p_tournament_id bigint)
returns table (
  match_id bigint,
  round text,
  home text,
  away text,
  team text,
  player_name text,
  age_status text,
  age_on_reference integer,
  age_basis text,
  on_loan boolean,
  match_status text
)
language plpgsql
stable
security definer
set search_path to ''
as $function$
begin
  if not public.is_admin() then
    raise exception 'Global admin access required';
  end if;
  return query
    select m.id, m.round,
           public.top100_entry_club_name(m.home_entry_id),
           public.top100_entry_club_name(m.away_entry_id),
           public.top100_entry_club_name(e.entry_id),
           e.player_name, e.age_status, e.age_on_reference, e.age_basis, e.on_loan, m.status
    from public.matches m
    cross join lateral public.tournament_match_eligibility(m.id) e
    where m.tournament_id = p_tournament_id
      and m.status in ('played', 'forfeit')
      and (e.age_status <> 'ok' or e.on_loan)
    order by m.round, m.id, e.entry_id, e.player_name;
end;
$function$;

revoke all on function public.player_age_on_date(bigint, text, date, integer, integer, date) from public, anon, authenticated;
revoke all on function public.tournament_match_eligibility(bigint) from public, anon, authenticated;
revoke all on function public.enforce_tournament_match_eligibility(bigint) from public, anon, authenticated;
revoke all on function public.sm_match_players_eligibility() from public, anon, authenticated;
revoke all on function public.sm_synced_result_eligibility() from public, anon, authenticated;
revoke all on function public.tournament_eligibility_report(bigint) from public, anon;
grant execute on function public.tournament_eligibility_report(bigint) to authenticated;
