-- Departures with no sale recorded: neutral wording. Releases are very rare; a player usually
-- leaves a squad with no sale because they retired or a loan ended. The required-sale step from
-- 20261206180000/20261206190000 now says "left with no sale recorded (released, retired or a
-- loan ended)" instead of calling it a release. Behaviour is unchanged. The record keeps
-- released: true as the marker for this case.
--
-- Patched in place; each phrase must match exactly once.

do $$
declare
  v_ddl text;
  v_pairs constant text[][] := array[
    array['''Left the club with no sale recorded: released.''',
          '''Left the club with no sale recorded (released, retired or a loan ended).'''],
    array[''' with no sale recorded, so was released (last seen at the club ''',
          ''' with no sale recorded: released, retired or a loan ended (last seen at the club '''],
    array['''), so was probably released.''',
          '''), so it was not a cash sale: released, retired or a loan ended.''']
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
