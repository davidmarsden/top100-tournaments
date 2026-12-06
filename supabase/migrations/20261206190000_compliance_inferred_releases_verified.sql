-- Inferred releases, tightened (follow-up to 20261206180000):
-- - A departure counts only if the player was in the club's squad after the requirement was set
--   (a squad snapshot at the club since then). player.updated_at also changes for ratings and
--   stats, so it did not show that the player left after the requirement.
-- - A release that meets one player of an either-or ruling releases the others, as a sale does,
--   and alternatives already released in the same scan are skipped.
--
-- Patched in place; the block from 20261206180000 must match exactly once.

do $patch$
declare
  v_ddl text;
  v_old constant text := $old$  -- Inferred releases: the player has left the club since the requirement was set, with no
  -- deal recorded from the club.
  for v_row in
    select obligation.*, player.updated_at as left_seen
    from public.compliance_obligations obligation
    join public.soccer_manager_players player
      on player.game_world_id = v_world_id and player.source_player_id = obligation.source_player_id
    where obligation.source_world_id = v_source_world and obligation.status = 'open'
      and player.current_source_club_id is distinct from obligation.source_club_id
      and player.updated_at > obligation.created_at
      and not exists (
        select 1 from public.compliance_transfers(v_world_id) deal
        where deal.player_id = obligation.source_player_id and deal.from_club_id = obligation.source_club_id
          and deal.d >= obligation.created_at::date - 1)
  loop
    if v_row.requirement = 'sell' then
      update public.compliance_obligations
      set status = 'met', resolved_at = now(),
          resolved_transfer = jsonb_build_object('released', true, 'date', v_row.left_seen::date,
            'note', 'Left the club with no sale recorded: released.')
      where id = v_row.id;
      v_count := v_count + public.raise_compliance_event(
        'obligation_met', 'info', v_row.source_club_id, v_row.club_name,
        'Required sale made: ' || coalesce(v_row.player_name, 'player') || ' (' || v_row.club_name || ')',
        coalesce(v_row.player_name, 'The player') || ' has left ' || v_row.club_name
          || ' with no sale recorded, so was released (seen ' || to_char(v_row.left_seen, 'FMDD Mon') || ').',
        jsonb_build_object('obligation_id', v_row.id, 'released', true),
        'obligation-met:' || v_row.id);
    else
      v_count := v_count + public.raise_compliance_event(
        'obligation_breached', 'warning', v_row.source_club_id, v_row.club_name,
        'Required cash sale: check ' || coalesce(v_row.player_name, 'player') || ' (' || v_row.club_name || ')',
        coalesce(v_row.player_name, 'The player') || ' has left ' || v_row.club_name
          || ' with no sale recorded (seen ' || to_char(v_row.left_seen, 'FMDD Mon') || '), so was probably released.'
          || ' The ruling required a cash sale to a club outside Top 100. The requirement stays open for the administrators.',
        jsonb_build_object('obligation_id', v_row.id, 'released', true),
        'obligation-release:' || v_row.id);
    end if;
  end loop;
$old$;
  v_new constant text := $new$  -- Inferred releases: the player was in the club's squad after the requirement was set (a
  -- squad snapshot there since then) and is no longer, with no deal recorded from the club.
  -- left_seen: the last time the player was seen at the club.
  for v_row in
    select obligation.*, at_club.last_seen as left_seen
    from public.compliance_obligations obligation
    join public.soccer_manager_players player
      on player.game_world_id = v_world_id and player.source_player_id = obligation.source_player_id
    cross join lateral (
      select max(snapshot.captured_at) as last_seen
      from public.soccer_manager_player_snapshots snapshot
      where snapshot.game_world_id = v_world_id and snapshot.player_id = player.id
        and snapshot.source_club_id = obligation.source_club_id and snapshot.captured_at >= obligation.created_at
    ) at_club
    where obligation.source_world_id = v_source_world and obligation.status = 'open'
      and at_club.last_seen is not null
      and player.current_source_club_id is distinct from obligation.source_club_id
      and not exists (
        select 1 from public.compliance_transfers(v_world_id) deal
        where deal.player_id = obligation.source_player_id and deal.from_club_id = obligation.source_club_id
          and deal.d >= obligation.created_at::date - 1)
    order by obligation.id
  loop
    -- An alternative released earlier in this scan is no longer open.
    if (select fresh.status from public.compliance_obligations fresh where fresh.id = v_row.id) <> 'open' then
      continue;
    end if;
    if v_row.requirement = 'sell' then
      -- Either-or ruling: this player leaving means the others no longer have to go.
      if v_row.choice_group is not null then
        update public.compliance_obligations
        set status = 'released', resolved_at = now(),
            resolved_transfer = jsonb_build_object('released_by', v_row.id, 'player', v_row.player_name, 'date', v_row.left_seen::date)
        where choice_group = v_row.choice_group and id <> v_row.id and status = 'open';
      end if;
      update public.compliance_obligations
      set status = 'met', resolved_at = now(),
          resolved_transfer = jsonb_build_object('released', true, 'date', v_row.left_seen::date,
            'note', 'Left the club with no sale recorded: released.')
      where id = v_row.id;
      v_count := v_count + public.raise_compliance_event(
        'obligation_met', 'info', v_row.source_club_id, v_row.club_name,
        'Required sale made: ' || coalesce(v_row.player_name, 'player') || ' (' || v_row.club_name || ')',
        coalesce(v_row.player_name, 'The player') || ' has left ' || v_row.club_name
          || ' with no sale recorded, so was released (last seen at the club ' || to_char(v_row.left_seen, 'FMDD Mon') || ').',
        jsonb_build_object('obligation_id', v_row.id, 'released', true),
        'obligation-met:' || v_row.id);
    else
      v_count := v_count + public.raise_compliance_event(
        'obligation_breached', 'warning', v_row.source_club_id, v_row.club_name,
        'Required cash sale: check ' || coalesce(v_row.player_name, 'player') || ' (' || v_row.club_name || ')',
        coalesce(v_row.player_name, 'The player') || ' has left ' || v_row.club_name
          || ' with no sale recorded (last seen at the club ' || to_char(v_row.left_seen, 'FMDD Mon') || '), so was probably released.'
          || ' The ruling required a cash sale to a club outside Top 100. The requirement stays open for the administrators.',
        jsonb_build_object('obligation_id', v_row.id, 'released', true),
        'obligation-release:' || v_row.id);
    end if;
  end loop;
$new$;
begin
  v_ddl := pg_get_functiondef('public.enqueue_compliance_events(text)'::regprocedure);
  if (length(v_ddl) - length(replace(v_ddl, v_old, ''))) / length(v_old) <> 1 then
    raise exception 'enqueue_compliance_events release block was not found exactly once; refusing an unsafe migration';
  end if;
  execute replace(v_ddl, v_old, v_new);
end;
$patch$;

revoke all on function public.enqueue_compliance_events(text) from public, anon, authenticated;
grant execute on function public.enqueue_compliance_events(text) to service_role;
