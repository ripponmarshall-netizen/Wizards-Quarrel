-- Scheduled live rounds. Run after 01 to 07.
--
-- Every night at 8 PM Jamaica time (change it in private.round_config) everyone
-- who joins plays the same 10 questions at the same moment, with a live leaderboard.
-- Joining opens 10 minutes before the start, and late joiners can come in until
-- the third question. Each question has a 20-second slot: 15 seconds to answer,
-- then 5 seconds showing the answer. The whole round takes 200 seconds.
--
-- My defaults: rounds have their own leaderboard and don't change ratings or house
-- points, so extra accounts can't farm the cup. Guests can play and appear on it.
-- The round is created by the first visitor of the day, so no scheduler is needed.

-- ---------- schema ----------

create table private.round_config (
  id int primary key default 1 check (id = 1),
  local_hour int not null default 20 check (local_hour between 0 and 23),
  time_zone text not null default 'America/Jamaica'
);
insert into private.round_config default values;

create table private.rounds (
  id bigint generated always as identity primary key,
  starts_at timestamptz not null unique,
  question_ids bigint[] not null check (array_length(question_ids, 1) = 10),
  created_at timestamptz not null default now()
);

create table private.round_entries (
  round_id bigint not null references private.rounds(id),
  user_id text not null references public.players(user_id) on update cascade on delete cascade,
  joined_at timestamptz not null default now(),
  score int not null default 0,
  correct int not null default 0,
  primary key (round_id, user_id)
);
create index round_entries_board_idx on private.round_entries (round_id, score desc);

create table private.round_answers (
  round_id bigint not null,
  user_id text not null,
  q_index smallint not null check (q_index between 0 and 9),
  choice smallint,
  correct boolean not null,
  points int not null,
  answered_at timestamptz not null default now(),
  primary key (round_id, user_id, q_index),
  foreign key (round_id, user_id) references private.round_entries (round_id, user_id)
    on update cascade on delete cascade
);

-- ---------- the round clock ----------

-- Tonight's round (or the one showing results), created on first visit.
-- Results stay up for two hours after the round ends.
create or replace function private.current_round()
returns bigint
language plpgsql security definer set search_path = ''
as $$
declare
  v_id bigint;
  v_cfg private.round_config%rowtype;
  v_start timestamptz;
  v_ids bigint[];
begin
  select r.id into v_id from private.rounds r
  where r.starts_at <= now() + interval '10 minutes'
    and r.starts_at + interval '200 seconds' + interval '2 hours' > now()
  order by r.starts_at desc limit 1;
  if found then return v_id; end if;

  select * into v_cfg from private.round_config where id = 1;
  v_start := (date_trunc('day', now() at time zone v_cfg.time_zone)
              + make_interval(hours => v_cfg.local_hour)) at time zone v_cfg.time_zone;
  if v_start + interval '200 seconds' + interval '2 hours' <= now() then
    v_start := v_start + interval '1 day';
  end if;

  select r.id into v_id from private.rounds r where r.starts_at = v_start;
  if found then return v_id; end if;

  -- 10 questions: 3 easy, 4 medium, 3 hard
  select array_agg(x.id order by random()) into v_ids
  from (select q.id, q.difficulty,
               row_number() over (partition by q.difficulty order by random()) as n
        from private.questions q where q.active) x
  where (x.difficulty = 1 and x.n <= 3) or (x.difficulty = 2 and x.n <= 4)
     or (x.difficulty = 3 and x.n <= 3);
  if coalesce(array_length(v_ids, 1), 0) <> 10 then raise exception 'Not enough questions yet'; end if;

  insert into private.rounds (starts_at, question_ids) values (v_start, v_ids)
  on conflict (starts_at) do nothing
  returning id into v_id;
  if v_id is null then
    select r.id into v_id from private.rounds r where r.starts_at = v_start;
  end if;
  return v_id;
end $$;

