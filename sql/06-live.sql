-- Live head-to-head duels. Run after 01 to 05.
--
-- Starting a duel first looks for another player who is searching right now.
-- If one is found, both get the same five fresh questions at the same time and
-- see each other's score as they go. If nobody turns up within a few seconds,
-- the site falls back to a recorded (ghost) duel as before.
--
-- No new service: the site checks in every second or two through the Data API.
-- Answers and scoring stay in these functions, exactly as for recorded duels.
--
-- Rules:
--   * Two signed-in players: a rated duel with house points, like any duel.
--   * A guest on either side: practice. No ratings, no house points; the guest's
--     own games and wins still count.
--   * Signed-in players are paired with each other before guests.
--   * Two players who have duelled 3 times in the last day aren't paired again.
--   * A live duel closes 3 minutes after it starts; questions not answered by
--     then score nothing.

-- ---------- schema ----------

create table private.live_matches (
  id bigint generated always as identity primary key,
  set_id bigint not null references private.quiz_sets(id),
  user_a text not null references public.players(user_id) on update cascade,  -- was waiting
  user_b text not null references public.players(user_id) on update cascade,  -- joined them
  rated boolean not null,
  started_at timestamptz not null default now(),
  settled_at timestamptz,
  duel_id bigint references private.duels(id)
);

-- Players looking for a live opponent right now; the site refreshes pinged_at
create table private.live_queue (
  user_id text primary key references public.players(user_id)
    on update cascade on delete cascade,
  joined_at timestamptz not null default now(),
  pinged_at timestamptz not null default now()
);

alter table private.runs add column live_match_id bigint references private.live_matches(id);
create index runs_live_match_idx on private.runs (live_match_id) where live_match_id is not null;

-- Practice matches with a guest are recorded as duels with no rating change
alter table private.duels add column rated boolean not null default true;

-- ---------- helpers ----------

