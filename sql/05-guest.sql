-- Guest play. Run after 01 to 04.
--
-- A guest picks a house and plays straight away, with no account.
-- Neon Auth has no anonymous-user sign-in, so the database makes the guest:
-- guest_start() returns a long random guest token once, keeps only its hash,
-- and the site stores the token in the browser. Every game function takes the
-- token as p_guest_token. A signed-in player's own session always wins over a token.
--
-- What guests can and can't do (chosen to stop farming with throwaway guests):
--   * Guests face the recorded runs of signed-in players as practice. The run is
--     not used up, nobody else's rating changes and no house earns points.
--   * Guest runs are never served as ghosts to signed-in players.
--   * Guests are hidden from the player rankings, and their flags don't count
--     towards hiding a question (a reviewer still sees them).
--   * A guest's games and wins count on their own row; their rating stays 1200.
--   * claim_guest() turns the guest into a full player after they create an
--     account: same row, same house, same duel history.

-- ---------- schema ----------

alter table public.players add column is_guest boolean not null default false;

create table private.guest_tokens (
  user_id text primary key references public.players(user_id)
    on update cascade on delete cascade,
  token_hash text not null unique,          -- sha-256 of the token, never the token
  created_at timestamptz not null default now()
);

-- A guest's practice run points at the run it faced, without using it up
alter table private.runs add column practice_ghost_run_id bigint references private.runs(id);

-- Claiming a guest changes its user_id, so every reference follows it
alter table private.runs drop constraint runs_user_id_fkey,
  add constraint runs_user_id_fkey foreign key (user_id)
    references public.players(user_id) on update cascade;
alter table private.duels drop constraint duels_challenger_id_fkey,
  add constraint duels_challenger_id_fkey foreign key (challenger_id)
    references public.players(user_id) on update cascade;
alter table private.duels drop constraint duels_ghost_id_fkey,
  add constraint duels_ghost_id_fkey foreign key (ghost_id)
    references public.players(user_id) on update cascade;
alter table private.house_points drop constraint house_points_user_id_fkey,
  add constraint house_points_user_id_fkey foreign key (user_id)
    references public.players(user_id) on update cascade;
alter table private.question_flags drop constraint question_flags_user_id_fkey,
  add constraint question_flags_user_id_fkey foreign key (user_id)
    references public.players(user_id) on update cascade;

-- Guests stay off the public player list
alter policy players_read on public.players using (not is_guest);

-- ---------- who is calling ----------

-- The signed-in player, or else the guest that owns this token, or null
create or replace function private.caller(p_guest_token text)
returns text
language sql stable security definer set search_path = ''
as $$
  select coalesce(
    auth.user_id(),
    (select t.user_id from private.guest_tokens t
     where p_guest_token is not null
       and t.token_hash = encode(sha256(convert_to(p_guest_token, 'UTF8')), 'hex')));
$$;

-- ---------- start a guest ----------

create or replace function public.guest_start(p_house smallint)
returns text
language plpgsql security definer set search_path = ''
as $$
declare
  v_token text := replace(gen_random_uuid()::text || gen_random_uuid()::text, '-', '');
  v_uid text := 'guest:' || gen_random_uuid()::text;
  v_try int := 0;
begin
  if auth.user_id() is not null then raise exception 'You are already signed in'; end if;
  if not exists (select 1 from public.houses h where h.id = p_house) then
    raise exception 'Pick a house';
  end if;
  -- A brake on scripted sign-ups: at most 100 new guests in any 10 minutes
  if (select count(*) from public.players p
      where p.is_guest and p.created_at > now() - interval '10 minutes') >= 100 then
    raise exception 'Lots of new guests right now. Try again in a few minutes, or create an account.';
  end if;

  loop
    begin
      insert into public.players (user_id, display_name, house_id, is_guest)
      values (v_uid, 'Guest ' || upper(substr(md5(random()::text), 1, 5)), p_house, true);
      exit;
    exception when unique_violation then
      v_try := v_try + 1;
      if v_try >= 5 then raise; end if;
    end;
  end loop;

  insert into private.guest_tokens (user_id, token_hash)
  values (v_uid, encode(sha256(convert_to(v_token, 'UTF8')), 'hex'));
  return v_token;
end $$;

-- ---------- the game, for one caller ----------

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
         coalesce(v_run.ghost_run_id, v_run.practice_ghost_run_id) is null, v_run.current_q
  from (select 1) one
  left join private.runs g on g.id = coalesce(v_run.ghost_run_id, v_run.practice_ghost_run_id)
  left join public.players p on p.user_id = g.user_id;
