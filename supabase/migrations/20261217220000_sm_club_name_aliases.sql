-- Soccer Manager's UI update of 16 December 2026 shortened 13 German club names
-- ("Hertha BSC" became "H. Berlin", "1. FC Köln" became "Cologne"). "Cologne" matched
-- an old unused team, so Sync Everything stopped with
-- "Soccer Manager club rename Cologne (48506692) collides with another Top 100 team".
--
-- Top 100 keeps its own names. Clubs are still matched by their SM id.
-- 1. soccer_manager_canonical_club_name() maps an SM short name back to ours
--    (the same list as manager-lab src/lib/soccerManagerClubNames.js).
-- 2. The core archive no longer renames a club it has already linked; it keeps our
--    name instead of failing. New clubs and season winners go through the alias map.
-- 3. Rows the 17 December sync saved with short names are put back.

create or replace function public.soccer_manager_canonical_club_name(p_name text)
returns text
language sql
immutable
set search_path to ''
as $$
  select coalesce(
    (select alias.club_name from (values
      ('Cologne', '1. FC Köln'),
      ('Leverkusen', 'Bayer Leverkusen'),
      ('Bayern', 'Bayern München'),
      ('Dortmund', 'Borussia Dortmund'),
      ('Monchengladbach', 'Borussia Mönchengladbach'),
      ('Schalke', 'FC Schalke 04'),
      ('Hamburg', 'Hamburger SV'),
      ('H. Berlin', 'Hertha BSC'),
      ('Bremen', 'Werder Bremen'),
      ('Stuttgart', 'VfB Stuttgart'),
      ('Wolfsburg', 'VfL Wolfsburg'),
      ('Augsburg', 'FC Augsburg'),
      ('Hoffenheim', 'TSG 1899 Hoffenheim'),
      ('Frankfurt', 'Eintracht Frankfurt'),
      ('Freiburg', 'SC Freiburg'),
      ('Mainz', '1. FSV Mainz 05'),
      ('Leipzig', 'RB Leipzig'),
      ('Union Berlin', '1. FC Union Berlin'),
      ('U. Berlin', '1. FC Union Berlin')
    ) as alias(sm_name, club_name)
    where alias.sm_name = trim(p_name)),
    p_name
  );
$$;

-- Rewrites every string that is exactly a short club name, skipping places and free text.
create or replace function public.soccer_manager_canonicalize_club_names(p_value jsonb, p_key text default '')
returns jsonb
language plpgsql
immutable
set search_path to ''
as $$
declare
  result jsonb;
