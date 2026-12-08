-- =====================================================================
-- Convidados fora do ranking + RPC leve para os períodos do seletor.
--
-- 1) Jogador convidado (players.is_guest) continua contando partidas e
--    entrando no total de partidas do período (denominador da presença
--    dos demais), mas NUNCA é elegível ao ranking: meets_min_attendance
--    sai sempre false para ele e a numeração (row_number) dos jogadores
--    frequentes não considera convidados. Vale para:
--      - stats_players (tela de Estatísticas, Destaques, perfil);
--      - my_ranking_positions (posição em /comecar);
--      - v_player_monthly_stats (Campeão/Lanterna do mês).
--    O front esconde as linhas com is_guest = true do ranking individual
--    só a partir do boolean pronto — nenhum cálculo no cliente.
--
-- 2) stats_months(p_group_id): meses (dia 01, fuso do grupo) que tiveram
--    partida. Antes o seletor lia v_player_monthly_stats inteira (agrega
--    jogador x mês) só para extrair os meses distintos.
-- =====================================================================

-- ---------------------------------------------------------------------
-- 1.1 — stats_players
-- ---------------------------------------------------------------------
create or replace function public.stats_players(
  p_group_id uuid,
  p_from timestamptz default null,
  p_to timestamptz default null,
  p_session_id uuid default null,
  p_player_id uuid default null,
  p_min_attendance_percent numeric default 0
)
returns table (
  "position" bigint,
  player_id uuid,
  display_name text,
  avatar_url text,
  sort_order integer,
  active boolean,
  is_guest boolean,
  games bigint,
  wins bigint,
  losses bigint,
  win_rate numeric,
  total_group_matches bigint,
  attendance_percent numeric,
  meets_min_attendance boolean
)
language sql
stable
security invoker
set search_path = public, pg_temp
as $$
  with scoped as (
    select vp.*
    from public.v_match_participants vp
    where vp.group_id = p_group_id
      and (p_from is null or vp.played_at >= p_from)
      and (p_to is null or vp.played_at < p_to)
      and (p_session_id is null or vp.session_id = p_session_id)
      and (
        p_player_id is null
        or exists (
          select 1 from public.v_match_participants f
          where f.match_id = vp.match_id and f.player_id = p_player_id
        )
      )
  ),
  total as (
    select count(distinct s.match_id)::bigint as total_matches from scoped s
  ),
  agg as (
    select
      s.player_id,
      count(*)::bigint as games,
      count(*) filter (where s.won)::bigint as wins,
      count(*) filter (where not s.won)::bigint as losses
    from scoped s
    group by s.player_id
  ),
  enriched as (
    select
      a.player_id,
      p.display_name,
      p.avatar_url,
      p.sort_order,
      p.active,
      p.is_guest,
      a.games,
      a.wins,
      a.losses,
      (a.wins::numeric / a.games) as win_rate,
      t.total_matches as total_group_matches,
      case
        when t.total_matches > 0 then (a.games::numeric / t.total_matches) * 100
        else 0
      end as attendance_percent,
      (
        not p.is_guest
        and t.total_matches > 0
        and (a.games::numeric / t.total_matches) * 100
          >= greatest(coalesce(p_min_attendance_percent, 0), 0)
      ) as meets_min_attendance
    from agg a
    join public.players p on p.id = a.player_id
    cross join total t
  )
  select
    row_number() over (
      partition by e.is_guest, e.meets_min_attendance
      order by e.win_rate desc, e.games desc, e.wins desc, e.display_name asc
    ) as "position",
    e.player_id,
    e.display_name,
    e.avatar_url,
    e.sort_order,
    e.active,
    e.is_guest,
    e.games,
    e.wins,
    e.losses,
    e.win_rate,
    e.total_group_matches,
    e.attendance_percent,
    e.meets_min_attendance
  from enriched e
  order by
    e.is_guest asc,
    e.meets_min_attendance desc,
    e.win_rate desc,
    e.games desc,
    e.wins desc,
    e.display_name asc;
$$;

