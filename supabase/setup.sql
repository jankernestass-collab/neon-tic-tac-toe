-- =====================================================================
--  BATTLESHIPS — accounts + coins (step 1)
--  Paste ALL of this into Supabase → SQL Editor → New query → Run.
--  Safe to run again later (it only adds what is missing / updates functions).
-- =====================================================================

-- ---------- player profiles ----------
create table if not exists public.profiles (
  id         uuid primary key references auth.users(id) on delete cascade,
  name       text not null default 'Captain',
  coins      integer not null default 0 check (coins >= 0),
  wins       integer not null default 0,
  losses     integer not null default 0,
  created_at timestamptz not null default now()
);
alter table public.profiles enable row level security;
drop policy if exists "read own profile" on public.profiles;
create policy "read own profile" on public.profiles
  for select to authenticated using (id = (select auth.uid()));
-- no insert/update policies: players can't edit their own coins, only the functions below can

-- ---------- one row per player per multiplayer match ----------
create table if not exists public.match_players (
  match_id   text not null,
  player     uuid not null references auth.users(id) on delete cascade,
  opponent   uuid not null,
  started_at timestamptz not null default now(),
  result     text check (result in ('win', 'loss')),
  opp_left   boolean not null default false,
  reward     integer,              -- null = not settled yet
  primary key (match_id, player)
);
alter table public.match_players enable row level security;
-- no policies at all: only the functions below touch this table

-- ---------- rules ----------
create or replace function public.bs_rules() returns json language sql immutable as $$
  select json_build_object('win', 30, 'loss', 10, 'min_seconds', 90)
$$;

create or replace function public.bs_clean_name(n text) returns text language sql immutable as $$
  select coalesce(nullif(left(btrim(regexp_replace(regexp_replace(coalesce(n, ''), '[<>&"''`]', '', 'g'), '\s+', ' ', 'g')), 14), ''), 'Captain')
$$;

-- ---------- my profile (creates it the first time; optionally sets my name) ----------
create or replace function public.my_profile(p_name text default null)
returns json language plpgsql security definer set search_path = public as $$
declare me uuid := auth.uid(); r public.profiles;
begin
  if me is null then raise exception 'not signed in'; end if;
  insert into profiles (id, name) values (me, bs_clean_name(p_name)) on conflict (id) do nothing;
  if p_name is not null and btrim(p_name) <> '' then
    update profiles set name = bs_clean_name(p_name) where id = me;
  end if;
  select * into r from profiles where id = me;
  return json_build_object('name', r.name, 'coins', r.coins, 'wins', r.wins, 'losses', r.losses);
end $$;

-- ---------- a multiplayer battle started ----------
create or replace function public.start_match(p_match text, p_opponent uuid)
returns void language plpgsql security definer set search_path = public as $$
declare me uuid := auth.uid();
begin
  if me is null then raise exception 'not signed in'; end if;
  if p_opponent is null or p_opponent = me or p_match is null or length(p_match) not between 8 and 40 then
    raise exception 'bad match';
  end if;
  insert into profiles (id) values (me) on conflict (id) do nothing;
  insert into match_players (match_id, player, opponent) values (p_match, me, p_opponent)
    on conflict (match_id, player) do nothing;
end $$;

-- internal: pay one player
create or replace function public.bs_pay(p uuid, amount integer, won boolean, counts boolean)
returns void language plpgsql security definer set search_path = public as $$
begin
  insert into profiles (id) values (p) on conflict (id) do nothing;
  update profiles set
    coins  = coins + amount,
    wins   = wins   + case when counts and won     then 1 else 0 end,
    losses = losses + case when counts and not won then 1 else 0 end
  where id = p;
end $$;

-- ---------- a multiplayer battle ended (safe to call again: it just reports the result) ----------
-- Rules:
--   * a LOSS report settles the match at once: loser +10, the other player +30
--   * a WIN report waits for the opponent's loss report
--     (or settles alone when the opponent quit mid-game: winner +30, quitter 0)
--   * both players claim a win -> nobody gets coins
--   * battles shorter than 90 seconds pay nothing
create or replace function public.finish_match(p_match text, p_won boolean, p_opp_left boolean default false)
returns json language plpgsql security definer set search_path = public as $$
declare
  me uuid := auth.uid();
  mine match_players; theirs match_players;
  r json := bs_rules();
  win_c int := (r->>'win')::int; loss_c int := (r->>'loss')::int;
  too_short boolean; my_win boolean; pay_me int; pay_them int;
begin
  if me is null then raise exception 'not signed in'; end if;
  select * into mine from match_players where match_id = p_match and player = me for update;
  if not found then return json_build_object('status', 'unknown'); end if;

  if mine.reward is null then
    if mine.result is null then
      update match_players set result = case when p_won then 'win' else 'loss' end, opp_left = coalesce(p_opp_left, false)
        where match_id = p_match and player = me
        returning * into mine;
    end if;

    select * into theirs from match_players where match_id = p_match and player = mine.opponent for update;
    if not found or theirs.opponent <> me then
      return json_build_object('status', 'pending');
    end if;

    if theirs.reward is not null then
      -- they were already paid alone (I quit) -> nothing for me
      update match_players set reward = 0 where match_id = p_match and player = me returning * into mine;
    else
      too_short := now() - least(mine.started_at, theirs.started_at) < make_interval(secs => (r->>'min_seconds')::int);
      if mine.result = 'loss' or theirs.result = 'loss' then
        if mine.result = 'loss' and theirs.result = 'loss' then
          -- both say they lost: odd, pay nobody
          update match_players set reward = 0 where match_id = p_match and player in (me, theirs.player);
        else
          my_win   := mine.result is distinct from 'loss';     -- one side admitted the loss; if it wasn't me, I won
          pay_me   := case when too_short then 0 when my_win then win_c else loss_c end;
          pay_them := case when too_short then 0 when my_win then loss_c else win_c end;
          update match_players set reward = pay_me   where match_id = p_match and player = me;
          update match_players set reward = pay_them where match_id = p_match and player = theirs.player;
          perform bs_pay(me, pay_me, my_win, not too_short);
          perform bs_pay(theirs.player, pay_them, not my_win, not too_short);
        end if;
      elsif mine.result = 'win' and theirs.result = 'win' then
        update match_players set reward = 0 where match_id = p_match and player in (me, theirs.player);
      elsif mine.result = 'win' and mine.opp_left and theirs.result is null then
        pay_me := case when too_short then 0 else win_c end;
        update match_players set reward = pay_me where match_id = p_match and player = me;
        update match_players set reward = 0      where match_id = p_match and player = theirs.player;
        perform bs_pay(me, pay_me, true, not too_short);
        perform bs_pay(theirs.player, 0, false, not too_short);
      else
        return json_build_object('status', 'pending');
      end if;
      select * into mine from match_players where match_id = p_match and player = me;
    end if;
  end if;

  return json_build_object('status', 'done', 'reward', mine.reward,
                           'coins', (select coins from profiles where id = me));
end $$;

-- ---------- who may call what ----------
revoke all on function public.bs_pay(uuid, integer, boolean, boolean) from public, anon, authenticated;
revoke all on function public.my_profile(text)                   from public, anon;
revoke all on function public.start_match(text, uuid)            from public, anon;
revoke all on function public.finish_match(text, boolean, boolean) from public, anon;
grant execute on function public.my_profile(text)                    to authenticated;
grant execute on function public.start_match(text, uuid)             to authenticated;
grant execute on function public.finish_match(text, boolean, boolean) to authenticated;
-- =====================================================================
--  BATTLESHIPS — shop (step 2). Safe to run again.
--  Prices live here on the server, so nobody can buy things cheaper by editing the game.
-- =====================================================================

alter table public.profiles add column if not exists equipped jsonb not null default '{}'::jsonb;

create table if not exists public.owned_items (
  player    uuid not null references auth.users(id) on delete cascade,
  item      text not null,
  bought_at timestamptz not null default now(),
  primary key (player, item)
);
alter table public.owned_items enable row level security;
-- no policies: only the functions below touch this table