begin
  case jsonb_typeof(p_value)
    when 'string' then
      if p_key ~* '(city|town|place|birth|nation|country|stadium|message|text|description|headline|commentary)' then
        return p_value;
      end if;
      return to_jsonb(public.soccer_manager_canonical_club_name(p_value #>> '{}'));
    when 'object' then
      select coalesce(jsonb_object_agg(entry.key, public.soccer_manager_canonicalize_club_names(entry.value, entry.key)), '{}'::jsonb)
        into result
      from jsonb_each(p_value) entry;
      return result;
    when 'array' then
      select coalesce(jsonb_agg(public.soccer_manager_canonicalize_club_names(item.value, p_key) order by item.ordinality), '[]'::jsonb)
        into result
      from jsonb_array_elements(p_value) with ordinality item;
      return result;
    else
      return p_value;
  end case;
end;
$$;

revoke all on function public.soccer_manager_canonical_club_name(text) from public;
revoke all on function public.soccer_manager_canonicalize_club_names(jsonb, text) from public;
grant execute on function public.soccer_manager_canonical_club_name(text) to authenticated, service_role;
grant execute on function public.soccer_manager_canonicalize_club_names(jsonb, text) to service_role;

-- 2. Core archive, patched in place: every anchor must be found exactly once, or nothing changes.
do $migration$
declare
  function_ddl text;
  patches text[][] := array[
    [
      E'    v_club_name := nullif(trim(row_data.data->>''name''), '''');\n',
      E'    v_club_name := public.soccer_manager_canonical_club_name(nullif(trim(row_data.data->>''name''), ''''));\n'
    ],
    [
      E'      if v_case_matches > 0 then\n        raise exception ''Soccer Manager club rename % (%) collides with another Top 100 team'', v_club_name, v_club_id;\n      end if;\n',
      E'      -- A linked club keeps its Top 100 name, whatever Soccer Manager now calls it.\n'
      || E'      v_club_name := public.soccer_manager_canonical_club_name(coalesce(v_existing_source_name, v_existing_team_name, v_club_name));\n'
    ],
    [
      E'    v_club_name := nullif(trim(row_data.data->>''winnerClubName''), '''');\n',
      E'    v_club_name := public.soccer_manager_canonical_club_name(nullif(trim(row_data.data->>''winnerClubName''), ''''));\n'
    ]
  ];
  i integer;
begin
  function_ddl := pg_get_functiondef('public.apply_soccer_manager_core_archive(text)'::regprocedure);
  for i in 1 .. array_length(patches, 1) loop
    if (length(function_ddl) - length(replace(function_ddl, patches[i][1], ''))) / length(patches[i][1]) <> 1 then
      raise exception 'apply_soccer_manager_core_archive anchor % was not found exactly once; refusing an unsafe migration', i;
    end if;
    function_ddl := replace(function_ddl, patches[i][1], patches[i][2]);
  end loop;
  execute function_ddl;
end;
$migration$;

revoke all on function public.apply_soccer_manager_core_archive(text) from public;
grant execute on function public.apply_soccer_manager_core_archive(text) to authenticated;
grant execute on function public.apply_soccer_manager_core_archive(text) to service_role;

-- 3. Put back the names saved by the 17 December sync.
do $repair$
declare
  short_names text[] := array['Cologne','Leverkusen','Bayern','Dortmund','Monchengladbach','Schalke','Hamburg',
    'H. Berlin','Bremen','Stuttgart','Wolfsburg','Augsburg','Hoffenheim','Frankfurt','Freiburg','Mainz','Leipzig',
    'Union Berlin','U. Berlin'];
  short_pattern text := '"(Cologne|Leverkusen|Bayern|Dortmund|Monchengladbach|Schalke|Hamburg|H\. Berlin|Bremen|Stuttgart|Wolfsburg|Augsburg|Hoffenheim|Frankfurt|Freiburg|Mainz|Leipzig|Union Berlin|U\. Berlin)"';
begin
  update public.soccer_manager_canonical_entities
    set data = public.soccer_manager_canonicalize_club_names(data)
  where data::text ~ short_pattern;

  -- Both snapshots, so a pending change still matches its (repaired) canonical baseline.
  update public.soccer_manager_sync_changes
    set before_data = public.soccer_manager_canonicalize_club_names(before_data),
        after_data = public.soccer_manager_canonicalize_club_names(after_data)
  where before_data::text ~ short_pattern or after_data::text ~ short_pattern;

  update public.soccer_manager_scheduled_fixtures
    set home_name = public.soccer_manager_canonical_club_name(home_name),
        away_name = public.soccer_manager_canonical_club_name(away_name)
  where home_name = any(short_names) or away_name = any(short_names);

  update public.soccer_manager_world_honours
    set club_name = public.soccer_manager_canonical_club_name(club_name)
  where club_name = any(short_names);

  update public.soccer_manager_market_listings
    set club_name = public.soccer_manager_canonical_club_name(club_name)
  where club_name = any(short_names);

  update public.soccer_manager_newsfeed
    set club_name = case when club_name = any(short_names) then public.soccer_manager_canonical_club_name(club_name) else club_name end,
        other_club_name = case when other_club_name = any(short_names) then public.soccer_manager_canonical_club_name(other_club_name) else other_club_name end
  where club_name = any(short_names) or other_club_name = any(short_names);

  -- club_name is part of the stints key: drop a short-name row whose twin already exists.
  delete from public.soccer_manager_manager_stints stint
  where stint.club_name = any(short_names)
    and exists (
      select 1 from public.soccer_manager_manager_stints twin
      where twin.game_world_id = stint.game_world_id
        and twin.sm_manager_id = stint.sm_manager_id
        and twin.started_at = stint.started_at
        and twin.club_name = public.soccer_manager_canonical_club_name(stint.club_name)
    );

  update public.soccer_manager_manager_stints
    set club_name = public.soccer_manager_canonical_club_name(club_name)
  where club_name = any(short_names);
end;
$repair$;