-- Where a round is right now: phase, question number and seconds left
create or replace function private.round_clock(p_round bigint)
returns table (phase text, q_index smallint, in_reveal boolean, seconds_left numeric, elapsed numeric)
language sql stable security definer set search_path = ''
as $$
  with e as (
    select extract(epoch from now() - r.starts_at)::numeric as el from private.rounds r where r.id = p_round
  )
  select case when el < -600 then 'upcoming' when el < 0 then 'lobby'
              when el < 200 then 'live' else 'finished' end,
         case when el >= 0 and el < 200 then floor(el / 20)::smallint end,
         el >= 0 and el < 200 and (el - 20 * floor(el / 20)) >= 15,
         round(case when el < 0 then -el
                    when el < 200 then
                      case when (el - 20 * floor(el / 20)) < 15 then 15 - (el - 20 * floor(el / 20))
                           else 20 - (el - 20 * floor(el / 20)) end
               end, 1),
         el
  from e;
$$;

-- ---------- for one caller ----------

create or replace function private.round_info_for(v_uid text)
returns table (round_id bigint, starts_at timestamptz, server_now timestamptz, phase text,
               q_index smallint, in_reveal boolean, seconds_left numeric,
               joined boolean, players bigint, my_score int, can_join boolean)
language plpgsql security definer set search_path = ''
as $$
declare v_round bigint := private.current_round();
begin
  return query
  select r.id, r.starts_at, now(), c.phase, c.q_index, c.in_reveal, c.seconds_left,
         en.user_id is not null,
         (select count(*) from private.round_entries x where x.round_id = r.id),
         en.score,
         v_uid is not null and en.user_id is null
           and (c.phase = 'lobby' or (c.phase = 'live' and c.q_index <= 2))
  from private.rounds r
  cross join private.round_clock(r.id) c
  left join private.round_entries en on en.round_id = r.id and en.user_id = v_uid
  where r.id = v_round;
end $$;

create or replace function private.round_join_for(v_uid text)
returns void
language plpgsql security definer set search_path = ''
as $$
declare
  v_round bigint := private.current_round();
  c record;
begin
  if v_uid is null then raise exception 'Sign in or play as a guest first'; end if;
  if not exists (select 1 from public.players p where p.user_id = v_uid) then
    raise exception 'Create your player profile first';
  end if;
  select * into c from private.round_clock(v_round);
  if c.phase = 'upcoming' then raise exception 'Joining opens 10 minutes before the round starts'; end if;
  if c.phase = 'finished' or (c.phase = 'live' and c.q_index > 2) then
    raise exception 'This round has closed to new players';
  end if;
  insert into private.round_entries (round_id, user_id) values (v_round, v_uid)
  on conflict do nothing;
end $$;

-- The question on screen now. The answer is only sent once answering has closed.
create or replace function private.round_question_for(v_uid text)
returns table (q_index smallint, prompt text, options text[], source text, in_reveal boolean,
               seconds_left numeric, correct_idx smallint, my_choice smallint,
               my_points int, my_score int, answered boolean)
language plpgsql security definer set search_path = ''
as $$
declare
  v_round bigint := private.current_round();
  c record;
begin
  select * into c from private.round_clock(v_round);
  if c.phase <> 'live' then raise exception 'The round is not live'; end if;
  if not exists (select 1 from private.round_entries en
                 where en.round_id = v_round and en.user_id = v_uid) then
    raise exception 'Join the round first';
  end if;

  return query
  select c.q_index, q.prompt, q.options, q.source, c.in_reveal, c.seconds_left,
         case when c.in_reveal then q.correct_idx end,
         a.choice, case when c.in_reveal then a.points end, en.score,
         a.q_index is not null
  from private.rounds r
  join private.questions q on q.id = r.question_ids[c.q_index + 1]
  join private.round_entries en on en.round_id = r.id and en.user_id = v_uid
  left join private.round_answers a
    on a.round_id = r.id and a.user_id = v_uid and a.q_index = c.q_index
  where r.id = v_round;
end $$;

-- Lock in an answer for the current question. Correctness shows at the reveal.
create or replace function private.round_answer_for(v_uid text, p_q_index smallint, p_choice smallint)
returns boolean
language plpgsql security definer set search_path = ''
as $$
declare
  v_round bigint := private.current_round();
  c record;
  v_t numeric;
  v_ok boolean;
  v_pts int;
  v_correct smallint;
