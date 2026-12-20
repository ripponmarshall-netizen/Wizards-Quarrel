-- Wizard's Quarrel game functions. Run after the schema SQL.
-- Each is security definer: it runs as the table owner, so it can read the
-- private schema, but it only ever acts for the signed-in player.

-- 1. start_duel: resume your unfinished run, or duel a ghost, or start a fresh set.
--    Players get questions they've never answered first; once the pool runs out,
--    the ones they saw longest ago come back.
create or replace function public.start_duel()
returns table (run_id bigint, opponent_name text, opponent_house smallint,
               opponent_rating int, waiting boolean, next_q smallint)
language plpgsql security definer set search_path = ''
as $$
declare
  v_uid text := auth.user_id();
  v_rating int;
  v_run private.runs%rowtype;
  v_ghost private.runs%rowtype;
  v_ids bigint[];
  v_set bigint;
begin
  if v_uid is null then raise exception 'Sign in first'; end if;
  select p.rating into v_rating from public.players p where p.user_id = v_uid;
  if not found then raise exception 'Create your player profile first'; end if;

  -- Resume an unfinished run, so quitting a bad duel never helps
  select * into v_run from private.runs r
  where r.user_id = v_uid and r.finished_at is null
  order by r.started_at desc limit 1;

  if not found then
    -- Find a ghost: finished, someone else's, unchallenged, under 14 days old,
    -- a set you have never played, not an owner you've duelled 3 times today,
    -- no question that has since been hidden for review,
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
    else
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
  end if;

  return query
  select v_run.id, p.display_name, p.house_id, p.rating,
         v_run.ghost_run_id is null, v_run.current_q
  from (select 1) one
  left join private.runs g on g.id = v_run.ghost_run_id
  left join public.players p on p.user_id = g.user_id;
end $$;

-- 2. next_question: serve the current question; the clock starts on first serve
create or replace function public.next_question(p_run bigint)
returns table (q_index smallint, prompt text, options text[], seconds_left numeric)
language plpgsql security definer set search_path = ''
as $$
declare
  v_run private.runs%rowtype;
  v_qid bigint;
