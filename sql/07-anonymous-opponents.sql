-- Anonymous opponents. Run after 01 to 06.
--
-- Rippon's rule: when you're matched with someone, you see their house, never
-- their player name. The database sends "A Scarletfire player" (and so on) in
-- place of the name, on the match screen, during the duel, on the result and in
-- My duels. The public player rankings and the nightly round leaderboard still
-- show names.

create or replace function private.start_duel_for(v_uid text)
returns table (run_id bigint, opponent_name text, opponent_house smallint,
               opponent_rating int, waiting boolean, next_q smallint)
language plpgsql security definer set search_path = ''
as $$
declare
  v_rating int;
  v_guest boolean;
  v_run private.runs%rowtype;
  v_ghost private.runs%rowtype;
  v_ids bigint[];
  v_set bigint;
begin
  if v_uid is null then raise exception 'Sign in or play as a guest first'; end if;
  select p.rating, p.is_guest into v_rating, v_guest from public.players p where p.user_id = v_uid;
  if not found then raise exception 'Create your player profile first'; end if;
  -- Starting a recorded duel takes you out of the live queue
  delete from private.live_queue q where q.user_id = v_uid;

  -- Resume an unfinished run, so quitting a bad duel never helps
  select * into v_run from private.runs r
  where r.user_id = v_uid and r.finished_at is null
  order by r.started_at desc limit 1;

  if not found and v_guest then
    -- Guests practise against a signed-in player's finished run, without using it up
    select r.* into v_ghost
    from private.runs r
    join public.players p on p.user_id = r.user_id
    join private.quiz_sets s on s.id = r.set_id
    cross join lateral (
      select count(distinct a.question_id) as seen
      from private.answers a
      join private.runs mr on mr.id = a.run_id
      where mr.user_id = v_uid and a.question_id = any (s.question_ids)
    ) sn
    where r.finished_at is not null
      and r.user_id <> v_uid
      and not p.is_guest
      and r.live_match_id is null
      and not exists (select 1 from private.runs m
                      where m.user_id = v_uid and m.set_id = r.set_id)
      and not exists (select 1 from private.questions iq
                      where iq.id = any (s.question_ids) and not iq.active)
      and sn.seen <= 1
    order by sn.seen, r.finished_at desc
    limit 1;

    if found then
      insert into private.runs (set_id, user_id, practice_ghost_run_id)
      values (v_ghost.set_id, v_uid, v_ghost.id)
      returning * into v_run;
    end if;

  elsif not found then
    -- Find a ghost: finished, someone else's, unchallenged, under 14 days old,
    -- a set you have never played, not an owner you've duelled 3 times today,
    -- no question that has since been hidden for review, never a guest's run,
    -- and with at most one question you've already answered (fewest first)
    select r.* into v_ghost
    from private.runs r
    join public.players p on p.user_id = r.user_id
    join private.quiz_sets s on s.id = r.set_id
    cross join lateral (
      select count(distinct a.question_id) as seen
      from private.answers a
      join private.runs mr on mr.id = a.run_id
      where mr.user_id = v_uid and a.question_id = any (s.question_ids)
    ) sn
    where r.finished_at is not null
      and r.finished_at > now() - interval '14 days'
      and r.user_id <> v_uid
      and not p.is_guest
      and r.live_match_id is null
      and not exists (select 1 from private.runs c where c.ghost_run_id = r.id)
      and not exists (select 1 from private.runs m
                      where m.user_id = v_uid and m.set_id = r.set_id)
      and (select count(*) from private.duels d
           where d.settled_at > now() - interval '1 day'
             and ((d.challenger_id = v_uid and d.ghost_id = r.user_id)
               or (d.ghost_id = v_uid and d.challenger_id = r.user_id))) < 3
      and not exists (select 1 from private.questions iq
                      where iq.id = any (s.question_ids) and not iq.active)
      and sn.seen <= 1
    order by sn.seen, (abs(p.rating - v_rating) > 300), r.finished_at
    limit 1
    for update of r skip locked;

    if found then
      insert into private.runs (set_id, user_id, ghost_run_id)
      values (v_ghost.set_id, v_uid, v_ghost.id)
      returning * into v_run;
    end if;
  end if;

  if v_run.id is null then
    -- Fresh set: unseen questions first (2 easy, 2 medium, 1 hard),
    -- then the ones you saw longest ago once the pool runs out
    with seen as (
      select a.question_id, max(a.served_at) as last_seen
      from private.answers a
      join private.runs mr on mr.id = a.run_id
      where mr.user_id = v_uid
      group by a.question_id
    ), ranked as (
      select q.id, q.difficulty,
             row_number() over (partition by q.difficulty
                                order by (sn.question_id is not null), sn.last_seen nulls first, random()) as n
      from private.questions q
      left join seen sn on sn.question_id = q.id
      where q.active
    )
    select array_agg(x.id order by random()) into v_ids
    from ranked x
    where (x.difficulty in (1, 2) and x.n <= 2) or (x.difficulty = 3 and x.n = 1);

    if coalesce(array_length(v_ids, 1), 0) < 5 then
      with seen as (
        select a.question_id, max(a.served_at) as last_seen
        from private.answers a
        join private.runs mr on mr.id = a.run_id
        where mr.user_id = v_uid
        group by a.question_id
      )
      select array_agg(y.id) into v_ids
      from (select q.id from private.questions q
            left join seen sn on sn.question_id = q.id
            where q.active
            order by (sn.question_id is not null), sn.last_seen nulls first, random()
            limit 5) y;
    end if;
    if coalesce(array_length(v_ids, 1), 0) < 5 then
      raise exception 'Not enough questions yet';
    end if;

    insert into private.quiz_sets (question_ids) values (v_ids)
    returning id into v_set;
    insert into private.runs (set_id, user_id) values (v_set, v_uid)
    returning * into v_run;
  end if;

  return query
  select v_run.id, case when p.user_id is not null then 'A ' || h.name || ' player' end,
         p.house_id, p.rating, p.user_id is null, v_run.current_q
  from (select 1) one
  left join private.runs g on g.id = coalesce(v_run.ghost_run_id, v_run.practice_ghost_run_id,
    (select o.id from private.runs o
     where o.live_match_id = v_run.live_match_id and o.id <> v_run.id))
  left join public.players p on p.user_id = g.user_id
  left join public.houses h on h.id = p.house_id;
