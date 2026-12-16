-- Compliance checks see players who leave in part-exchange.
--
-- A Soccer Manager deal can include players offered in part-exchange ("£3.3M + M.ZEBIĆ +
-- S.RADELJIĆ"). Sync stores them in soccer_manager_transfers.player_offers, but
-- compliance_transfers() listed only each deal's headline player, so a required sale made as a
-- part-exchange stayed open, and a banned club giving players away in part-exchange was not
-- flagged. Each part-exchange player is now a deal of its own: from the buying club to the selling
-- club, on the same date, for no fee (it is not a cash sale), with its own id
-- (transfer id || ':px:' || player id).
--
-- enqueue_compliance_events() needs no change:
-- - Required sales: a part-exchange meets a "sell" requirement, and breaches a cash-sale one.
-- - Bans: a part-exchange out of, or into, a banned club is reported like any non-cash deal.
-- - Re-bids: a part-exchange back to the club is reported where re-bids are barred.

create or replace function public.compliance_transfers(p_world_id bigint)
returns table (
  transfer_id text, player_id text, player_name text, d date, status integer, status_label text,
  from_club_id text, from_club_name text, from_manager text, to_club_id text, to_club_name text, to_manager text, amount bigint
)
language sql
stable
security definer
set search_path = ''
as $$
  with deals as (
    select transfer.*,
      coalesce(transfer.source_transfer_id, transfer.source_data->>'transferId') as deal_id,
      case when parsed.d > transfer.first_seen_at::date + 1 then (parsed.d - interval '1 year')::date else parsed.d end as deal_date
    from public.soccer_manager_transfers transfer
    cross join lateral (
      select to_date(transfer.accepted_date || ' ' || extract(year from transfer.first_seen_at)::integer, 'Mon DD YYYY') as d
    ) parsed
    where transfer.game_world_id = p_world_id
      and transfer.status in (3, 9)
      and transfer.accepted_date ~ '^[A-Z][a-z]{2} [0-9]{1,2}$'
  )
  -- The headline player of each deal.
  select deals.deal_id, deals.source_data->>'playerId', deals.player_name, deals.deal_date,
    deals.status, deals.status_label,
    deals.from_source_club_id, deals.from_club_name, coalesce(deals.source_data->>'fromManagerId', '0'),
    deals.to_source_club_id, deals.to_club_name, coalesce(deals.source_data->>'toManagerId', '0'),
    deals.amount
  from deals
  union all
  -- Players the buying club gave in part-exchange: they go the other way, for no fee.
  select deals.deal_id || ':px:' || coalesce(offer->>'playerId', offer->>'name'),
    offer->>'playerId', coalesce(offer->>'name', 'a player'), deals.deal_date,
    deals.status, deals.status_label,
    deals.to_source_club_id, deals.to_club_name, coalesce(deals.source_data->>'toManagerId', '0'),
    deals.from_source_club_id, deals.from_club_name, coalesce(deals.source_data->>'fromManagerId', '0'),
    0::bigint
  from deals
  cross join lateral jsonb_array_elements(case when jsonb_typeof(deals.player_offers) = 'array' then deals.player_offers else '[]'::jsonb end) offer
  where coalesce(offer->>'playerId', offer->>'name') is not null;
$$;
