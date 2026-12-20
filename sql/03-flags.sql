-- Flagging questions for review. Run after 01-schema.sql and 02-functions.sql.

create table private.question_flags (
  id bigint generated always as identity primary key,
  question_id bigint not null references private.questions(id),
  user_id text not null references public.players(user_id),
  run_id bigint not null references private.runs(id),
  reason text not null check (reason in ('wrong_answer', 'unclear', 'typo', 'other')),
  note text check (char_length(note) <= 300),
  created_at timestamptz not null default now(),
  resolved_at timestamptz,
  resolution text,
  unique (question_id, user_id)          -- one flag per player per question
);
create index question_flags_open_idx on private.question_flags (question_id) where resolved_at is null;

-- The five questions of one of your finished duels, with answers, for the flag panel
create or replace function public.run_review(p_run bigint)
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
  where r.id = p_run and r.user_id = auth.user_id() and r.finished_at is not null
  order by a.q_index;
$$;

-- Flag a question from one of your own finished duels.
-- Three open flags from different players hide the question from new duels.
create or replace function public.flag_question(p_run bigint, p_q_index smallint,
                                         p_reason text, p_note text default null)
returns table (open_flags int, hidden boolean)
language plpgsql security definer set search_path = ''
as $$
declare
  v_uid text := auth.user_id();
  v_qid bigint;
  v_count int;
  v_hidden boolean := false;
begin
  if v_uid is null then raise exception 'Sign in first'; end if;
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
  where f.question_id = v_qid and f.resolved_at is null;

  if v_count >= 3 then
    update private.questions q set active = false where q.id = v_qid and q.active;
    v_hidden := true;
  end if;

  return query select v_count, v_hidden;
end $$;

-- Review queue: open flags grouped by question (run in the Neon SQL Editor)
create or replace view private.flag_review as
select q.id as question_id, q.active, q.prompt, q.options,
       q.options[q.correct_idx + 1] as current_answer, q.source, q.book_ref, q.film_ref,
       count(*) as open_flags,
       string_agg(f.reason || coalesce(': ' || f.note, ''), ' | ' order by f.created_at) as reasons,
       max(f.created_at) as last_flagged
from private.question_flags f
join private.questions q on q.id = f.question_id
where f.resolved_at is null
group by q.id
order by open_flags desc, last_flagged desc;

-- Close a question's open flags; p_reactivate false keeps it out of duels
create or replace function private.resolve_flags(p_question bigint, p_resolution text,
                                         p_reactivate boolean default true)
returns int
language plpgsql set search_path = ''
as $$
declare v_n int;
begin
  update private.question_flags set resolved_at = now(), resolution = p_resolution
  where question_id = p_question and resolved_at is null;
  get diagnostics v_n = row_count;
  update private.questions set active = p_reactivate where id = p_question;
  return v_n;
end $$;

revoke all on function public.run_review(bigint), public.flag_question(bigint, smallint, text, text),
  private.resolve_flags(bigint, text, boolean) from public;
grant execute on function public.run_review(bigint), public.flag_question(bigint, smallint, text, text)
  to authenticated;
