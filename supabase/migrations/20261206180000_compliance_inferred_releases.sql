-- Required sales met by releasing the player.
--
-- A release never appears in Soccer Manager's transfer lists, so it can only be inferred: the
-- player has left the club's squad (soccer_manager_players, same game world) since the
-- requirement was set, with no deal recorded from the club. enqueue_compliance_events() now
-- handles these after the sales step:
-- - a "sell" requirement (any sale allowed) is met, recorded as a release;
-- - a cash-sale requirement stays open for the administrators, with a warning that the player
--   left without a recorded sale, so it was probably released rather than sold for cash.
-- Releases are allowed during a transfer ban (rulebook 4.1), so they are never a ban breach.
--
-- Patched in place; the anchor must match exactly once.

do $$
declare
  v_ddl text;
  v_anchor constant text := E'  for v_row in\n    select obligation.*, deal.transfer_id, deal.d, deal.from_club_name';
  v_patch constant text := E'  -- Inferred releases: the player has left the club since the requirement was set, with no\n'
    || E'  -- deal recorded from the club.\n'
    || E'  for v_row in\n'
    || E'    select obligation.*, player.updated_at as left_seen\n'
    || E'    from public.compliance_obligations obligation\n'
    || E'    join public.soccer_manager_players player\n'
    || E'      on player.game_world_id = v_world_id and player.source_player_id = obligation.source_player_id\n'
    || E'    where obligation.source_world_id = v_source_world and obligation.status = ''open''\n'
    || E'      and player.current_source_club_id is distinct from obligation.source_club_id\n'
    || E'      and player.updated_at > obligation.created_at\n'
    || E'      and not exists (\n'
    || E'        select 1 from public.compliance_transfers(v_world_id) deal\n'
    || E'        where deal.player_id = obligation.source_player_id and deal.from_club_id = obligation.source_club_id\n'
    || E'          and deal.d >= obligation.created_at::date - 1)\n'
    || E'  loop\n'
    || E'    if v_row.requirement = ''sell'' then\n'
    || E'      update public.compliance_obligations\n'
    || E'      set status = ''met'', resolved_at = now(),\n'
    || E'          resolved_transfer = jsonb_build_object(''released'', true, ''date'', v_row.left_seen::date,\n'
    || E'            ''note'', ''Left the club with no sale recorded: released.'')\n'
    || E'      where id = v_row.id;\n'
    || E'      v_count := v_count + public.raise_compliance_event(\n'
    || E'        ''obligation_met'', ''info'', v_row.source_club_id, v_row.club_name,\n'
    || E'        ''Required sale made: '' || coalesce(v_row.player_name, ''player'') || '' ('' || v_row.club_name || '')'',\n'
    || E'        coalesce(v_row.player_name, ''The player'') || '' has left '' || v_row.club_name\n'
    || E'          || '' with no sale recorded, so was released (seen '' || to_char(v_row.left_seen, ''FMDD Mon'') || '').'',\n'
    || E'        jsonb_build_object(''obligation_id'', v_row.id, ''released'', true),\n'
    || E'        ''obligation-met:'' || v_row.id);\n'
    || E'    else\n'
    || E'      v_count := v_count + public.raise_compliance_event(\n'
    || E'        ''obligation_breached'', ''warning'', v_row.source_club_id, v_row.club_name,\n'
    || E'        ''Required cash sale: check '' || coalesce(v_row.player_name, ''player'') || '' ('' || v_row.club_name || '')'',\n'
    || E'        coalesce(v_row.player_name, ''The player'') || '' has left '' || v_row.club_name\n'
    || E'          || '' with no sale recorded (seen '' || to_char(v_row.left_seen, ''FMDD Mon'') || ''), so was probably released.''\n'
    || E'          || '' The ruling required a cash sale to a club outside Top 100. The requirement stays open for the administrators.'',\n'
    || E'        jsonb_build_object(''obligation_id'', v_row.id, ''released'', true),\n'
    || E'        ''obligation-release:'' || v_row.id);\n'
    || E'    end if;\n'
    || E'  end loop;\n\n'
    || v_anchor;
begin
  v_ddl := pg_get_functiondef('public.enqueue_compliance_events(text)'::regprocedure);
  if (length(v_ddl) - length(replace(v_ddl, v_anchor, ''))) / length(v_anchor) <> 1 then
    raise exception 'enqueue_compliance_events anchor was not found exactly once; refusing an unsafe migration';
  end if;
  execute replace(v_ddl, v_anchor, v_patch);
end;
$$;

revoke all on function public.enqueue_compliance_events(text) from public, anon, authenticated;
grant execute on function public.enqueue_compliance_events(text) to service_role;