-- price list (free starter items are not listed: everyone owns them)
create or replace function public.bs_items() returns jsonb language sql immutable as $$
  select '{
    "board.toxic": 150, "board.glacier": 150, "board.midnight": 250, "board.royal": 300, "board.lava": 400, "board.gold": 800,
    "sea.tropical": 120, "sea.arctic": 150, "sea.night": 200, "sea.sunset": 300, "sea.abyss": 400,
    "ship.navy": 100, "ship.desert": 150, "ship.arctic": 150, "ship.crimson": 250, "ship.stealth": 350, "ship.neon": 500, "ship.gold": 1000
  }'::jsonb
$$;
create or replace function public.bs_free_item(p text) returns boolean language sql immutable as $$
  select p in ('board.classic', 'sea.classic', 'ship.steel')
$$;

create or replace function public.bs_profile_json(me uuid) returns json
language plpgsql security definer set search_path = public as $$
declare r public.profiles;
begin
  select * into r from profiles where id = me;
  return json_build_object('name', r.name, 'coins', r.coins, 'wins', r.wins, 'losses', r.losses,
    'equipped', r.equipped,
    'owned', coalesce((select json_agg(item order by item) from owned_items where player = me), '[]'::json));
end $$;

create or replace function public.my_profile(p_name text default null)
returns json language plpgsql security definer set search_path = public as $$
declare me uuid := auth.uid();
begin
  if me is null then raise exception 'not signed in'; end if;
  insert into profiles (id, name) values (me, bs_clean_name(p_name)) on conflict (id) do nothing;
  if p_name is not null and btrim(p_name) <> '' then
    update profiles set name = bs_clean_name(p_name) where id = me;
  end if;
  return bs_profile_json(me);
end $$;

create or replace function public.buy_item(p_item text)
returns json language plpgsql security definer set search_path = public as $$
declare me uuid := auth.uid(); price int; have int;
begin
  if me is null then raise exception 'not signed in'; end if;
  price := (bs_items() ->> p_item)::int;
  if price is null then raise exception 'unknown item'; end if;
  insert into profiles (id) values (me) on conflict (id) do nothing;
  select coins into have from profiles where id = me for update;
  if exists (select 1 from owned_items where player = me and item = p_item) then return bs_profile_json(me); end if;
  if have < price then raise exception 'not enough coins'; end if;
  update profiles set coins = coins - price where id = me;
  insert into owned_items (player, item) values (me, p_item);
  return bs_profile_json(me);
end $$;

create or replace function public.equip_item(p_item text)
returns json language plpgsql security definer set search_path = public as $$
declare me uuid := auth.uid(); slot text := split_part(coalesce(p_item, ''), '.', 1);
begin
  if me is null then raise exception 'not signed in'; end if;
  if slot not in ('board', 'sea', 'ship') then raise exception 'unknown item'; end if;
  if not bs_free_item(p_item) and not exists (select 1 from owned_items where player = me and item = p_item) then
    raise exception 'not owned';
  end if;
  insert into profiles (id) values (me) on conflict (id) do nothing;
  update profiles set equipped = equipped || jsonb_build_object(slot, p_item) where id = me;
  return bs_profile_json(me);
end $$;

revoke all on function public.bs_profile_json(uuid) from public, anon, authenticated;
revoke all on function public.my_profile(text)      from public, anon;
revoke all on function public.buy_item(text)        from public, anon;
revoke all on function public.equip_item(text)      from public, anon;
grant execute on function public.my_profile(text)   to authenticated;
grant execute on function public.buy_item(text)     to authenticated;
grant execute on function public.equip_item(text)   to authenticated;

-- =====================================================================
--  BATTLESHIPS — quick match (step 3). Safe to run again.
--  Players who press QUICK MATCH wait in this queue; the next one to search is paired with the longest-waiting one.
-- =====================================================================
create table if not exists public.mm_queue (
  player       uuid primary key references auth.users(id) on delete cascade,
  name         text not null default 'Captain',
  joined_at    timestamptz not null default now(),
  last_seen    timestamptz not null default now(),
  room         text,          -- set when someone picked you: join this room
  partner_name text
);
alter table public.mm_queue enable row level security;
-- no policies: only the functions below touch it

-- search (call every ~1.5 s while searching). Returns {status: wait|host|join, room, opp, searching}
create or replace function public.mm_search(p_name text default null)
returns json language plpgsql security definer set search_path = public as $$
declare me uuid := auth.uid(); mine mm_queue; other mm_queue; code text;
begin
  if me is null then raise exception 'not signed in'; end if;
  delete from mm_queue where last_seen < now() - interval '60 seconds';
  insert into mm_queue (player, name) values (me, bs_clean_name(p_name))
    on conflict (player) do update set last_seen = now();
  select * into mine from mm_queue where player = me for update;
  if mine.room is not null then                         -- someone already picked me: I join their room
    delete from mm_queue where player = me;
    return json_build_object('status', 'join', 'room', mine.room, 'opp', mine.partner_name);
  end if;
  select * into other from mm_queue
    where player <> me and room is null and last_seen > now() - interval '6 seconds'
    order by joined_at limit 1 for update skip locked;
  if found then                                         -- I found someone: I host, they join
    select string_agg(substr('ABCDEFGHJKLMNPQRSTUVWXYZ23456789', 1 + floor(random() * 32)::int, 1), '') into code from generate_series(1, 5);
    update mm_queue set room = code, partner_name = mine.name where player = other.player;
    delete from mm_queue where player = me;
    return json_build_object('status', 'host', 'room', code, 'opp', other.name);
  end if;
  return json_build_object('status', 'wait',
    'searching', (select count(*) from mm_queue where room is null and last_seen > now() - interval '6 seconds'));
end $$;

create or replace function public.mm_cancel()
returns void language plpgsql security definer set search_path = public as $$
begin
  delete from mm_queue where player = auth.uid();
end $$;

revoke all on function public.mm_search(text) from public, anon;
revoke all on function public.mm_cancel()     from public, anon;
grant execute on function public.mm_search(text) to authenticated;
grant execute on function public.mm_cancel()     to authenticated;

-- =====================================================================
--  BATTLESHIPS — ranked (step 4). Safe to run again.
--  Ranks are one number, rank_points (RP):
--    Iron..Mastership: 7 tiers × 3 divisions × 100 SP  -> RP 0..2099   (tier = RP/300, division = RP%300/100 + 1, SP = RP%100)
--    Captain: RP 2100..2599 (SP = RP-2100, 500 SP to go)     Admiral: RP 2600+ (SP keeps counting)
--  Win +25 SP, loss −20 SP. You can drop a division but never below the start of your tier.
-- =====================================================================
alter table public.profiles add column if not exists rank_points   integer not null default 0;
alter table public.profiles add column if not exists ranked_wins   integer not null default 0;
alter table public.profiles add column if not exists ranked_losses integer not null default 0;
alter table public.match_players add column if not exists ranked    boolean not null default false;
alter table public.match_players add column if not exists sp_change integer;
alter table public.match_players add column if not exists rank_after integer;
alter table public.mm_queue add column if not exists ranked   boolean not null default false;
alter table public.mm_queue add column if not exists any_mode boolean not null default false;
alter table public.mm_queue add column if not exists rp       integer not null default 0;
alter table public.mm_queue add column if not exists match_ranked boolean;

create or replace function public.bs_rank_floor(rp integer) returns integer language sql immutable as $$
  select case when rp >= 2600 then 2600 when rp >= 2100 then 2100 else (greatest(rp, 0) / 300) * 300 end
$$;

-- change a player's rank after a ranked game; returns the SP change
create or replace function public.bs_rank_apply(p uuid, won boolean)
returns integer language plpgsql security definer set search_path = public as $$
declare before integer; after integer;
begin
  select rank_points into before from profiles where id = p for update;
  if before is null then return 0; end if;
  after := case when won then before + 25 else greatest(bs_rank_floor(before), before - 20) end;
  update profiles set rank_points = after,
    ranked_wins = ranked_wins + case when won then 1 else 0 end,
    ranked_losses = ranked_losses + case when won then 0 else 1 end
  where id = p;
  return after - before;
