create schema if not exists private;

-- Houses (original names; each echoes a colour pair)
create table public.houses (
  id smallint primary key,
  name text not null unique,
  colour text not null
);
insert into public.houses values
  (1, 'Scarletfire', '#c8323a'), (2, 'Cobaltquill', '#2f5fb3'),
  (3, 'Jadevane', '#2e8b57'), (4, 'Ambergrove', '#e8c23a');

-- One row per signed-in player; house is fixed once chosen
create table public.players (
  user_id text primary key default auth.user_id(),
  display_name text not null unique check (char_length(display_name) between 3 and 20),
  house_id smallint not null references public.houses(id),
  rating int not null default 1200,
  games int not null default 0,
  wins int not null default 0,
  created_at timestamptz not null default now()
);

-- Answer key: never exposed to the API
create table private.questions (
  id bigint generated always as identity primary key,
  prompt text not null,
  options text[] not null check (array_length(options, 1) = 4),
  correct_idx smallint not null check (correct_idx between 0 and 3),
  source text not null check (source in ('book', 'film', 'both', 'fantastic_beasts')),
  book_ref text,      -- e.g. 'Book 3, ch. 21'
  film_ref text,      -- e.g. 'Film 3'
  reveal_note text,   -- required when book and film differ
  difficulty smallint not null default 2 check (difficulty between 1 and 3),
  active boolean not null default true
);
create unique index questions_prompt_key on private.questions (lower(prompt));

-- The 5 questions both sides of a duel answer
create table private.quiz_sets (
  id bigint generated always as identity primary key,
  question_ids bigint[] not null check (array_length(question_ids, 1) = 5),
  created_at timestamptz not null default now()
);

-- One attempt at a set; a finished run nobody has challenged yet is a ghost
create table private.runs (
  id bigint generated always as identity primary key,
  set_id bigint not null references private.quiz_sets(id),
  user_id text not null references public.players(user_id),
  ghost_run_id bigint unique references private.runs(id), -- null: you started the set
  current_q smallint not null default 0,
  score int not null default 0,
  started_at timestamptz not null default now(),
  finished_at timestamptz
);
create index runs_user_idx on private.runs (user_id, started_at desc);
create index runs_ghost_pool_idx on private.runs (finished_at) where finished_at is not null;

-- Server-timed answers
create table private.answers (
  run_id bigint references private.runs(id),
  q_index smallint check (q_index between 0 and 4),
  question_id bigint not null references private.questions(id),
  served_at timestamptz not null default now(),
  answered_at timestamptz,
  choice smallint,
  correct boolean,
  points int,
  primary key (run_id, q_index)
);

-- One row per settled duel (challenger run vs ghost run)
create table private.duels (
  id bigint generated always as identity primary key,
  challenger_run_id bigint not null unique references private.runs(id),
  ghost_run_id bigint not null unique references private.runs(id),
  challenger_id text not null references public.players(user_id),
  ghost_id text not null references public.players(user_id),
  challenger_score int not null,
  ghost_score int not null,
  challenger_change int not null,
  ghost_change int not null,
  settled_at timestamptz not null default now()
);

-- House cup ledger
create table private.house_points (
  id bigint generated always as identity primary key,
  house_id smallint not null references public.houses(id),
  user_id text not null references public.players(user_id),
  duel_id bigint not null references private.duels(id),
  points int not null,
  earned_at timestamptz not null default now()
);
create index house_points_time_idx on private.house_points (earned_at);

-- Grants and row-level security
grant usage on schema public to authenticated, anonymous;
grant select on public.houses, public.players to authenticated, anonymous;
grant insert (display_name, house_id) on public.players to authenticated;
grant update (display_name) on public.players to authenticated;

alter table public.houses enable row level security;
alter table public.players enable row level security;
create policy houses_read on public.houses
  for select to authenticated, anonymous using (true);
create policy players_read on public.players
  for select to authenticated, anonymous using (true);
create policy players_insert_self on public.players
  for insert to authenticated with check (user_id = auth.user_id());
create policy players_rename_self on public.players
  for update to authenticated
  using (user_id = auth.user_id()) with check (user_id = auth.user_id());