end $$;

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

  if v_run.finished_at is not null and v_run.ghost_run_id is not null then
    perform private.settle_duel(v_run.id);
    select * into v_duel from private.duels d where d.challenger_run_id = v_run.id;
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
           when v_run.ghost_run_id is not null then
             case when v_duel.challenger_score > v_duel.ghost_score then 'win'
                  when v_duel.challenger_score = v_duel.ghost_score then 'draw'
                  else 'loss' end
           when v_run.practice_ghost_run_id is not null then
             case when v_run.score > v_practice_score then 'win'
                  when v_run.score = v_practice_score then 'draw'
                  else 'loss' end
           when v_guest then 'practice'
           else 'waiting'
         end,
         v_duel.challenger_change
  from (select 1) one
  left join private.answers ga
    on ga.run_id = coalesce(v_run.ghost_run_id, v_run.practice_ghost_run_id)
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
         case when d.challenger_run_id = r.id then d.challenger_change else d.ghost_change end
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

create or replace function private.run_review_for(v_uid text, p_run bigint)
returns table (q_index smallint, prompt text, options text[], correct_idx smallint,
               my_choice smallint, flagged_by_me boolean)
language sql stable security definer set search_path = ''
as $$
  select a.q_index, q.prompt, q.options, q.correct_idx, a.choice,
         exists (select 1 from private.question_flags f
                 where f.question_id = q.id and f.user_id = r.user_id)
  from private.runs r
  join private.answers a on a.run_id = r.id
  join private.questions q on q.id = a.question_id
  where r.id = p_run and r.user_id = v_uid and r.finished_at is not null
  order by a.q_index;
$$;

-- Three open flags from different signed-in players hide the question.
-- Guest flags are kept for the reviewer but don't count towards that.
create or replace function private.flag_question_for(v_uid text, p_run bigint, p_q_index smallint,
                                                     p_reason text, p_note text)
returns table (open_flags int, hidden boolean)
language plpgsql security definer set search_path = ''
as $$
declare
  v_qid bigint;
  v_count int;
  v_hidden boolean := false;
begin
  if v_uid is null then raise exception 'Sign in or play as a guest first'; end if;
  if p_reason not in ('wrong_answer', 'unclear', 'typo', 'other') then
    raise exception 'Pick a reason';
  end if;

  select a.question_id into v_qid
  from private.runs r
  join private.answers a on a.run_id = r.id
  where r.id = p_run and r.user_id = v_uid and r.finished_at is not null
    and a.q_index = p_q_index;
  if not found then raise exception 'You can only flag questions from your own finished duels'; end if;

  insert into private.question_flags (question_id, user_id, run_id, reason, note)
  values (v_qid, v_uid, p_run, p_reason, nullif(left(btrim(coalesce(p_note, '')), 300), ''))
  on conflict (question_id, user_id) do update
    set reason = excluded.reason, note = excluded.note, run_id = excluded.run_id,
        created_at = now(), resolved_at = null, resolution = null;

  select count(*) into v_count from private.question_flags f
  join public.players fp on fp.user_id = f.user_id
  where f.question_id = v_qid and f.resolved_at is null and not fp.is_guest;

  if v_count >= 3 then
    update private.questions q set active = false where q.id = v_qid and q.active;
    v_hidden := true;
  end if;

  return query select v_count, v_hidden;
end $$;

-- ---------- the public functions ----------
-- The old signatures stay for signed-in players; the ones with p_guest_token
-- serve both guests and signed-in players (the sign-in wins over the token).

create or replace function public.start_duel()
returns table (run_id bigint, opponent_name text, opponent_house smallint,
               opponent_rating int, waiting boolean, next_q smallint)
language sql security definer set search_path = ''
as $$ select * from private.start_duel_for(auth.user_id()); $$;

create or replace function public.start_duel(p_guest_token text)
returns table (run_id bigint, opponent_name text, opponent_house smallint,
               opponent_rating int, waiting boolean, next_q smallint)
language sql security definer set search_path = ''
as $$ select * from private.start_duel_for(private.caller(p_guest_token)); $$;

create or replace function public.next_question(p_run bigint)
returns table (q_index smallint, prompt text, options text[], seconds_left numeric)
language sql security definer set search_path = ''
as $$ select * from private.next_question_for(auth.user_id(), p_run); $$;

create or replace function public.next_question(p_run bigint, p_guest_token text)
returns table (q_index smallint, prompt text, options text[], seconds_left numeric)
language sql security definer set search_path = ''
as $$ select * from private.next_question_for(private.caller(p_guest_token), p_run); $$;

create or replace function public.submit_answer(p_run bigint, p_choice smallint)
returns table (correct_idx smallint, was_correct boolean, points int, run_score int,
               source text, reveal_note text, book_ref text, film_ref text,
               ghost_choice smallint, ghost_points int, ghost_seconds numeric,
               finished boolean, result text, rating_change int)
language sql security definer set search_path = ''
as $$ select * from private.submit_answer_for(auth.user_id(), p_run, p_choice); $$;