end $$;

create or replace function public.bs_profile_json(me uuid) returns json
language plpgsql security definer set search_path = public as $$
declare r public.profiles;
begin
  select * into r from profiles where id = me;
  return json_build_object('name', r.name, 'coins', r.coins, 'wins', r.wins, 'losses', r.losses,
    'equipped', r.equipped,
    'owned', coalesce((select json_agg(item order by item) from owned_items where player = me), '[]'::json),
    'rank_points', r.rank_points, 'ranked_wins', r.ranked_wins, 'ranked_losses', r.ranked_losses);
end $$;

-- start_match now says whether the game is ranked (both players must say so)
drop function if exists public.start_match(text, uuid);
create or replace function public.start_match(p_match text, p_opponent uuid, p_ranked boolean default false)
returns void language plpgsql security definer set search_path = public as $$
declare me uuid := auth.uid();
begin
  if me is null then raise exception 'not signed in'; end if;
  if p_opponent is null or p_opponent = me or p_match is null or length(p_match) not between 8 and 40 then
    raise exception 'bad match';
  end if;
  insert into profiles (id) values (me) on conflict (id) do nothing;
  insert into match_players (match_id, player, opponent, ranked) values (p_match, me, p_opponent, coalesce(p_ranked, false))
    on conflict (match_id, player) do nothing;
end $$;

-- pay one side of a settled match: coins (+ ranked SP when both players played it as ranked)
create or replace function public.bs_settle(m text, p uuid, coins_won integer, won boolean, counts boolean, ranked boolean)
returns void language plpgsql security definer set search_path = public as $$
declare d integer := null;
begin
  perform bs_pay(p, coins_won, won, counts);
  if ranked and counts then d := bs_rank_apply(p, won); end if;
  update match_players set reward = coins_won, sp_change = d, rank_after = (select rank_points from profiles where id = p)
    where match_id = m and player = p;
end $$;

create or replace function public.finish_match(p_match text, p_won boolean, p_opp_left boolean default false)
returns json language plpgsql security definer set search_path = public as $$
declare
  me uuid := auth.uid();
  mine match_players; theirs match_players;
  r json := bs_rules();
  win_c int := (r->>'win')::int; loss_c int := (r->>'loss')::int;
  too_short boolean; my_win boolean; both_ranked boolean;
begin
  if me is null then raise exception 'not signed in'; end if;
  select * into mine from match_players where match_id = p_match and player = me for update;
  if not found then return json_build_object('status', 'unknown'); end if;

  if mine.reward is null then
    if mine.result is null then
      update match_players set result = case when p_won then 'win' else 'loss' end, opp_left = coalesce(p_opp_left, false)
        where match_id = p_match and player = me
        returning * into mine;
    end if;
    select * into theirs from match_players where match_id = p_match and player = mine.opponent for update;
    if not found or theirs.opponent <> me then return json_build_object('status', 'pending'); end if;

    if theirs.reward is not null then
      update match_players set reward = 0 where match_id = p_match and player = me;      -- they were paid alone (I quit)
    else
      too_short := now() - least(mine.started_at, theirs.started_at) < make_interval(secs => (r->>'min_seconds')::int);
      both_ranked := mine.ranked and theirs.ranked;
      if mine.result = 'loss' or theirs.result = 'loss' then
        if mine.result = 'loss' and theirs.result = 'loss' then
          update match_players set reward = 0 where match_id = p_match and player in (me, theirs.player);
        else
          my_win := mine.result is distinct from 'loss';
          perform bs_settle(p_match, me, case when too_short then 0 when my_win then win_c else loss_c end, my_win, not too_short, both_ranked);
          perform bs_settle(p_match, theirs.player, case when too_short then 0 when my_win then loss_c else win_c end, not my_win, not too_short, both_ranked);
        end if;
      elsif mine.result = 'win' and theirs.result = 'win' then
        update match_players set reward = 0 where match_id = p_match and player in (me, theirs.player);
      elsif mine.result = 'win' and mine.opp_left and theirs.result is null then
        perform bs_settle(p_match, me, case when too_short then 0 else win_c end, true, not too_short, both_ranked);
        -- the quitter gets no coins, and in ranked loses SP like a normal loss
        perform bs_settle(p_match, theirs.player, 0, false, not too_short, both_ranked);
      else
        return json_build_object('status', 'pending');
      end if;
    end if;
    select * into mine from match_players where match_id = p_match and player = me;
  end if;

  return json_build_object('status', 'done', 'reward', mine.reward, 'ranked', mine.ranked,
                           'sp', mine.sp_change, 'rank', mine.rank_after,
                           'coins', (select coins from profiles where id = me));
end $$;

-- matchmaking: casual and ranked queues; ranked pairs the closest ranks (the window widens the longer you wait)
drop function if exists public.mm_search(text);
create or replace function public.mm_search(p_name text default null, p_ranked boolean default false, p_any boolean default false)
returns json language plpgsql security definer set search_path = public as $$
declare me uuid := auth.uid(); mine mm_queue; other mm_queue; code text; myrp integer; rk boolean;
begin
  if me is null then raise exception 'not signed in'; end if;
  delete from mm_queue where last_seen < now() - interval '60 seconds';
  insert into profiles (id) values (me) on conflict (id) do nothing;
  select rank_points into myrp from profiles where id = me;
  insert into mm_queue (player, name, ranked, any_mode, rp) values (me, bs_clean_name(p_name), coalesce(p_ranked, false), coalesce(p_any, false), myrp)
    on conflict (player) do update set last_seen = now(), ranked = excluded.ranked, any_mode = excluded.any_mode, rp = excluded.rp;
  select * into mine from mm_queue where player = me for update;
  if mine.room is not null then
    delete from mm_queue where player = me;
    return json_build_object('status', 'join', 'room', mine.room, 'opp', mine.partner_name, 'ranked', coalesce(mine.match_ranked, false));
  end if;
  select * into other from mm_queue o
    where o.player <> me and o.room is null and o.last_seen > now() - interval '6 seconds'
      and (o.ranked = mine.ranked or o.any_mode or mine.any_mode)
      and (not (o.ranked or mine.ranked)
           or abs(o.rp - mine.rp) <= 300 + 30 * extract(epoch from (now() - least(o.joined_at, mine.joined_at))))
    order by abs(o.rp - mine.rp), o.joined_at limit 1 for update skip locked;
  if found then
    rk := case when mine.any_mode then other.ranked else mine.ranked end;
    select string_agg(substr('ABCDEFGHJKLMNPQRSTUVWXYZ23456789', 1 + floor(random() * 32)::int, 1), '') into code from generate_series(1, 5);
    update mm_queue set room = code, partner_name = mine.name, match_ranked = rk where player = other.player;
    delete from mm_queue where player = me;
    return json_build_object('status', 'host', 'room', code, 'opp', other.name, 'ranked', rk);
  end if;
  return json_build_object('status', 'wait',
    'searching', (select count(*) from mm_queue where room is null and last_seen > now() - interval '6 seconds' and (ranked = mine.ranked or any_mode)));
end $$;

revoke all on function public.bs_rank_apply(uuid, boolean) from public, anon, authenticated;
revoke all on function public.bs_settle(text, uuid, integer, boolean, boolean, boolean) from public, anon, authenticated;
revoke all on function public.bs_profile_json(uuid) from public, anon, authenticated;
revoke all on function public.start_match(text, uuid, boolean) from public, anon;
revoke all on function public.finish_match(text, boolean, boolean) from public, anon;
revoke all on function public.mm_search(text, boolean, boolean) from public, anon;
grant execute on function public.start_match(text, uuid, boolean) to authenticated;
grant execute on function public.finish_match(text, boolean, boolean) to authenticated;
grant execute on function public.mm_search(text, boolean, boolean) to authenticated;