end $$;

create or replace function private.live_payload(p_run bigint, p_status text)
returns table (status text, run_id bigint, opponent_name text, opponent_house smallint,
               opponent_rating int, next_q smallint, rated boolean)
language sql stable security definer set search_path = ''
as $$
  select p_status, r.id, 'A ' || h.name || ' player', op.house_id, op.rating, r.current_q, m.rated
  from private.runs r
  join private.live_matches m on m.id = r.live_match_id
  join public.players op
    on op.user_id = case when m.user_a = r.user_id then m.user_b else m.user_a end
  join public.houses h on h.id = op.house_id
  where r.id = p_run;
$$;

create or replace function private.live_status_for(v_uid text, p_run bigint)
returns table (opponent_name text, opponent_answered smallint, opponent_score int,
               opponent_finished boolean, settled boolean, result text,
               my_score int, their_score int, rating_change int)
language plpgsql security definer set search_path = ''
as $$
declare
  v_run private.runs%rowtype;
  v_other private.runs%rowtype;
  v_duel private.duels%rowtype;
  v_mine int; v_theirs int; v_change int;
begin
  select * into v_run from private.runs r where r.id = p_run and r.user_id = v_uid;
  if not found or v_run.live_match_id is null then raise exception 'No live duel with that id'; end if;

  perform private.try_settle_live(v_run.live_match_id);

  select * into v_run from private.runs r where r.id = p_run;
  select * into v_other from private.runs o
  where o.live_match_id = v_run.live_match_id and o.id <> v_run.id;
  select d.* into v_duel from private.live_matches m
  join private.duels d on d.id = m.duel_id where m.id = v_run.live_match_id;

  if v_duel.id is not null then
    if v_duel.challenger_run_id = v_run.id then
      v_mine := v_duel.challenger_score; v_theirs := v_duel.ghost_score;
      v_change := case when v_duel.rated then v_duel.challenger_change end;
    else
      v_mine := v_duel.ghost_score; v_theirs := v_duel.challenger_score;
      v_change := case when v_duel.rated then v_duel.ghost_change end;
    end if;
  end if;

  return query
  select 'A ' || h.name || ' player',
         (select count(*)::smallint from private.answers a
          where a.run_id = v_other.id and a.answered_at is not null),
         v_other.score,
         v_other.finished_at is not null,
         v_duel.id is not null,
         case when v_duel.id is null then null
              when v_mine > v_theirs then 'win'
              when v_mine = v_theirs then 'draw'
              else 'loss' end,
         coalesce(v_mine, v_run.score),
         coalesce(v_theirs, v_other.score),
         v_change
  from public.players p join public.houses h on h.id = p.house_id
  where p.user_id = v_other.user_id;
end $$;

create or replace function private.my_duels_for(v_uid text)
returns table (run_id bigint, played_at timestamptz, my_score int,
               opponent_name text, opponent_score int, status text, rating_change int)
language sql stable security definer set search_path = ''
as $$
  select r.id, coalesce(r.finished_at, r.started_at), r.score,
         'A ' || oh.name || ' player',
         case when d.id is null then pg.score
              when d.challenger_run_id = r.id then d.ghost_score
              else d.challenger_score end,
         case
           when r.finished_at is null then 'in progress'
           when d.id is null and r.live_match_id is not null then 'in progress'
           when d.id is null and pg.id is not null then
             case when r.score > pg.score then 'win'
                  when r.score = pg.score then 'draw' else 'loss' end
           when d.id is null and me.is_guest then 'practice'
           when d.id is null and r.finished_at < now() - interval '14 days' then 'expired'
           when d.id is null then 'waiting'
           when r.score > case when d.challenger_run_id = r.id then d.ghost_score
                               else d.challenger_score end then 'win'
           when r.score = case when d.challenger_run_id = r.id then d.ghost_score
                               else d.challenger_score end then 'draw'
           else 'loss'
         end,
         case when not d.rated then null
              when d.challenger_run_id = r.id then d.challenger_change else d.ghost_change end
  from private.runs r
  join public.players me on me.user_id = r.user_id
  left join private.runs pg on pg.id = r.practice_ghost_run_id
  left join public.players pp on pp.user_id = pg.user_id
  left join private.duels d on d.challenger_run_id = r.id or d.ghost_run_id = r.id
  left join public.players p
    on p.user_id = case when d.challenger_run_id = r.id then d.ghost_id else d.challenger_id end
  left join public.houses oh on oh.id = coalesce(p.house_id, pp.house_id)
  where r.user_id = v_uid
  order by coalesce(d.settled_at, r.finished_at, r.started_at) desc
  limit 20;
$$;