begin
  select * into v_run from private.runs r
  where r.id = p_run and r.user_id = auth.user_id() and r.finished_at is null
  for update;
  if not found then raise exception 'No open run with that id'; end if;

  select s.question_ids[v_run.current_q + 1] into v_qid
  from private.quiz_sets s where s.id = v_run.set_id;

  -- Same question again if it was already served (a reload doesn't reset the clock)
  insert into private.answers (run_id, q_index, question_id)
  values (v_run.id, v_run.current_q, v_qid)
  on conflict on constraint answers_pkey do nothing;

  return query
  select a.q_index, q.prompt, q.options,
         round(greatest(0, 15 - extract(epoch from now() - a.served_at))::numeric, 1)
  from private.answers a
  join private.questions q on q.id = a.question_id
  where a.run_id = v_run.id and a.q_index = v_run.current_q;
end $$;

-- Internal: settle a finished challenger run against its ghost
create or replace function private.settle_duel(p_run bigint)
returns bigint
language plpgsql security definer set search_path = ''
as $$
declare
  c private.runs%rowtype;
  g private.runs%rowtype;
  ra int; rb int;
  ha smallint; hb smallint;
  sa numeric; ea numeric; da int;
  ca int; cb int;
  v_duel bigint;
begin
  select * into c from private.runs where id = p_run;
  select * into g from private.runs where id = c.ghost_run_id;

  -- Lock both player rows in a fixed order to avoid deadlocks
  perform 1 from public.players
  where user_id in (c.user_id, g.user_id) order by user_id for update;
  select rating, house_id into ra, ha from public.players where user_id = c.user_id;
  select rating, house_id into rb, hb from public.players where user_id = g.user_id;

  sa := case when c.score > g.score then 1 when c.score = g.score then 0.5 else 0 end;
  ea := 1 / (1 + power(10::numeric, (rb - ra) / 400.0));
  da := round(32 * (sa - ea));

  update public.players set rating = rating + da, games = games + 1,
         wins = wins + (sa = 1)::int where user_id = c.user_id;
  update public.players set rating = rating - da, games = games + 1,
         wins = wins + (sa = 0)::int where user_id = g.user_id;

  insert into private.duels (challenger_run_id, ghost_run_id, challenger_id, ghost_id,
                             challenger_score, ghost_score, challenger_change, ghost_change)
  values (c.id, g.id, c.user_id, g.user_id, c.score, g.score, da, -da)
  returning id into v_duel;

  -- House points: 10 per correct answer, plus 25 for a win or 10 for a draw
  select count(*) filter (where correct) * 10 into ca from private.answers where run_id = c.id;
  select count(*) filter (where correct) * 10 into cb from private.answers where run_id = g.id;
  ca := ca + case sa when 1 then 25 when 0.5 then 10 else 0 end;
  cb := cb + case sa when 0 then 25 when 0.5 then 10 else 0 end;
  insert into private.house_points (house_id, user_id, duel_id, points)
  values (ha, c.user_id, v_duel, ca), (hb, g.user_id, v_duel, cb);

  return v_duel;
end $$;

-- 3. submit_answer: time and score on the server, reveal, settle on question 5
create or replace function public.submit_answer(p_run bigint, p_choice smallint)
returns table (correct_idx smallint, was_correct boolean, points int, run_score int,
               source text, reveal_note text, book_ref text, film_ref text,
               ghost_choice smallint, ghost_points int, ghost_seconds numeric,
               finished boolean, result text, rating_change int)
language plpgsql security definer set search_path = ''
as $$
declare
  v_run private.runs%rowtype;
  v_ans private.answers%rowtype;
  v_q private.questions%rowtype;
  v_ms numeric;
  v_ok boolean;
  v_pts int;
  v_duel private.duels%rowtype;
  v_ghost_score int;
begin
  select * into v_run from private.runs r
  where r.id = p_run and r.user_id = auth.user_id() and r.finished_at is null
  for update;
  if not found then raise exception 'No open run with that id'; end if;

  select * into v_ans from private.answers a
  where a.run_id = v_run.id and a.q_index = v_run.current_q and a.answered_at is null;
  if not found then raise exception 'Fetch the question first'; end if;

  select * into v_q from private.questions q where q.id = v_ans.question_id;

  -- 15 seconds plus half a second of grace for mobile data; null choice = timed out
  v_ms := extract(epoch from now() - v_ans.served_at) * 1000;
  v_ok := p_choice is not null and p_choice = v_q.correct_idx and v_ms <= 15500;
  v_pts := case when v_ok
                then 100 + round(100 * greatest(0, 15000 - v_ms) / 15000)::int
                else 0 end;

  update private.answers a
  set answered_at = now(), choice = p_choice, correct = v_ok, points = v_pts
  where a.run_id = v_run.id and a.q_index = v_run.current_q;

  update private.runs r
  set current_q = r.current_q + 1, score = r.score + v_pts,
      finished_at = case when r.current_q = 4 then now() end
  where r.id = v_run.id
  returning * into v_run;

  if v_run.finished_at is not null and v_run.ghost_run_id is not null then
    perform private.settle_duel(v_run.id);
    select * into v_duel from private.duels d where d.challenger_run_id = v_run.id;
  end if;

  return query
  select v_q.correct_idx, v_ok, v_pts, v_run.score,
         v_q.source, v_q.reveal_note, v_q.book_ref, v_q.film_ref,
         ga.choice, ga.points,
         round((extract(epoch from ga.answered_at - ga.served_at))::numeric, 1),
         v_run.finished_at is not null,
         case
           when v_run.finished_at is null then null
           when v_run.ghost_run_id is null then 'waiting'
           when v_duel.challenger_score > v_duel.ghost_score then 'win'
           when v_duel.challenger_score = v_duel.ghost_score then 'draw'
           else 'loss'
         end,
         v_duel.challenger_change
  from (select 1) one
  left join private.answers ga
    on ga.run_id = v_run.ghost_run_id and ga.q_index = v_run.current_q - 1;
end $$;

-- 4. my_duels: your last 20 runs and how each duel went
create or replace function public.my_duels()
returns table (run_id bigint, played_at timestamptz, my_score int,
               opponent_name text, opponent_score int, status text, rating_change int)
language sql stable security definer set search_path = ''
as $$
  select r.id, coalesce(r.finished_at, r.started_at), r.score,
         p.display_name,
         case when d.challenger_run_id = r.id then d.ghost_score else d.challenger_score end,
         case
           when r.finished_at is null then 'in progress'
           when d.id is null and r.finished_at < now() - interval '14 days' then 'expired'
           when d.id is null then 'waiting'
           when r.score > case when d.challenger_run_id = r.id then d.ghost_score
                               else d.challenger_score end then 'win'
           when r.score = case when d.challenger_run_id = r.id then d.ghost_score
                               else d.challenger_score end then 'draw'
           else 'loss'
         end,
         case when d.challenger_run_id = r.id then d.challenger_change else d.ghost_change end
  from private.runs r
  left join private.duels d on d.challenger_run_id = r.id or d.ghost_run_id = r.id
  left join public.players p
    on p.user_id = case when d.challenger_run_id = r.id then d.ghost_id else d.challenger_id end
  where r.user_id = auth.user_id()
  order by coalesce(d.settled_at, r.finished_at, r.started_at) desc
  limit 20;
$$;

-- 5. house_cup: points per active member since a time (default: this week,
--    Monday 00:00 Jamaica time). Pass '-infinity' for the all-time table.
create or replace function public.house_cup(p_since timestamptz default null)
returns table (house_id smallint, name text, colour text,
               points bigint, active_members bigint, cup_score numeric)
language sql stable security definer set search_path = ''
as $$
  with since as (
    select coalesce(p_since,
      date_trunc('week', now() at time zone 'America/Jamaica') at time zone 'America/Jamaica') as t
  )
  select h.id, h.name, h.colour,
         coalesce(sum(hp.points), 0),
         count(distinct hp.user_id),
         round(coalesce(sum(hp.points), 0)::numeric / nullif(count(distinct hp.user_id), 0), 1)
  from public.houses h
  left join private.house_points hp
    on hp.house_id = h.id and hp.earned_at >= (select t from since)
  group by h.id, h.name, h.colour
  order by 6 desc nulls last, 4 desc;
$$;

-- Who may call what
revoke all on function public.start_duel(), public.next_question(bigint),
  public.submit_answer(bigint, smallint), public.my_duels(),
  public.house_cup(timestamptz), private.settle_duel(bigint) from public;
grant execute on function public.start_duel(), public.next_question(bigint),
  public.submit_answer(bigint, smallint), public.my_duels() to authenticated;
grant execute on function public.house_cup(timestamptz) to authenticated, anonymous;

-- 6. my_player: the signed-in player's own row (or nothing before they pick a name)
create or replace function public.my_player()
returns setof public.players
language sql stable security definer set search_path = ''
as $$
  select * from public.players where user_id = auth.user_id();
$$;
revoke all on function public.my_player() from public;
grant execute on function public.my_player() to authenticated;
