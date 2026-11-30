-- Public newsfeed extract for the weekly league round-up (archive.smtop100.blog
-- round-news function -> top100-archive scripts/round-brief.mjs).
--
-- Returns the in-game newsfeed items that every manager in the world can already
-- read in Soccer Manager: managers' own posts (item_type 10) and transfer-market
-- headlines (item_type 1), for at most the last 21 days. The raw table stays
-- admin-only; only these columns are exposed, and comments are not.
create or replace function public.public_round_newsfeed(p_world_slug text default 'top-100', p_since timestamptz default null)
returns table(posted_at timestamptz, kind text, manager_name text, club_name text, title text, message text,
              player_name text, rating integer, fee bigint, comment_count integer)
language sql
stable
security definer
set search_path to ''
as $function$
  select n.posted_at,
         case n.item_type when 10 then 'manager_post' else 'transfer' end,
         n.manager_name, n.club_name, n.title, n.message,
         n.player_name, n.rating, n.fee, n.comment_count
  from public.soccer_manager_newsfeed n
  join public.game_worlds w on w.id = n.game_world_id and w.slug = p_world_slug and w.is_active
  where n.item_type in (1, 10)
    and n.posted_at >= greatest(coalesce(p_since, now() - interval '8 days'), now() - interval '21 days')
  order by n.posted_at;
$function$;

revoke all on function public.public_round_newsfeed(text, timestamptz) from public;
grant execute on function public.public_round_newsfeed(text, timestamptz) to anon, authenticated;
