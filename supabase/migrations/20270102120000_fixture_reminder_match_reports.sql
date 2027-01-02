-- League-stage scores are added from Soccer Manager Sync, so the fixture-day reminder no longer
-- asks managers to submit them and mentions the optional match report instead. Knockout fixtures
-- keep the old wording, because My Matches still takes their results from managers.
create or replace function public.enqueue_due_fixture_reminders()
returns integer
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_today date := (now() at time zone 'Europe/London')::date;
  v_count integer := 0;
  v_row record;
  v_account bigint;
  v_entry bigint;
begin
  if extract(hour from now() at time zone 'Europe/London') < 8 then return 0; end if;

  for v_row in
    select match.id, match.fixture_date, match.home_entry_id, match.away_entry_id, match.round, match.stage, tournament.name as tournament
    from public.matches match
    join public.tournaments tournament on tournament.id = match.tournament_id and tournament.is_public = true
    where match.fixture_date in (v_today, v_today + 1)
      and match.home_entry_id is not null
      and match.away_entry_id is not null
      and coalesce(lower(match.status), 'scheduled') not in ('played', 'forfeit', 'voided', 'cancelled')
  loop
    foreach v_entry in array array[v_row.home_entry_id, v_row.away_entry_id] loop
      for v_account in select public.top100_entry_accounts(v_entry) loop
        perform public.enqueue_manager_notification(
          v_account, 'fixtures',
          case when v_row.fixture_date = v_today then 'Today: ' else 'Tomorrow: ' end
            || public.top100_entry_club_name(v_row.home_entry_id) || ' v ' || public.top100_entry_club_name(v_row.away_entry_id),
          v_row.tournament || ' · ' || coalesce(v_row.round, v_row.stage, 'Fixture')
            || case
              when v_row.fixture_date > v_today then ' · make sure the SM match is arranged'
              when v_row.stage = 'league' then ' · no need to submit the result, but you can add a short match report afterwards'
              else ' · submit the result once it is played'
            end,
          '/',
          'fixture-reminder:' || v_row.id || ':' || v_row.fixture_date || ':' || (v_row.fixture_date = v_today) || ':' || v_account
        );
        v_count := v_count + 1;
      end loop;
    end loop;
  end loop;
  return v_count;
end;
$$;

revoke all on function public.enqueue_due_fixture_reminders() from public, anon, authenticated;
grant execute on function public.enqueue_due_fixture_reminders() to service_role;