begin
  select * into c from private.round_clock(v_round);
  if c.phase <> 'live' or c.q_index <> p_q_index then raise exception 'That question has closed'; end if;
  v_t := c.elapsed - 20 * c.q_index;
  if v_t > 15.5 then raise exception 'That question has closed'; end if;
  if not exists (select 1 from private.round_entries en
                 where en.round_id = v_round and en.user_id = v_uid) then
    raise exception 'Join the round first';
  end if;

  select q.correct_idx into v_correct
  from private.rounds r join private.questions q on q.id = r.question_ids[p_q_index + 1]
  where r.id = v_round;
  v_ok := p_choice is not null and p_choice = v_correct;
  v_pts := case when v_ok then 100 + round(100 * greatest(0, 15 - v_t) / 15)::int else 0 end;

  insert into private.round_answers (round_id, user_id, q_index, choice, correct, points)
  values (v_round, v_uid, p_q_index, p_choice, v_ok, v_pts)
  on conflict do nothing;
  if not found then raise exception 'You already answered this one'; end if;

  update private.round_entries en
  set score = en.score + v_pts, correct = en.correct + v_ok::int
  where en.round_id = v_round and en.user_id = v_uid;
  return true;
end $$;

-- Top 20 of the current round, plus your own place if you're further down
create or replace function private.round_board_for(v_uid text)
returns table (place bigint, display_name text, house_id smallint, score int,
               correct int, is_me boolean, is_guest boolean)
language sql security definer set search_path = ''
as $$
  with ranked as (
    select rank() over (order by en.score desc) as place, p.display_name, p.house_id,
           en.score, en.correct, en.user_id = v_uid as is_me, p.is_guest,
           row_number() over (order by en.score desc, en.joined_at) as rn
    from private.round_entries en
    join public.players p on p.user_id = en.user_id
    where en.round_id = private.current_round()
  )
  select place, display_name, house_id, score, correct, coalesce(is_me, false), is_guest
  from ranked where rn <= 20 or is_me
  order by rn;
$$;

-- ---------- the public functions ----------

create or replace function public.round_info(p_guest_token text default null)
returns table (round_id bigint, starts_at timestamptz, server_now timestamptz, phase text,
               q_index smallint, in_reveal boolean, seconds_left numeric,
               joined boolean, players bigint, my_score int, can_join boolean)
language sql security definer set search_path = ''
as $$ select * from private.round_info_for(private.caller(p_guest_token)); $$;

create or replace function public.round_join(p_guest_token text default null)
returns void
language sql security definer set search_path = ''
as $$ select private.round_join_for(private.caller(p_guest_token)); $$;

create or replace function public.round_question(p_guest_token text default null)
returns table (q_index smallint, prompt text, options text[], source text, in_reveal boolean,
               seconds_left numeric, correct_idx smallint, my_choice smallint,
               my_points int, my_score int, answered boolean)
language sql security definer set search_path = ''
as $$ select * from private.round_question_for(private.caller(p_guest_token)); $$;

create or replace function public.round_answer(p_q_index smallint, p_choice smallint,
                                               p_guest_token text default null)
returns boolean
language sql security definer set search_path = ''
as $$ select private.round_answer_for(private.caller(p_guest_token), p_q_index, p_choice); $$;

create or replace function public.round_board(p_guest_token text default null)
returns table (place bigint, display_name text, house_id smallint, score int,
               correct int, is_me boolean, is_guest boolean)
language sql security definer set search_path = ''
as $$ select * from private.round_board_for(private.caller(p_guest_token)); $$;

-- ---------- who may call what ----------

revoke all on function private.current_round(), private.round_clock(bigint),
  private.round_info_for(text), private.round_join_for(text), private.round_question_for(text),
  private.round_answer_for(text, smallint, smallint), private.round_board_for(text) from public;
revoke all on function public.round_info(text), public.round_join(text), public.round_question(text),
  public.round_answer(smallint, smallint, text), public.round_board(text) from public;
grant execute on function public.round_info(text), public.round_join(text), public.round_question(text),
  public.round_answer(smallint, smallint, text), public.round_board(text) to authenticated, anonymous;