-- =====================================================================
--  BATTLESHIPS — shop v2: profile icons and name tags (step 5). Safe to run again.
-- =====================================================================
create or replace function public.bs_items() returns jsonb language sql immutable as $$
  select '{
    "board.toxic": 150, "board.glacier": 150, "board.midnight": 250, "board.royal": 300, "board.lava": 400, "board.gold": 800,
    "sea.tropical": 120, "sea.arctic": 150, "sea.night": 200, "sea.sunset": 300, "sea.abyss": 400,
    "ship.navy": 100, "ship.desert": 150, "ship.arctic": 150, "ship.crimson": 250, "ship.stealth": 350, "ship.neon": 500, "ship.gold": 1000,
    "icon.shark": 100, "icon.compass": 120, "icon.whale": 150, "icon.parrot": 200, "icon.octopus": 250, "icon.trident": 300,
    "icon.skull": 350, "icon.bomb": 350, "icon.ghost": 400, "icon.dragon": 500, "icon.crown": 800,
    "tag.ocean": 120, "tag.arctic": 150, "tag.royal": 250, "tag.lava": 300, "tag.neon": 400, "tag.pirate": 450, "tag.gold": 700
  }'::jsonb
$$;
create or replace function public.bs_free_item(p text) returns boolean language sql immutable as $$
  select p in ('board.classic', 'sea.classic', 'ship.steel', 'icon.anchor', 'tag.classic')
$$;
create or replace function public.equip_item(p_item text)
returns json language plpgsql security definer set search_path = public as $$
declare me uuid := auth.uid(); slot text := split_part(coalesce(p_item, ''), '.', 1);
begin
  if me is null then raise exception 'not signed in'; end if;
  if slot not in ('board', 'sea', 'ship', 'icon', 'tag') then raise exception 'unknown item'; end if;
  if not bs_free_item(p_item) and not exists (select 1 from owned_items where player = me and item = p_item) then
    raise exception 'not owned';
  end if;
  insert into profiles (id) values (me) on conflict (id) do nothing;
  update profiles set equipped = equipped || jsonb_build_object(slot, p_item) where id = me;
  return bs_profile_json(me);
end $$;
revoke all on function public.equip_item(text) from public, anon;
grant execute on function public.equip_item(text) to authenticated;

-- =====================================================================
-- v87: ranked only counts for players the ranked queue paired together.
-- Custom games (HOST / JOIN with a room code) can never move rank points,
-- even if a modified game client asks for it. Each pairing is good for one match.
-- =====================================================================
create table if not exists public.mm_pairs (
  id bigint generated always as identity primary key,
  a uuid not null, b uuid not null,
  match_id text,
  made_at timestamptz not null default now()
);
alter table public.mm_pairs enable row level security;
create index if not exists mm_pairs_ab on public.mm_pairs (a, b);

create or replace function public.mm_search(p_name text default null, p_ranked boolean default false, p_any boolean default false)
returns json language plpgsql security definer set search_path = public as $$
declare me uuid := auth.uid(); mine mm_queue; other mm_queue; code text; myrp integer; rk boolean;
begin
  if me is null then raise exception 'not signed in'; end if;
  delete from mm_queue where last_seen < now() - interval '60 seconds';
  insert into profiles (id) values (me) on conflict (id) do nothing;
  select rank_points into myrp from profiles where id = me;
  insert into mm_queue (player, name, ranked, any_mode, rp) values (me, bs_clean_name(p_name), coalesce(p_ranked, false), coalesce(p_any, false), myrp)
    on conflict (player) do update set last_seen = now(), ranked = excluded.ranked, any_mode = excluded.any_mode, rp = excluded.rp;
  select * into mine from mm_queue where player = me for update;
  if mine.room is not null then
    delete from mm_queue where player = me;
    return json_build_object('status', 'join', 'room', mine.room, 'opp', mine.partner_name, 'ranked', coalesce(mine.match_ranked, false));
  end if;
  select * into other from mm_queue o
    where o.player <> me and o.room is null and o.last_seen > now() - interval '6 seconds'
      and (o.ranked = mine.ranked or o.any_mode or mine.any_mode)
      and (not (o.ranked or mine.ranked)
           or abs(o.rp - mine.rp) <= 300 + 30 * extract(epoch from (now() - least(o.joined_at, mine.joined_at))))
    order by abs(o.rp - mine.rp), o.joined_at limit 1 for update skip locked;
  if found then
    rk := case when mine.any_mode then other.ranked else mine.ranked end;
    select string_agg(substr('ABCDEFGHJKLMNPQRSTUVWXYZ23456789', 1 + floor(random() * 32)::int, 1), '') into code from generate_series(1, 5);
    update mm_queue set room = code, partner_name = mine.name, match_ranked = rk where player = other.player;
    delete from mm_queue where player = me;
    if rk then
      delete from mm_pairs where made_at < now() - interval '1 day';
      insert into mm_pairs (a, b) values (me, other.player);
    end if;
    return json_build_object('status', 'host', 'room', code, 'opp', other.name, 'ranked', rk);
  end if;
  return json_build_object('status', 'wait',
    'searching', (select count(*) from mm_queue where room is null and last_seen > now() - interval '6 seconds' and (ranked = mine.ranked or any_mode)));
end $$;

create or replace function public.start_match(p_match text, p_opponent uuid, p_ranked boolean default false)
returns void language plpgsql security definer set search_path = public as $$
declare me uuid := auth.uid(); pr mm_pairs; rk boolean := false;
begin
  if me is null then raise exception 'not signed in'; end if;
  if p_opponent is null or p_opponent = me or p_match is null or length(p_match) not between 8 and 40 then
    raise exception 'bad match';
  end if;
  insert into profiles (id) values (me) on conflict (id) do nothing;
  if coalesce(p_ranked, false) then
    -- only a fresh ranked-queue pairing of exactly these two players, used for this one match
    select * into pr from mm_pairs
      where ((a = me and b = p_opponent) or (a = p_opponent and b = me))
        and made_at > now() - interval '15 minutes'
        and (match_id is null or match_id = p_match)
      order by made_at desc limit 1 for update;
    if found then
      rk := true;
      if pr.match_id is null then update mm_pairs set match_id = p_match where id = pr.id; end if;
    end if;
  end if;
  insert into match_players (match_id, player, opponent, ranked) values (p_match, me, p_opponent, rk)
    on conflict (match_id, player) do nothing;
end $$;

revoke all on table public.mm_pairs from public, anon, authenticated;
revoke all on function public.start_match(text, uuid, boolean) from public, anon;
revoke all on function public.mm_search(text, boolean, boolean) from public, anon;
grant execute on function public.start_match(text, uuid, boolean) to authenticated;
grant execute on function public.mm_search(text, boolean, boolean) to authenticated;

-- =====================================================================
--  v100 — BETA: player feedback, automatic error reports, match stats
--  Players can only ADD rows (through the functions below, with size and
--  rate limits). Nobody can read them through the game — you read them in
--  the Supabase dashboard (Table Editor, or the bs_report_* views below).
-- =====================================================================

create table if not exists public.bs_feedback (
  id bigserial primary key,
  created_at timestamptz not null default now(),
  player uuid,
  name text,
  kind text not null,
  message text not null,
  build text,
  platform text,
  context jsonb,
  done boolean not null default false          -- tick it in the dashboard once you've dealt with it
);
create index if not exists bs_feedback_recent on public.bs_feedback (player, created_at);
alter table public.bs_feedback enable row level security;

create table if not exists public.bs_errors (
  id bigserial primary key,
  sig text not null unique,                     -- same message + place + build = one row with a counter
  message text not null,
  stack text,
  build text,
  platform text,
  count integer not null default 1,
  players integer not null default 1,
  last_player uuid,
  first_seen timestamptz not null default now(),
  last_seen timestamptz not null default now()
);
alter table public.bs_errors enable row level security;

create table if not exists public.bs_error_log (   -- who reported what recently (only used for the rate limit)
  player uuid not null,
  at timestamptz not null default now()
);
create index if not exists bs_error_log_recent on public.bs_error_log (player, at);
alter table public.bs_error_log enable row level security;