create or replace function public.submit_answer(p_run bigint, p_choice smallint, p_guest_token text)
returns table (correct_idx smallint, was_correct boolean, points int, run_score int,
               source text, reveal_note text, book_ref text, film_ref text,
               ghost_choice smallint, ghost_points int, ghost_seconds numeric,
               finished boolean, result text, rating_change int)
language sql security definer set search_path = ''
as $$ select * from private.submit_answer_for(private.caller(p_guest_token), p_run, p_choice); $$;

create or replace function public.my_duels()
returns table (run_id bigint, played_at timestamptz, my_score int,
               opponent_name text, opponent_score int, status text, rating_change int)
language sql stable security definer set search_path = ''
as $$ select * from private.my_duels_for(auth.user_id()); $$;

create or replace function public.my_duels(p_guest_token text)
returns table (run_id bigint, played_at timestamptz, my_score int,
               opponent_name text, opponent_score int, status text, rating_change int)
language sql stable security definer set search_path = ''
as $$ select * from private.my_duels_for(private.caller(p_guest_token)); $$;

create or replace function public.my_player()
returns setof public.players
language sql stable security definer set search_path = ''
as $$ select * from public.players where user_id = auth.user_id(); $$;

create or replace function public.my_player(p_guest_token text)
returns setof public.players
language sql stable security definer set search_path = ''
as $$ select * from public.players where user_id = private.caller(p_guest_token); $$;

create or replace function public.run_review(p_run bigint)
returns table (q_index smallint, prompt text, options text[], correct_idx smallint,
               my_choice smallint, flagged_by_me boolean)
language sql stable security definer set search_path = ''
as $$ select * from private.run_review_for(auth.user_id(), p_run); $$;

create or replace function public.run_review(p_run bigint, p_guest_token text)
returns table (q_index smallint, prompt text, options text[], correct_idx smallint,
               my_choice smallint, flagged_by_me boolean)
language sql stable security definer set search_path = ''
as $$ select * from private.run_review_for(private.caller(p_guest_token), p_run); $$;

create or replace function public.flag_question(p_run bigint, p_q_index smallint,
                                                p_reason text, p_note text default null)
returns table (open_flags int, hidden boolean)
language sql security definer set search_path = ''
as $$ select * from private.flag_question_for(auth.user_id(), p_run, p_q_index, p_reason, p_note); $$;

create or replace function public.flag_question(p_run bigint, p_q_index smallint, p_reason text,
                                                p_guest_token text, p_note text default null)
returns table (open_flags int, hidden boolean)
language sql security definer set search_path = ''
as $$ select * from private.flag_question_for(private.caller(p_guest_token), p_run, p_q_index, p_reason, p_note); $$;

-- ---------- turn a guest into a full player ----------
-- Called right after the guest creates an account and is signed in.
-- Keeps the row, house, games, wins and duel history; only the id and name change.
create or replace function public.claim_guest(p_guest_token text, p_display_name text default null)
returns setof public.players
language plpgsql security definer set search_path = ''
as $$
declare
  v_uid text := auth.user_id();
  v_guest text;
begin
  if v_uid is null then raise exception 'Sign in first'; end if;
  if exists (select 1 from public.players p where p.user_id = v_uid) then
    raise exception 'This account already has a player';
  end if;
  select t.user_id into v_guest from private.guest_tokens t
  where p_guest_token is not null
    and t.token_hash = encode(sha256(convert_to(p_guest_token, 'UTF8')), 'hex');
  if not found then raise exception 'That guest could not be found'; end if;

  update public.players p
  set user_id = v_uid, is_guest = false,
      display_name = coalesce(nullif(btrim(p_display_name), ''), p.display_name)
  where p.user_id = v_guest;
  delete from private.guest_tokens t where t.user_id = v_uid;

  return query select * from public.players p where p.user_id = v_uid;
end $$;

-- ---------- who may call what ----------

revoke all on function private.caller(text), private.start_duel_for(text),
  private.next_question_for(text, bigint), private.submit_answer_for(text, bigint, smallint),
  private.my_duels_for(text), private.run_review_for(text, bigint),
  private.flag_question_for(text, bigint, smallint, text, text) from public;

revoke all on function public.guest_start(smallint), public.claim_guest(text, text),
  public.start_duel(text), public.next_question(bigint, text),
  public.submit_answer(bigint, smallint, text), public.my_duels(text),
  public.my_player(text), public.run_review(bigint, text),
  public.flag_question(bigint, smallint, text, text, text) from public;

grant execute on function public.guest_start(smallint),
  public.start_duel(text), public.next_question(bigint, text),
  public.submit_answer(bigint, smallint, text), public.my_duels(text),
  public.my_player(text), public.run_review(bigint, text),
  public.flag_question(bigint, smallint, text, text, text) to authenticated, anonymous;
grant execute on function public.claim_guest(text, text) to authenticated;
