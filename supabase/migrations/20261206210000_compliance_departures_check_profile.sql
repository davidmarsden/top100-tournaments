-- Departures with no sale recorded: point the administrators to the player's Soccer Manager
-- profile, which shows whether they were released (no club, no wages, no contract), retired or
-- went back from a loan. Sync stops following a player once he leaves a Top 100 squad, so it
-- can't tell these apart. Wording only; patched in place, each phrase must match exactly once.

do $$
declare
  v_ddl text;
  v_pairs constant text[][] := array[
    array['''Left the club with no sale recorded (released, retired or a loan ended).''',
          '''Left the club with no sale recorded (released, retired or a loan ended): check the player''''s Soccer Manager profile.'''],
    array['released, retired or a loan ended (last seen at the club ''',
          'released, retired or a loan ended; check their Soccer Manager profile to see which (last seen at the club '''],
    array['''), so it was not a cash sale: released, retired or a loan ended.''',
          '''), so it was not a cash sale: released, retired or a loan ended. Check their Soccer Manager profile to see which.''']
  ];
  i integer;
begin
  v_ddl := pg_get_functiondef('public.enqueue_compliance_events(text)'::regprocedure);
  for i in 1 .. array_length(v_pairs, 1) loop
    if (length(v_ddl) - length(replace(v_ddl, v_pairs[i][1], ''))) / length(v_pairs[i][1]) <> 1 then
      raise exception 'enqueue_compliance_events phrase % was not found exactly once; refusing an unsafe migration', i;
    end if;
    v_ddl := replace(v_ddl, v_pairs[i][1], v_pairs[i][2]);
  end loop;
  execute v_ddl;
end;
$$;

revoke all on function public.enqueue_compliance_events(text) from public, anon, authenticated;
grant execute on function public.enqueue_compliance_events(text) to service_role;
