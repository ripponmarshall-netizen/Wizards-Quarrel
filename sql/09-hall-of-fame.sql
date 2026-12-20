-- Hall of Fame, name privacy and titles. Run after 01 to 08.
--
-- * Signed-in players choose whether their name shows publicly. Hidden players
--   appear as "Anonymous" with their house, in the Hall of Fame and the nightly
--   round leaderboard. Duels keep showing opponents by house only.
-- * Names are checked on the way in: 3 to 20 characters, letters, numbers,
--   spaces and . , ' - _ & only, and nothing from private.name_blocklist.
-- * Titles go by place in the Hall of Fame (rated players only, by rating):
--     1         Headmaster
--     2 to 3    Deputy Head
--     4 to 10   Prefect
--     11 to 25  Duellist
--     26 to 50  Spellwright
--     51 to 100 Apprentice
--     everyone else, and anyone before their first duel: Wand-Bearer

-- ---------- name privacy ----------

alter table public.players add column show_name boolean not null default true;
grant update (show_name) on public.players to authenticated;

-- Hidden names never leave the database: other people can't read those rows directly
alter policy players_read on public.players
  using (user_id = auth.user_id() or (not is_guest and show_name));

-- ---------- name checks ----------

-- whole_word: only blocks the word on its own, so "grape" or "Hitchcock" still pass
create table private.name_blocklist (word text primary key, whole_word boolean not null default false);
insert into private.name_blocklist (word, whole_word) values
  ('fuck', false), ('shit', false), ('cunt', false), ('nigg', false), ('bitch', false),
  ('whore', false), ('slut', false), ('hitler', false), ('pussy', false), ('bastard', false),
  ('retard', false), ('porn', false), ('penis', false), ('vagina', false), ('wank', false),
  ('twat', false), ('claat', false), ('bumbo', false), ('bombo', false),
  ('fag', true), ('rape', true), ('nazi', true), ('dick', true), ('cock', true), ('kys', true),
  ('clot', true), ('raas', true), ('rass', true), ('batty', true), ('chichi', true);

-- Letters only, lower case, with common look-alike numbers and symbols turned back into letters
create or replace function private.squash_name(p text)
returns text
language sql immutable set search_path = ''
as $$
  select regexp_replace(translate(lower(p), '0134578@$!|', 'oieastbasii'), '[^a-z]', '', 'g');
$$;

create or replace function private.check_display_name()
returns trigger
language plpgsql security definer set search_path = ''
as $$
begin
  new.display_name := regexp_replace(btrim(new.display_name), '\s+', ' ', 'g');
  if char_length(new.display_name) not between 3 and 20 then
    raise exception 'Names need 3 to 20 characters';
  end if;
  if new.display_name !~ '^[[:alpha:][:digit:] .,''&_-]+$' then
    raise exception 'Names can use letters, numbers, spaces and . , '' - _ & only';
  end if;
  if exists (select 1 from private.name_blocklist b
             where (not b.whole_word and position(b.word in private.squash_name(new.display_name)) > 0)
                or (b.whole_word and b.word in (
                      select private.squash_name(t)
                      from regexp_split_to_table(new.display_name, '[ .,''&_-]+') t))) then
    raise exception 'That name isn''t allowed. Please pick another';
  end if;
  return new;
end $$;

create trigger players_check_name
  before insert or update of display_name on public.players
  for each row execute function private.check_display_name();

-- ---------- titles and the Hall of Fame ----------

create or replace function private.title_for(p_place bigint, p_games int)
returns text
language sql immutable set search_path = ''
as $$
  select case
    when p_place is null or p_games < 1 then 'Wand-Bearer'
    when p_place = 1 then 'Headmaster'
    when p_place <= 3 then 'Deputy Head'
    when p_place <= 10 then 'Prefect'
    when p_place <= 25 then 'Duellist'
    when p_place <= 50 then 'Spellwright'
    when p_place <= 100 then 'Apprentice'
    else 'Wand-Bearer'
  end;
$$;

-- Signed-in players with at least one finished duel, best rating first
create or replace function private.ranked_players()
returns table (user_id text, place bigint, display_name text, show_name boolean,
               house_id smallint, rating int, games int, wins int)
language sql stable security definer set search_path = ''
as $$
  select p.user_id,
         row_number() over (order by p.rating desc, p.wins desc, p.created_at),
         p.display_name, p.show_name, p.house_id, p.rating, p.games, p.wins
  from public.players p
  where not p.is_guest and p.games >= 1;
$$;

create or replace function public.hall_of_fame(p_limit int default 100, p_guest_token text default null)
returns table (place bigint, name text, house_id smallint, rating int, games int, wins int,
               title text, is_me boolean)
language sql stable security definer set search_path = ''
as $$
  select r.place,
         case when r.show_name then r.display_name else 'Anonymous' end,
         r.house_id, r.rating, r.games, r.wins,
         private.title_for(r.place, r.games),
         r.user_id = private.caller(p_guest_token)
  from private.ranked_players() r
  where r.place <= least(greatest(coalesce(p_limit, 100), 1), 100)
  order by r.place;
$$;

-- Your own place and title, wherever you are
create or replace function public.my_standing(p_guest_token text default null)
returns table (place bigint, title text, ranked_players bigint)
language sql stable security definer set search_path = ''
as $$
  select r.place, private.title_for(r.place, coalesce(r.games, 0)),
         (select count(*) from private.ranked_players())
  from (select 1) one
  left join private.ranked_players() r on r.user_id = private.caller(p_guest_token);
$$;

-- ---------- the nightly round board respects hidden names ----------

create or replace function private.round_board_for(v_uid text)
returns table (place bigint, display_name text, house_id smallint, score int,
               correct int, is_me boolean, is_guest boolean)
language sql security definer set search_path = ''
as $$
  with ranked as (
    select rank() over (order by en.score desc) as place,
           case when p.show_name or p.user_id = v_uid then p.display_name else 'Anonymous' end as display_name,
           p.house_id, en.score, en.correct, en.user_id = v_uid as is_me, p.is_guest,
           row_number() over (order by en.score desc, en.joined_at) as rn
    from private.round_entries en
    join public.players p on p.user_id = en.user_id
    where en.round_id = private.current_round()
  )
  select place, display_name, house_id, score, correct, coalesce(is_me, false), is_guest
  from ranked where rn <= 20 or is_me
  order by rn;
$$;

-- ---------- who may call what ----------

revoke all on function private.squash_name(text), private.check_display_name(),
  private.title_for(bigint, int), private.ranked_players() from public;
revoke all on function public.hall_of_fame(int, text), public.my_standing(text) from public;
grant execute on function public.hall_of_fame(int, text), public.my_standing(text)
  to authenticated, anonymous;