create table if not exists public.bs_match_stats (
  id bigserial primary key,
  created_at timestamptz not null default now(),
  player uuid,
  build text,
  platform text,
  kind text,                -- bot / private / normal / ranked
  difficulty text,          -- bot games: easy / medium / hard
  result text,              -- win / loss / left
  turns integer,
  seconds integer,
  my_sunk integer, foe_sunk integer,
  my_fired integer, my_hits integer,
  cards_played jsonb,       -- {"nuke": 2, "scan": 1, ...}
  foe_cards jsonb,
  cards_bought jsonb,
  packs_bought jsonb,
  bombardments integer
);
create index if not exists bs_match_stats_recent on public.bs_match_stats (player, created_at);
alter table public.bs_match_stats enable row level security;

-- keep a json object small and made only of "name": number pairs
create or replace function public.bs_count_map(j jsonb) returns jsonb language sql immutable as $$
  select coalesce((select jsonb_object_agg(left(k, 24), least(greatest(coalesce((v #>> '{}')::numeric, 0), 0), 999)::int)
                   from (select key k, value v from jsonb_each(case when jsonb_typeof(j) = 'object' then j else '{}'::jsonb end)
                         where jsonb_typeof(value) = 'number' limit 80) x), '{}'::jsonb)
$$;

create or replace function public.send_feedback(p_kind text, p_message text, p_name text default null,
  p_build text default null, p_platform text default null, p_context jsonb default null)
returns json language plpgsql security definer set search_path = public as $$
declare me uuid := auth.uid(); msg text := btrim(coalesce(p_message, ''));
begin
  if me is null then raise exception 'not signed in'; end if;
  if length(msg) < 3 then raise exception 'feedback is empty'; end if;
  if (select count(*) from bs_feedback where player = me and created_at > now() - interval '10 minutes') >= 8 then
    raise exception 'too much feedback at once — try again in a few minutes';
  end if;
  insert into bs_feedback (player, name, kind, message, build, platform, context)
  values (me, left(p_name, 20),
          case when p_kind in ('bug', 'balance', 'idea', 'other') then p_kind else 'other' end,
          left(msg, 1500), left(p_build, 20), left(p_platform, 60),
          case when pg_column_size(p_context) < 6000 then p_context else null end);
  return json_build_object('ok', true);
end $$;

create or replace function public.report_error(p_message text, p_stack text default null,
  p_build text default null, p_platform text default null)
returns void language plpgsql security definer set search_path = public as $$
declare me uuid := auth.uid(); m text := left(btrim(coalesce(p_message, '')), 400); st text := left(coalesce(p_stack, ''), 2000);
        s text; prev uuid;
begin
  if me is null or length(m) = 0 then return; end if;
  if (select count(*) from bs_error_log where player = me and at > now() - interval '10 minutes') >= 25 then return; end if;
  insert into bs_error_log (player) values (me);
  delete from bs_error_log where at < now() - interval '1 day';
  -- the signature ignores line/column numbers so one bug stays one row
  s := md5(m || '|' || regexp_replace(split_part(st, E'\n', 1) || split_part(st, E'\n', 2), ':[0-9]+', '', 'g') || '|' || coalesce(left(p_build, 20), ''));
  select last_player into prev from bs_errors where sig = s for update;
  if found then
    update bs_errors set count = count + 1, last_seen = now(), last_player = me,
      players = players + case when prev is distinct from me then 1 else 0 end where sig = s;
  else
    insert into bs_errors (sig, message, stack, build, platform, last_player)
    values (s, m, st, left(p_build, 20), left(p_platform, 60), me);
  end if;
end $$;

create or replace function public.record_match(p jsonb)
returns void language plpgsql security definer set search_path = public as $$
declare me uuid := auth.uid();
begin
  if me is null or jsonb_typeof(p) <> 'object' then return; end if;
  if (select count(*) from bs_match_stats where player = me and created_at > now() - interval '10 minutes') >= 12 then return; end if;
  insert into bs_match_stats (player, build, platform, kind, difficulty, result, turns, seconds, my_sunk, foe_sunk, my_fired, my_hits,
                              cards_played, foe_cards, cards_bought, packs_bought, bombardments)
  values (me, left(p->>'build', 20), left(p->>'platform', 60),
    case when p->>'kind' in ('bot', 'private', 'normal', 'ranked') then p->>'kind' end,
    case when p->>'difficulty' in ('easy', 'medium', 'hard') then p->>'difficulty' end,
    case when p->>'result' in ('win', 'loss', 'left') then p->>'result' end,
    least(greatest(coalesce((p->>'turns')::numeric, 0), 0), 10000)::int,
    least(greatest(coalesce((p->>'seconds')::numeric, 0), 0), 86400)::int,
    least(greatest(coalesce((p->>'my_sunk')::numeric, 0), 0), 100)::int,
    least(greatest(coalesce((p->>'foe_sunk')::numeric, 0), 0), 100)::int,
    least(greatest(coalesce((p->>'my_fired')::numeric, 0), 0), 100000)::int,
    least(greatest(coalesce((p->>'my_hits')::numeric, 0), 0), 100000)::int,
    bs_count_map(p->'cards_played'), bs_count_map(p->'foe_cards'), bs_count_map(p->'cards_bought'), bs_count_map(p->'packs_bought'),
    least(greatest(coalesce((p->>'bombardments')::numeric, 0), 0), 1000)::int);
exception when others then return;          -- a broken stats row must never bother the player
end $$;

revoke all on table public.bs_feedback, public.bs_errors, public.bs_error_log, public.bs_match_stats from public, anon, authenticated;
revoke all on function public.bs_count_map(jsonb) from public, anon, authenticated;
revoke all on function public.send_feedback(text, text, text, text, text, jsonb) from public, anon;
revoke all on function public.report_error(text, text, text, text) from public, anon;
revoke all on function public.record_match(jsonb) from public, anon;
grant execute on function public.send_feedback(text, text, text, text, text, jsonb) to authenticated;
grant execute on function public.report_error(text, text, text, text) to authenticated;
grant execute on function public.record_match(jsonb) to authenticated;

-- ---------- reading the results (dashboard only) ----------
create or replace view public.bs_report_feedback with (security_invoker = true) as
  select created_at, kind, name, message, build, platform, context, done, id
  from bs_feedback order by done, created_at desc;

create or replace view public.bs_report_errors with (security_invoker = true) as
  select count, players, message, build, platform, last_seen, first_seen, stack
  from bs_errors order by last_seen desc;

create or replace view public.bs_report_games with (security_invoker = true) as
  select kind, coalesce(difficulty, '') as difficulty, build, count(*) as games,
    round(100.0 * count(*) filter (where result = 'win') / nullif(count(*) filter (where result in ('win', 'loss')), 0), 1) as win_pct,
    count(*) filter (where result = 'left') as left_early,
    round(avg(turns), 1) as avg_turns, round(avg(seconds) / 60.0, 1) as avg_minutes,
    round(avg(bombardments), 1) as avg_bombardments
  from bs_match_stats group by 1, 2, 3 order by build desc, games desc;

-- how often each card is played, and how often the player who played it won that game
create or replace view public.bs_report_cards with (security_invoker = true) as
  select c.key as card, count(*) as games_played_in, sum(c.value::int) as times_played,
    round(100.0 * count(*) filter (where m.result = 'win') / nullif(count(*) filter (where m.result in ('win', 'loss')), 0), 1) as win_pct_when_played,
    (select sum((b.value)::int) from bs_match_stats m2, jsonb_each_text(m2.cards_bought) b where b.key = c.key) as times_bought
  from bs_match_stats m, jsonb_each_text(m.cards_played) c
  group by c.key order by games_played_in desc;

revoke all on public.bs_report_feedback, public.bs_report_errors, public.bs_report_games, public.bs_report_cards from public, anon, authenticated;

-- =====================================================================
--  BATTLESHIPS — Basic Training reward (step 6). Safe to run again.
--  Finishing Admiral Laris's tutorial pays 30 coins, once per account.
-- =====================================================================
alter table public.profiles add column if not exists tutorial_done boolean not null default false;

create or replace function public.tutorial_reward()
returns json language plpgsql security definer set search_path = public as $$
declare
  me uuid := auth.uid();
  done boolean;
  pay int := 30;
begin
  if me is null then raise exception 'not signed in'; end if;
  select tutorial_done into done from profiles where id = me for update;
  if not found then return json_build_object('status', 'unknown'); end if;
  if done then
    return json_build_object('status', 'done', 'reward', 0, 'coins', (select coins from profiles where id = me));
  end if;
  update profiles set tutorial_done = true, coins = coins + pay where id = me;
  return json_build_object('status', 'done', 'reward', pay, 'coins', (select coins from profiles where id = me));
end $$;

revoke all on function public.tutorial_reward() from public, anon;
grant execute on function public.tutorial_reward() to authenticated;

-- =====================================================================
--  BATTLESHIPS — player level, XP, level rewards, boosts, board frames (step 7). Safe to run again.
--  XP: +2 per hit, +10 per ship sunk, +50 win / +20 loss, +50 first win of the day. Bot games give half.
--  Everything is checked and paid here, so a modified game can't hand out XP or rewards.
-- =====================================================================
alter table public.profiles add column if not exists xp             integer not null default 0;
alter table public.profiles add column if not exists claimed_levels integer[] not null default '{}';
alter table public.profiles add column if not exists boost_xp        integer not null default 0;   -- XP Boost cards owned
alter table public.profiles add column if not exists boost_coin      integer not null default 0;   -- Coin Boost cards owned
alter table public.profiles add column if not exists boost_xp_left   integer not null default 0;   -- boosted matches left
alter table public.profiles add column if not exists boost_coin_left integer not null default 0;
alter table public.profiles add column if not exists last_win_day    date;
alter table public.match_players add column if not exists xp integer;                              -- null = XP not paid yet

create table if not exists public.bot_runs (
  token      uuid primary key default gen_random_uuid(),
  player     uuid not null references auth.users(id) on delete cascade,
  started_at timestamptz not null default now(),
  done       boolean not null default false
);
alter table public.bot_runs enable row level security;   -- no policies: only the functions below touch it

-- level from total XP: level 2 needs 100, each next level 25 more; max 30
create or replace function public.bs_level(p_xp integer) returns integer language plpgsql immutable as $$
declare lv int := 1; need int := 100; left_xp int := greatest(coalesce(p_xp, 0), 0);
begin
  while lv < 30 and left_xp >= need loop left_xp := left_xp - need; lv := lv + 1; need := need + 25; end loop;
  return lv;
end $$;

-- what each level gives (levels 2..30). The game shows the same table.
create or replace function public.bs_level_reward(n integer) returns jsonb language sql immutable as $$
  select case
    when n % 5 = 0 then jsonb_build_object('coins', 100, 'item', 'frame.' || (array['hex','teeth','rope','rivet','coral','admiral'])[n / 5])
    when n % 5 = 3 then jsonb_build_object('boost_xp', 1)
    when n % 5 = 4 then jsonb_build_object('boost_coin', 1)
    else jsonb_build_object('coins', 50 + n * 5)
  end
$$;

-- XP for one finished match: base + first win of the day, doubled by an active XP Boost
create or replace function public.bs_give_xp(p uuid, won boolean, hits integer, sunk integer, half boolean)
returns json language plpgsql security definer set search_path = public as $$
declare
  base int := least(greatest(coalesce(hits, 0), 0), 60) * 2 + least(greatest(coalesce(sunk, 0), 0), 21) * 10 + case when won then 50 else 20 end;
  bonus int := 0; boosted boolean := false; total int; r profiles;
begin
  select * into r from profiles where id = p for update;
  if not found then return json_build_object('xp', 0); end if;
  if won and (r.last_win_day is null or r.last_win_day < current_date) then bonus := 50; end if;
  total := base + bonus;
  if half then total := ceil(total / 2.0); end if;
  if r.boost_xp_left > 0 then total := total * 2; boosted := true; end if;
  update profiles set xp = xp + total,
    boost_xp_left = boost_xp_left - case when boosted then 1 else 0 end,
    last_win_day = case when won then current_date else last_win_day end
  where id = p;
  return json_build_object('xp', total, 'first_win', bonus > 0, 'boosted', boosted,
                           'total_xp', r.xp + total, 'level_before', bs_level(r.xp), 'level', bs_level(r.xp + total));
end $$;

-- online match: XP once the server has settled the match (same 90-second rule as coins)
create or replace function public.match_xp(p_match text, p_hits integer, p_sunk integer)
returns json language plpgsql security definer set search_path = public as $$
declare me uuid := auth.uid(); mine match_players; res json; won boolean;
begin
  if me is null then raise exception 'not signed in'; end if;
  select * into mine from match_players where match_id = p_match and player = me for update;
  if not found or mine.reward is null then return json_build_object('status', 'pending'); end if;
  if mine.xp is not null then return json_build_object('status', 'done', 'xp', 0); end if;
  -- no XP when the match paid nothing (too short, or both claimed the win)
  if mine.reward = 0 or now() - mine.started_at < make_interval(secs => (bs_rules()->>'min_seconds')::int) then
    update match_players set xp = 0 where match_id = p_match and player = me;
    return json_build_object('status', 'done', 'xp', 0);
  end if;
  -- my own report, or the opponent admitting the loss, decides who won
  won := mine.result = 'win' or (mine.result is null and exists (select 1 from match_players where match_id = p_match and player = mine.opponent and result = 'loss'));
  res := bs_give_xp(me, coalesce(won, false), p_hits, p_sunk, false);
  update match_players set xp = (res->>'xp')::int where match_id = p_match and player = me;
  return (res::jsonb || jsonb_build_object('status', 'done'))::json;
end $$;

-- bot games: the server notes the start, and pays half XP only if the game lasted at least 90 seconds
create or replace function public.bot_start()
returns uuid language plpgsql security definer set search_path = public as $$
declare me uuid := auth.uid(); t uuid;
begin
  if me is null then raise exception 'not signed in'; end if;
  insert into profiles (id) values (me) on conflict (id) do nothing;
  delete from bot_runs where player = me and started_at < now() - interval '1 day';
  insert into bot_runs (player) values (me) returning token into t;
  return t;
end $$;

create or replace function public.bot_finish(p_token uuid, p_won boolean, p_hits integer, p_sunk integer)
returns json language plpgsql security definer set search_path = public as $$
declare me uuid := auth.uid(); run bot_runs;
begin
  if me is null then raise exception 'not signed in'; end if;
  select * into run from bot_runs where token = p_token and player = me for update;
  if not found or run.done then return json_build_object('status', 'done', 'xp', 0); end if;
  update bot_runs set done = true where token = p_token;
  if now() - run.started_at < make_interval(secs => (bs_rules()->>'min_seconds')::int) then
    return json_build_object('status', 'done', 'xp', 0, 'too_short', true);
  end if;
  return (bs_give_xp(me, coalesce(p_won, false), p_hits, p_sunk, true)::jsonb || jsonb_build_object('status', 'done'))::json;
end $$;

-- collect a level reward
create or replace function public.claim_level(p_level integer)
returns json language plpgsql security definer set search_path = public as $$
declare me uuid := auth.uid(); r profiles; rw jsonb;
begin
  if me is null then raise exception 'not signed in'; end if;
  select * into r from profiles where id = me for update;
  if not found then raise exception 'no profile'; end if;
  if p_level is null or p_level < 2 or p_level > bs_level(r.xp) then raise exception 'level not reached'; end if;
  if p_level = any(r.claimed_levels) then return bs_profile_json(me); end if;
  rw := bs_level_reward(p_level);
  update profiles set
    claimed_levels = claimed_levels || p_level,
    coins      = coins + coalesce((rw->>'coins')::int, 0),
    boost_xp   = boost_xp + coalesce((rw->>'boost_xp')::int, 0),
    boost_coin = boost_coin + coalesce((rw->>'boost_coin')::int, 0)
  where id = me;
  if rw ? 'item' then insert into owned_items (player, item) values (me, rw->>'item') on conflict do nothing; end if;
  return bs_profile_json(me);
end $$;

-- use a boost card: the next 3 matches are boosted
create or replace function public.use_boost(p_kind text)
returns json language plpgsql security definer set search_path = public as $$
declare me uuid := auth.uid(); n int;
begin
  if me is null then raise exception 'not signed in'; end if;
  if p_kind = 'xp' then
    update profiles set boost_xp = boost_xp - 1, boost_xp_left = boost_xp_left + 3 where id = me and boost_xp > 0 returning 1 into n;
  elsif p_kind = 'coin' then
    update profiles set boost_coin = boost_coin - 1, boost_coin_left = boost_coin_left + 3 where id = me and boost_coin > 0 returning 1 into n;
  else raise exception 'unknown boost'; end if;
  if n is null then raise exception 'no boost card'; end if;
  return bs_profile_json(me);
end $$;

-- coin boost: an active Coin Boost doubles the coins of a paid online match
create or replace function public.bs_settle(m text, p uuid, coins_won integer, won boolean, counts boolean, ranked boolean)
returns void language plpgsql security definer set search_path = public as $$
declare d integer := null; paid integer := coins_won; used int;
begin
  if coins_won > 0 then
    update profiles set boost_coin_left = boost_coin_left - 1 where id = p and boost_coin_left > 0 returning 1 into used;
    if used is not null then paid := coins_won * 2; end if;
  end if;
  perform bs_pay(p, paid, won, counts);
  if ranked and counts then d := bs_rank_apply(p, won); end if;
  update match_players set reward = paid, sp_change = d, rank_after = (select rank_points from profiles where id = p)
    where match_id = m and player = p;
end $$;

-- board frames are earned with levels only (never sold); "frame.none" is free
create or replace function public.bs_free_item(p text) returns boolean language sql immutable as $$
  select p in ('board.classic', 'sea.classic', 'ship.steel', 'icon.anchor', 'tag.classic', 'frame.none')
$$;
create or replace function public.equip_item(p_item text)
returns json language plpgsql security definer set search_path = public as $$
declare me uuid := auth.uid(); slot text := split_part(coalesce(p_item, ''), '.', 1);
begin
  if me is null then raise exception 'not signed in'; end if;
  if slot not in ('board', 'sea', 'ship', 'icon', 'tag', 'frame') then raise exception 'unknown item'; end if;
  if not bs_free_item(p_item) and not exists (select 1 from owned_items where player = me and item = p_item) then
    raise exception 'not owned';
  end if;
  insert into profiles (id) values (me) on conflict (id) do nothing;
  update profiles set equipped = equipped || jsonb_build_object(slot, p_item) where id = me;
  return bs_profile_json(me);
end $$;

-- the profile now carries level, XP and boosts
create or replace function public.bs_profile_json(me uuid) returns json
language plpgsql security definer set search_path = public as $$
declare r public.profiles;
begin
  select * into r from profiles where id = me;
  return json_build_object('name', r.name, 'coins', r.coins, 'wins', r.wins, 'losses', r.losses,
    'equipped', r.equipped,
    'owned', coalesce((select json_agg(item order by item) from owned_items where player = me), '[]'::json),
    'rank_points', r.rank_points, 'ranked_wins', r.ranked_wins, 'ranked_losses', r.ranked_losses,
    'xp', r.xp, 'level', bs_level(r.xp), 'claimed_levels', r.claimed_levels,
    'boost_xp', r.boost_xp, 'boost_coin', r.boost_coin, 'boost_xp_left', r.boost_xp_left, 'boost_coin_left', r.boost_coin_left);
end $$;

-- the tutorial also gives 50 XP (once)
create or replace function public.tutorial_reward()
returns json language plpgsql security definer set search_path = public as $$
declare me uuid := auth.uid(); done boolean; pay int := 30;
begin
  if me is null then raise exception 'not signed in'; end if;
  select tutorial_done into done from profiles where id = me for update;
  if not found then return json_build_object('status', 'unknown'); end if;
  if done then
    return json_build_object('status', 'done', 'reward', 0, 'xp', 0, 'coins', (select coins from profiles where id = me));
  end if;
  update profiles set tutorial_done = true, coins = coins + pay, xp = xp + 50 where id = me;
  return json_build_object('status', 'done', 'reward', pay, 'xp', 50, 'coins', (select coins from profiles where id = me));
end $$;

revoke all on function public.bs_give_xp(uuid, boolean, integer, integer, boolean) from public, anon, authenticated;
revoke all on function public.match_xp(text, integer, integer)   from public, anon;
revoke all on function public.bot_start()                         from public, anon;
revoke all on function public.bot_finish(uuid, boolean, integer, integer) from public, anon;
revoke all on function public.claim_level(integer)                from public, anon;
revoke all on function public.use_boost(text)                     from public, anon;
grant execute on function public.match_xp(text, integer, integer)   to authenticated;
grant execute on function public.bot_start()                         to authenticated;
grant execute on function public.bot_finish(uuid, boolean, integer, integer) to authenticated;
grant execute on function public.claim_level(integer)                to authenticated;
grant execute on function public.use_boost(text)                     to authenticated;

-- =====================================================================
--  BATTLESHIPS — daily missions (step 8). Safe to run again.
--  Every day each player gets 3 missions. They move forward only on matches that pay XP
--  (90 seconds or longer), so they are checked here like XP. A finished mission is claimed for coins + XP.
-- =====================================================================
alter table public.profiles add column if not exists missions     jsonb not null default '[]';
alter table public.profiles add column if not exists missions_day date;

-- the mission types (the game shows the same names)
create or replace function public.bs_mission_pool() returns jsonb language sql immutable as $$
  select '[
    {"k": "play",       "goal": 3,  "coins": 40, "xp": 60},
    {"k": "win",        "goal": 2,  "coins": 60, "xp": 80},
    {"k": "sink",       "goal": 15, "coins": 50, "xp": 70},
    {"k": "hits",       "goal": 60, "coins": 50, "xp": 70},
    {"k": "online",     "goal": 1,  "coins": 50, "xp": 60},
    {"k": "online_win", "goal": 1,  "coins": 80, "xp": 100}
  ]'::jsonb
$$;

-- today's 3 missions for a player (picked new each day, different for every player)
create or replace function public.bs_missions_today(p uuid) returns jsonb
language plpgsql security definer set search_path = public as $$
declare r profiles; picks jsonb;
begin
  select * into r from profiles where id = p for update;
  if not found then return '[]'::jsonb; end if;
  if r.missions_day = current_date then return r.missions; end if;
  select coalesce(jsonb_agg(m || '{"n": 0, "claimed": false}'::jsonb order by ord), '[]'::jsonb) into picks
  from (select m, md5(p::text || current_date::text || (m->>'k')) as ord
        from jsonb_array_elements(bs_mission_pool()) m order by ord limit 3) s;
  update profiles set missions = picks, missions_day = current_date where id = p;
  return picks;
end $$;

-- one finished match moves the missions forward; returns the kinds finished by this match
create or replace function public.bs_mission_progress(p uuid, won boolean, hits integer, sunk integer, online boolean) returns jsonb
language plpgsql security definer set search_path = public as $$
declare ms jsonb := bs_missions_today(p); outm jsonb := '[]'::jsonb; done jsonb := '[]'::jsonb; m jsonb; add int; n0 int; g int;
begin
  for m in select * from jsonb_array_elements(ms) loop
    add := case m->>'k'
      when 'play' then 1 when 'win' then won::int when 'sink' then sunk when 'hits' then hits
      when 'online' then online::int when 'online_win' then (online and won)::int else 0 end;
    n0 := (m->>'n')::int; g := (m->>'goal')::int;
    if n0 < g and n0 + add >= g then done := done || jsonb_build_array(m->>'k'); end if;
    outm := outm || jsonb_build_array(m || jsonb_build_object('n', least(g, n0 + add)));
  end loop;
  update profiles set missions = outm where id = p;
  return done;
end $$;

-- XP for one finished match (as in step 7) — now also moves the daily missions
create or replace function public.bs_give_xp(p uuid, won boolean, hits integer, sunk integer, half boolean)
returns json language plpgsql security definer set search_path = public as $$
declare
  h int := least(greatest(coalesce(hits, 0), 0), 60); s int := least(greatest(coalesce(sunk, 0), 0), 21);
  base int := h * 2 + s * 10 + case when won then 50 else 20 end;
  bonus int := 0; boosted boolean := false; total int; r profiles; done jsonb;
begin
  select * into r from profiles where id = p for update;
  if not found then return json_build_object('xp', 0); end if;
  if won and (r.last_win_day is null or r.last_win_day < current_date) then bonus := 50; end if;
  total := base + bonus;
  if half then total := ceil(total / 2.0); end if;
  if r.boost_xp_left > 0 then total := total * 2; boosted := true; end if;
  update profiles set xp = xp + total,
    boost_xp_left = boost_xp_left - case when boosted then 1 else 0 end,
    last_win_day = case when won then current_date else last_win_day end
  where id = p;
  done := bs_mission_progress(p, coalesce(won, false), h, s, not half);
  return json_build_object('xp', total, 'first_win', bonus > 0, 'boosted', boosted, 'missions_done', done,
                           'total_xp', r.xp + total, 'level_before', bs_level(r.xp), 'level', bs_level(r.xp + total));
end $$;

-- the missions screen: today's missions, seconds until new ones, and the profile
create or replace function public.my_missions()
returns json language plpgsql security definer set search_path = public as $$
declare me uuid := auth.uid(); ms jsonb;
begin
  if me is null then raise exception 'not signed in'; end if;
  insert into profiles (id) values (me) on conflict (id) do nothing;
  ms := bs_missions_today(me);
  return json_build_object('missions', ms,
    'reset_in', greatest(1, extract(epoch from (date_trunc('day', now()) + interval '1 day' - now()))::int),
    'profile', bs_profile_json(me));
end $$;

-- collect a finished mission
create or replace function public.claim_mission(p_kind text)
returns json language plpgsql security definer set search_path = public as $$
declare me uuid := auth.uid(); ms jsonb; outm jsonb := '[]'::jsonb; m jsonb; c int := 0; x int := 0;
begin
  if me is null then raise exception 'not signed in'; end if;
  ms := bs_missions_today(me);
  for m in select * from jsonb_array_elements(ms) loop
    if m->>'k' = p_kind and not (m->>'claimed')::boolean and (m->>'n')::int >= (m->>'goal')::int then
      c := (m->>'coins')::int; x := (m->>'xp')::int; m := m || '{"claimed": true}'::jsonb;
    end if;
    outm := outm || jsonb_build_array(m);
  end loop;
  if c = 0 and x = 0 then raise exception 'mission not finished'; end if;
  update profiles set missions = outm, coins = coins + c, xp = xp + x where id = me;
  return my_missions();
end $$;

-- beta stats: the tutorial is logged as "tutorial", not as a bot game
create or replace function public.record_match(p jsonb)
returns void language plpgsql security definer set search_path = public as $$
declare me uuid := auth.uid();
begin
  if me is null or jsonb_typeof(p) <> 'object' then return; end if;
  if (select count(*) from bs_match_stats where player = me and created_at > now() - interval '10 minutes') >= 12 then return; end if;
  insert into bs_match_stats (player, build, platform, kind, difficulty, result, turns, seconds, my_sunk, foe_sunk, my_fired, my_hits,
                              cards_played, foe_cards, cards_bought, packs_bought, bombardments)
  values (me, left(p->>'build', 20), left(p->>'platform', 60),
    case when p->>'kind' in ('bot', 'private', 'normal', 'ranked', 'tutorial') then p->>'kind' end,
    case when p->>'difficulty' in ('easy', 'medium', 'hard') then p->>'difficulty' end,
    case when p->>'result' in ('win', 'loss', 'left') then p->>'result' end,
    least(greatest(coalesce((p->>'turns')::numeric, 0), 0), 10000)::int,
    least(greatest(coalesce((p->>'seconds')::numeric, 0), 0), 86400)::int,
    least(greatest(coalesce((p->>'my_sunk')::numeric, 0), 0), 100)::int,
    least(greatest(coalesce((p->>'foe_sunk')::numeric, 0), 0), 100)::int,
    least(greatest(coalesce((p->>'my_fired')::numeric, 0), 0), 100000)::int,
    least(greatest(coalesce((p->>'my_hits')::numeric, 0), 0), 100000)::int,
    bs_count_map(p->'cards_played'), bs_count_map(p->'foe_cards'), bs_count_map(p->'cards_bought'), bs_count_map(p->'packs_bought'),
    least(greatest(coalesce((p->>'bombardments')::numeric, 0), 0), 1000)::int);
exception when others then return;          -- a broken stats row must never bother the player
end $$;

revoke all on function public.bs_missions_today(uuid) from public, anon, authenticated;
revoke all on function public.bs_mission_progress(uuid, boolean, integer, integer, boolean) from public, anon, authenticated;
revoke all on function public.bs_give_xp(uuid, boolean, integer, integer, boolean) from public, anon, authenticated;
revoke all on function public.my_missions()        from public, anon;
revoke all on function public.claim_mission(text)  from public, anon;
revoke all on function public.record_match(jsonb)  from public, anon;
grant execute on function public.my_missions()       to authenticated;
grant execute on function public.claim_mission(text) to authenticated;
grant execute on function public.record_match(jsonb) to authenticated;

-- =====================================================================
-- step 9: RANK LEADERBOARD (build 142)
--   leaderboard(n)    -> the top n ranked players (n up to 1000)
--   my_leaderboard()  -> your own position, with 5 players above and below you
--   Only players who have played at least one ranked game are listed.
-- =====================================================================
create index if not exists profiles_rank_idx on public.profiles (rank_points desc, ranked_wins desc, created_at);

create or replace function public.leaderboard(p_limit integer default 100)
returns json language sql stable security definer set search_path = public as $$
  select coalesce(json_agg(t order by t.pos), '[]'::json) from (
    select (row_number() over (order by rank_points desc, ranked_wins desc, created_at))::int as pos,
           (id = auth.uid()) as me, name, rank_points as rp, ranked_wins as w, ranked_losses as l,
           split_part(coalesce(equipped->>'icon', 'icon.anchor'), '.', 2) as icon
    from profiles where ranked_wins + ranked_losses > 0
    order by rank_points desc, ranked_wins desc, created_at
    limit least(greatest(coalesce(p_limit, 100), 1), 1000)) t;
$$;

create or replace function public.my_leaderboard()
returns json language plpgsql stable security definer set search_path = public as $$
declare me uuid := auth.uid(); mypos integer; total integer; rows json;
begin
  if me is null then raise exception 'not signed in'; end if;
  select count(*) into total from profiles where ranked_wins + ranked_losses > 0;
  with lb as (
    select (row_number() over (order by rank_points desc, ranked_wins desc, created_at))::int as pos, id
    from profiles where ranked_wins + ranked_losses > 0)
  select pos into mypos from lb where id = me;
  if mypos is null then return json_build_object('pos', null, 'total', total, 'rows', '[]'::json); end if;
  with lb as (
    select (row_number() over (order by rank_points desc, ranked_wins desc, created_at))::int as pos, id, name,
           rank_points as rp, ranked_wins as w, ranked_losses as l, split_part(coalesce(equipped->>'icon', 'icon.anchor'), '.', 2) as icon
    from profiles where ranked_wins + ranked_losses > 0)
  select coalesce(json_agg(json_build_object('pos', pos, 'me', id = me, 'name', name, 'rp', rp, 'w', w, 'l', l, 'icon', icon) order by pos), '[]'::json)
    into rows from lb where pos between mypos - 5 and mypos + 5;
  return json_build_object('pos', mypos, 'total', total, 'rows', rows);
end $$;

revoke all on function public.leaderboard(integer) from public, anon;
revoke all on function public.my_leaderboard()     from public, anon;
grant execute on function public.leaderboard(integer) to authenticated;
grant execute on function public.my_leaderboard()     to authenticated;