-- ---------------------------------------------------------------------
-- 1.2 — my_ranking_positions
-- ---------------------------------------------------------------------
create or replace function public.my_ranking_positions()
returns table (
  group_id uuid,
  player_id uuid,
  "position" bigint,
  meets_min_attendance boolean,
  win_rate numeric
)
language sql
stable
security invoker
set search_path = public, pg_temp
as $$
  with my_players as (
    select p.id as player_id, p.group_id
    from public.players p
    where p.linked_user_id = (select auth.uid())
  ),
  scoped as (
    select vp.*
    from public.v_match_participants vp
    where vp.group_id in (select mp.group_id from my_players mp)
  ),
  total as (
    select s.group_id, count(distinct s.match_id)::bigint as total_matches
    from scoped s
    group by s.group_id
  ),
  agg as (
    select
      s.group_id,
      s.player_id,
      count(*)::bigint as games,
      count(*) filter (where s.won)::bigint as wins
    from scoped s
    group by s.group_id, s.player_id
  ),
  enriched as (
    select
      a.group_id,
      a.player_id,
      p.display_name,
      p.is_guest,
      a.games,
      a.wins,
      (a.wins::numeric / a.games) as win_rate,
      case
        when t.total_matches > 0 then (a.games::numeric / t.total_matches) * 100
        else 0
      end as attendance_percent,
      g.min_attendance_percent
    from agg a
    join public.players p on p.id = a.player_id
    join public.groups g on g.id = a.group_id
    join total t on t.group_id = a.group_id
  ),
  flagged as (
    select
      e.*,
      (
        not e.is_guest
        and e.attendance_percent >= greatest(coalesce(e.min_attendance_percent, 0), 0)
      ) as meets_min_attendance
    from enriched e
  ),
  ranked as (
    select
      f.group_id,
      f.player_id,
      f.win_rate,
      f.meets_min_attendance,
      row_number() over (
        partition by f.group_id, f.is_guest, f.meets_min_attendance
        order by f.win_rate desc, f.games desc, f.wins desc, f.display_name asc
      ) as "position"
    from flagged f
  )
  select r.group_id, r.player_id, r."position", r.meets_min_attendance, r.win_rate
  from ranked r
  join my_players mp on mp.group_id = r.group_id and mp.player_id = r.player_id;
$$;

-- ---------------------------------------------------------------------
-- 1.3 — v_player_monthly_stats (mesmas colunas; só a elegibilidade muda)
-- ---------------------------------------------------------------------
create or replace view public.v_player_monthly_stats
with (security_invoker = true) as
with player_month as (
  select
    vp.group_id,
    vp.player_id,
    (date_trunc('month', vp.played_at at time zone g.timezone))::date as month_start,
    g.timezone,
    count(*)::bigint as games,
    count(*) filter (where vp.won)::bigint as wins,
    count(*) filter (where not vp.won)::bigint as losses
  from public.v_match_participants vp
  join public.groups g on g.id = vp.group_id
  group by vp.group_id, vp.player_id, (date_trunc('month', vp.played_at at time zone g.timezone))::date, g.timezone
),
month_totals as (
  select
    vp.group_id,
    (date_trunc('month', vp.played_at at time zone g.timezone))::date as month_start,
    count(distinct vp.match_id)::bigint as total_matches
  from public.v_match_participants vp
  join public.groups g on g.id = vp.group_id
  group by vp.group_id, (date_trunc('month', vp.played_at at time zone g.timezone))::date
)
select
  pm.group_id,
  pm.player_id,
  p.display_name,
  p.nickname,
  p.avatar_url,
  pm.month_start,
  pm.games,
  pm.wins,
  pm.losses,
  (pm.wins::numeric / pm.games) as win_rate,
  mt.total_matches as total_month_matches,
  case
    when mt.total_matches > 0 then (pm.games::numeric / mt.total_matches) * 100
    else 0
  end as attendance_percent,
  (
    not p.is_guest
    and mt.total_matches > 0
    and (pm.games::numeric / mt.total_matches) * 100
      >= greatest(coalesce(g.min_attendance_percent, 0), 0)
  ) as meets_min_attendance
from player_month pm
join month_totals mt on mt.group_id = pm.group_id and mt.month_start = pm.month_start
join public.groups g on g.id = pm.group_id
join public.players p on p.id = pm.player_id
order by pm.month_start desc, win_rate desc, pm.games desc, pm.wins desc, p.display_name asc;

-- ---------------------------------------------------------------------
-- 2 — stats_months
-- ---------------------------------------------------------------------
create or replace function public.stats_months(p_group_id uuid)
returns table (month_start date)
language sql
stable
security invoker
set search_path = public, pg_temp
as $$
  select distinct (date_trunc('month', m.played_at at time zone g.timezone))::date as month_start
  from public.v_valid_matches m
  join public.groups g on g.id = m.group_id
  where m.group_id = p_group_id
  order by 1 desc;
$$;

revoke execute on function public.stats_months(uuid) from public;
grant execute on function public.stats_months(uuid) to authenticated;