-- Five questions none of these players has seen, if possible (2 easy, 2 medium, 1 hard)
create or replace function private.pick_set(p_uids text[])
returns bigint[]
language plpgsql security definer set search_path = ''
as $$
declare v_ids bigint[];
begin
  with seen as (
    select a.question_id, max(a.served_at) as last_seen
    from private.answers a
    join private.runs mr on mr.id = a.run_id
    where mr.user_id = any (p_uids)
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
      where mr.user_id = any (p_uids)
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
  return v_ids;
end $$;

-- Settle a live match once both runs are finished, or once it has run 3 minutes
create or replace function private.try_settle_live(p_match bigint)
returns void
language plpgsql security definer set search_path = ''
as $$
declare
  m private.live_matches%rowtype;
  ra private.runs%rowtype;
  rb private.runs%rowtype;
  rating_a int; rating_b int;
  house_a smallint; house_b smallint;
  sa numeric; ea numeric; da int := 0;
  pa int; pb int;
  v_duel bigint;
begin
  select * into m from private.live_matches where id = p_match for update;
  if not found or m.settled_at is not null then return; end if;

  select * into ra from private.runs where live_match_id = p_match and user_id = m.user_a;
  select * into rb from private.runs where live_match_id = p_match and user_id = m.user_b;
  if ra.finished_at is null or rb.finished_at is null then
    if m.started_at > now() - interval '3 minutes' then return; end if;
    update private.runs set finished_at = now()
    where live_match_id = p_match and finished_at is null;
    select * into ra from private.runs where id = ra.id;
    select * into rb from private.runs where id = rb.id;
  end if;

  sa := case when ra.score > rb.score then 1 when ra.score = rb.score then 0.5 else 0 end;

  -- Lock both player rows in a fixed order to avoid deadlocks
  perform 1 from public.players
  where user_id in (m.user_a, m.user_b) order by user_id for update;

  if m.rated then
    select rating, house_id into rating_a, house_a from public.players where user_id = m.user_a;
    select rating, house_id into rating_b, house_b from public.players where user_id = m.user_b;
    ea := 1 / (1 + power(10::numeric, (rating_b - rating_a) / 400.0));
    da := round(32 * (sa - ea));
    update public.players set rating = rating + da, games = games + 1,
           wins = wins + (sa = 1)::int where user_id = m.user_a;
    update public.players set rating = rating - da, games = games + 1,
           wins = wins + (sa = 0)::int where user_id = m.user_b;
  else
    -- Practice with a guest: only guests' own games and wins move
    update public.players set games = games + 1, wins = wins + (sa = 1)::int
    where user_id = m.user_a and is_guest;
    update public.players set games = games + 1, wins = wins + (sa = 0)::int
    where user_id = m.user_b and is_guest;
  end if;

  insert into private.duels (challenger_run_id, ghost_run_id, challenger_id, ghost_id,
                             challenger_score, ghost_score, challenger_change, ghost_change, rated)
  values (ra.id, rb.id, m.user_a, m.user_b, ra.score, rb.score, da, -da, m.rated)
  returning id into v_duel;

  if m.rated then
    -- House points: 10 per correct answer, plus 25 for a win or 10 for a draw
    select count(*) filter (where correct) * 10 into pa from private.answers where run_id = ra.id;
    select count(*) filter (where correct) * 10 into pb from private.answers where run_id = rb.id;
    pa := pa + case sa when 1 then 25 when 0.5 then 10 else 0 end;
    pb := pb + case sa when 0 then 25 when 0.5 then 10 else 0 end;
    insert into private.house_points (house_id, user_id, duel_id, points)
    values (house_a, m.user_a, v_duel, pa), (house_b, m.user_b, v_duel, pb);
  end if;

  update private.live_matches set settled_at = now(), duel_id = v_duel where id = p_match;
end $$;

-- What the site needs to show a live match from one player's side
create or replace function private.live_payload(p_run bigint, p_status text)
returns table (status text, run_id bigint, opponent_name text, opponent_house smallint,
               opponent_rating int, next_q smallint, rated boolean)
language sql stable security definer set search_path = ''
as $$
  select p_status, r.id, op.display_name, op.house_id, op.rating, r.current_q, m.rated
  from private.runs r
  join private.live_matches m on m.id = r.live_match_id
  join public.players op
    on op.user_id = case when m.user_a = r.user_id then m.user_b else m.user_a end
  where r.id = p_run;
$$;

-- ---------- matchmaking ----------

-- Call every second or two while searching. Returns 'matched' with the run,
-- 'searching' while waiting, or 'resume' if you have a recorded duel to finish.
create or replace function private.live_find_for(v_uid text)
returns table (status text, run_id bigint, opponent_name text, opponent_house smallint,
               opponent_rating int, next_q smallint, rated boolean)
language plpgsql security definer set search_path = ''
as $$
declare
  v_guest boolean;
  v_open private.runs%rowtype;
  v_partner text;
  v_partner_guest boolean;
  v_set bigint;
  v_match bigint;
  v_run bigint;
begin
  if v_uid is null then raise exception 'Sign in or play as a guest first'; end if;
  select p.is_guest into v_guest from public.players p where p.user_id = v_uid;
  if not found then raise exception 'Create your player profile first'; end if;

  -- One matchmaker at a time, so two players can't pair with each other twice
  perform pg_advisory_xact_lock(hashtext('wizards-quarrel-live'));

  -- Already in a duel? (Someone may have just paired with you.)
  select * into v_open from private.runs r
  where r.user_id = v_uid and r.finished_at is null
  order by r.started_at desc limit 1;
  if found then
    delete from private.live_queue q where q.user_id = v_uid;
    if v_open.live_match_id is not null then
      return query select * from private.live_payload(v_open.id, 'matched');
    else
      return query select 'resume'::text, v_open.id, null::text, null::smallint,
                          null::int, v_open.current_q, null::boolean;
    end if;
    return;
  end if;

  delete from private.live_queue q where q.pinged_at < now() - interval '10 seconds';

  select q.user_id, p.is_guest into v_partner, v_partner_guest
  from private.live_queue q
  join public.players p on p.user_id = q.user_id
  where q.user_id <> v_uid
    and q.pinged_at > now() - interval '4 seconds'
    and (select count(*) from private.duels d
         where d.settled_at > now() - interval '1 day'
           and ((d.challenger_id = v_uid and d.ghost_id = q.user_id)
             or (d.ghost_id = v_uid and d.challenger_id = q.user_id))) < 3
  order by p.is_guest, q.joined_at
  limit 1;

  if v_partner is null then
    insert into private.live_queue (user_id) values (v_uid)
    on conflict (user_id) do update set pinged_at = now();
    return query select 'searching'::text, null::bigint, null::text, null::smallint,
                        null::int, null::smallint, null::boolean;
    return;
  end if;

  delete from private.live_queue q where q.user_id in (v_uid, v_partner);
  insert into private.quiz_sets (question_ids)
  values (private.pick_set(array[v_uid, v_partner]))
  returning id into v_set;
  insert into private.live_matches (set_id, user_a, user_b, rated)
  values (v_set, v_partner, v_uid, not v_guest and not v_partner_guest)
  returning id into v_match;
  insert into private.runs (set_id, user_id, live_match_id) values (v_set, v_partner, v_match);
  insert into private.runs (set_id, user_id, live_match_id) values (v_set, v_uid, v_match)
  returning id into v_run;

  return query select * from private.live_payload(v_run, 'matched');
end $$;

-- Stop searching. If someone paired with you a moment ago, you get the match instead.
create or replace function private.live_leave_for(v_uid text)
returns table (status text, run_id bigint, opponent_name text, opponent_house smallint,
               opponent_rating int, next_q smallint, rated boolean)
language plpgsql security definer set search_path = ''
as $$
declare v_open private.runs%rowtype;
begin
  if v_uid is null then raise exception 'Sign in or play as a guest first'; end if;
  perform pg_advisory_xact_lock(hashtext('wizards-quarrel-live'));
  delete from private.live_queue q where q.user_id = v_uid;
  select * into v_open from private.runs r
  where r.user_id = v_uid and r.finished_at is null and r.live_match_id is not null
  order by r.started_at desc limit 1;
  if found then
    return query select * from private.live_payload(v_open.id, 'matched');
  else
    return query select 'left'::text, null::bigint, null::text, null::smallint,
                        null::int, null::smallint, null::boolean;
  end if;
end $$;

-- Your opponent's progress in a live duel, and the result once it's settled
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
  select p.display_name,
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
  from public.players p where p.user_id = v_other.user_id;
end $$;

-- ---------- recorded duels, updated to know about live ones ----------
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
  select v_run.id, p.display_name, p.house_id, p.rating,
         p.user_id is null, v_run.current_q
  from (select 1) one
  left join private.runs g on g.id = coalesce(v_run.ghost_run_id, v_run.practice_ghost_run_id,
    (select o.id from private.runs o
     where o.live_match_id = v_run.live_match_id and o.id <> v_run.id))
  left join public.players p on p.user_id = g.user_id;
end $$;

create or replace function private.submit_answer_for(v_uid text, p_run bigint, p_choice smallint)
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
  v_practice_score int;
  v_guest boolean;
  v_other bigint;          -- the run you're up against, if any
  v_mine int;              -- final scores once the duel is settled
  v_theirs int;
  v_change int;
  v_settled boolean := false;
begin
  select * into v_run from private.runs r
  where r.id = p_run and r.user_id = v_uid and r.finished_at is null
  for update;
  if not found then raise exception 'No open run with that id'; end if;
  select p.is_guest into v_guest from public.players p where p.user_id = v_uid;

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

  v_other := coalesce(v_run.ghost_run_id, v_run.practice_ghost_run_id,
    (select o.id from private.runs o
     where o.live_match_id = v_run.live_match_id and o.id <> v_run.id));

  if v_run.finished_at is not null and v_run.ghost_run_id is not null then
    perform private.settle_duel(v_run.id);
    select * into v_duel from private.duels d where d.challenger_run_id = v_run.id;
    v_settled := true;
    v_mine := v_duel.challenger_score; v_theirs := v_duel.ghost_score; v_change := v_duel.challenger_change;
  elsif v_run.finished_at is not null and v_run.live_match_id is not null then
    -- Live: settles once both have finished (or the match runs out of time)
    perform private.try_settle_live(v_run.live_match_id);
    select d.* into v_duel from private.live_matches m
    join private.duels d on d.id = m.duel_id where m.id = v_run.live_match_id;
    if found then
      v_settled := true;
      if v_duel.challenger_run_id = v_run.id then
        v_mine := v_duel.challenger_score; v_theirs := v_duel.ghost_score;
        v_change := case when v_duel.rated then v_duel.challenger_change end;
      else
        v_mine := v_duel.ghost_score; v_theirs := v_duel.challenger_score;
        v_change := case when v_duel.rated then v_duel.ghost_change end;
      end if;
    end if;
  elsif v_run.finished_at is not null and v_run.practice_ghost_run_id is not null then
    -- Practice: only the guest's own games and wins move. No rating, no house points.
    select g.score into v_practice_score from private.runs g where g.id = v_run.practice_ghost_run_id;
    update public.players p set games = p.games + 1,
           wins = p.wins + (v_run.score > v_practice_score)::int
    where p.user_id = v_uid;
  end if;

  return query
  select v_q.correct_idx, v_ok, v_pts, v_run.score,
         v_q.source, v_q.reveal_note, v_q.book_ref, v_q.film_ref,
         ga.choice, ga.points,
         round((extract(epoch from ga.answered_at - ga.served_at))::numeric, 1),
         v_run.finished_at is not null,
         case
           when v_run.finished_at is null then null
           when v_settled then
             case when v_mine > v_theirs then 'win'
                  when v_mine = v_theirs then 'draw'
                  else 'loss' end
           when v_run.live_match_id is not null then 'live-waiting'
           when v_run.practice_ghost_run_id is not null then
             case when v_run.score > v_practice_score then 'win'
                  when v_run.score = v_practice_score then 'draw'
                  else 'loss' end
           when v_guest then 'practice'
           else 'waiting'
         end,
         v_change
  from (select 1) one
  left join private.answers ga
    on ga.run_id = v_other and ga.answered_at is not null
   and ga.q_index = v_run.current_q - 1;
end $$;

create or replace function private.my_duels_for(v_uid text)
returns table (run_id bigint, played_at timestamptz, my_score int,
               opponent_name text, opponent_score int, status text, rating_change int)
language sql stable security definer set search_path = ''
as $$
  select r.id, coalesce(r.finished_at, r.started_at), r.score,
         coalesce(p.display_name, pp.display_name),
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
  where r.user_id = v_uid
  order by coalesce(d.settled_at, r.finished_at, r.started_at) desc
  limit 20;
$$;
-- ---------- the public functions ----------

create or replace function public.live_find(p_guest_token text default null)
returns table (status text, run_id bigint, opponent_name text, opponent_house smallint,
               opponent_rating int, next_q smallint, rated boolean)
language sql security definer set search_path = ''
as $$ select * from private.live_find_for(private.caller(p_guest_token)); $$;

create or replace function public.live_leave(p_guest_token text default null)
returns table (status text, run_id bigint, opponent_name text, opponent_house smallint,
               opponent_rating int, next_q smallint, rated boolean)
language sql security definer set search_path = ''
as $$ select * from private.live_leave_for(private.caller(p_guest_token)); $$;

create or replace function public.live_status(p_run bigint, p_guest_token text default null)
returns table (opponent_name text, opponent_answered smallint, opponent_score int,
               opponent_finished boolean, settled boolean, result text,
               my_score int, their_score int, rating_change int)
language sql security definer set search_path = ''
as $$ select * from private.live_status_for(private.caller(p_guest_token), p_run); $$;

-- ---------- who may call what ----------

revoke all on function private.pick_set(text[]), private.try_settle_live(bigint),
  private.live_payload(bigint, text), private.live_find_for(text),
  private.live_leave_for(text), private.live_status_for(text, bigint) from public;
revoke all on function public.live_find(text), public.live_leave(text),
  public.live_status(bigint, text) from public;
grant execute on function public.live_find(text), public.live_leave(text),
  public.live_status(bigint, text) to authenticated, anonymous;

-- ---------- the 3-minute limit, enforced when serving questions ----------
-- A live duel serves no new questions after its 3-minute limit: it settles
-- instead, and the empty result tells the site to show the result. Without this,
-- two slow players could finish after the limit and still have every answer count.
create or replace function private.next_question_for(v_uid text, p_run bigint)
returns table (q_index smallint, prompt text, options text[], seconds_left numeric)
language plpgsql security definer set search_path = ''
as $$
declare
  v_run private.runs%rowtype;
  v_qid bigint;
begin
  select * into v_run from private.runs r
  where r.id = p_run and r.user_id = v_uid and r.finished_at is null
  for update;
  if not found then raise exception 'No open run with that id'; end if;

  if v_run.live_match_id is not null and exists (
       select 1 from private.live_matches m
       where m.id = v_run.live_match_id and m.started_at <= now() - interval '3 minutes') then
    perform private.try_settle_live(v_run.live_match_id);
    return;
  end if;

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
