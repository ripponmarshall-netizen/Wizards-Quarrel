# Wizard's Quarrel

An unofficial, fan-made wizarding trivia duel. Five questions, 15 seconds each. You play against another fan's recorded run (a "ghost"), the server times and scores every answer, and an Elo rating ranks you. Players also pick one of four houses, which compete in a weekly house cup.

Wizard's Quarrel is not affiliated with, endorsed by or connected to Warner Bros., J.K. Rowling or their licensees. All questions are written by fans.

## How it's built

- **Front end:** `index.html`, `style.css` and `app.js`, served by GitHub Pages. No build step.
- **Sign-in:** Neon Auth (email and password).
- **Data:** Neon Postgres through the Neon Data API. All game logic runs in Postgres functions (`sql/02-functions.sql`), so the browser never sees the answer key.
- **`vendor/neon.js`:** the official `@neon/neon-js` SDK bundled into one file, so no CDN or npm is needed.

The database URL in `app.js` is meant to be public. It contains no password. Never commit a `postgresql://` connection string to this repo.

## Database

- `sql/01-schema.sql`: tables, grants and row-level security.
- `sql/02-functions.sql`: `start_duel`, `next_question`, `submit_answer`, `my_duels`, `house_cup`, `my_player`, plus the internal `settle_duel`.
- `sql/03-flags.sql`: flagging questions for review.
- `sql/04-house-names.sql`: the four house names and colours.
- `sql/05-guest.sql`: guest play (already applied to the Neon database).
- `sql/06-live.sql`: live head-to-head duels (already applied to the Neon database).
- `sql/07-anonymous-opponents.sql`: opponents shown by house, never by name (already applied).
- `sql/08-rounds.sql`: nightly live rounds (already applied to the Neon database).
- `sql/09-hall-of-fame.sql`: Hall of Fame, titles, name privacy and name checks (already applied).

## Guest play

Anyone can pick a house and play without an account. Neon Auth has no guest sign-in, so `guest_start(house)` creates a guest player and returns a long random token once; the database keeps only its hash, and the site keeps the token in the browser. The game functions take it as `p_guest_token`. A signed-in session always wins over a token.

To stop throwaway guests gaming the rankings:

- Guests play practice duels against signed-in players' recorded runs. The run isn't used up, nobody's rating changes and no house earns points.
- Guest runs are never served to signed-in players, guests are hidden from the player rankings, and guest flags don't count towards hiding a question.
- A guest's games and wins count on their own row. Their rating stays at 1200.
- After creating an account, `claim_guest(token, name)` turns the guest into a full player with the same house and duel history.

Questions live only in the database (`private.questions`), never in this repo, because the repo is public. Add questions in the Neon SQL Editor:

```sql
insert into private.questions
  (prompt, options, correct_idx, source, book_ref, film_ref, reveal_note, difficulty)
values (
  'Your question?',
  array['Option A', 'Option B', 'Option C', 'Option D'],
  1,            -- index of the correct option, 0 to 3
  'both',       -- 'book', 'film', 'both' or 'fantastic_beasts'
  'Book 1', 'Film 1',
  null,         -- note shown after answering when the book and film differ
  2             -- difficulty 1 (easy) to 3 (hard)
);
```

After any change to tables or functions, refresh the Data API schema cache in the Neon console.

## Reviewing flagged questions

Players can flag any question at the end of a duel (wrong answer, unclear, typo or other, plus an optional note). One flag per player per question. Three open flags from different players take a question out of new duels automatically.

In the Neon console, open the SQL Editor on the `production` branch and run:

```sql
-- 1. See what's been flagged
select * from private.flag_review;

-- 2a. Fix the question (example: correct the answer to option index 2)
update private.questions set correct_idx = 2 where id = 123;

-- 2b. Then close its flags and put it back into duels
select private.resolve_flags(123, 'fixed the answer');

-- 3. Or close the flags and keep the question out of duels for good
select private.resolve_flags(123, 'removed', false);
```

## Live duels

Pressing "Start a duel" first looks for another player starting a duel at the same time. If one turns up within 3 seconds, you both get the same five fresh questions at once and see each other's score as you go. If not, the game falls back to a recorded duel as before.

- You see your opponent's house, never their player name. The database doesn't send the name. The player rankings still show names.
- No extra service: the site checks in through the Data API every second or two while searching and playing. Answers and scoring stay in the database functions.
- Two signed-in players: rated, with house points. A guest on either side: practice, with no ratings or house points.
- Signed-in players are paired with each other before guests. Two players who have duelled three times in the last day aren't paired again.
- A live duel closes three minutes after it starts. Questions not answered by then score nothing.
- Neon Realtime was considered and left out for now: it's in beta, needs a server to hold its secret, doesn't work on tables with row-level security, and turning it on permanently changes a project-wide database setting.

## Nightly live rounds

Every night at 8 PM Jamaica time, everyone who joins plays the same 10 questions at the same moment, with a live leaderboard. Joining opens 10 minutes before and stays open until the third question. Each question has 15 seconds to answer, then 5 seconds showing the answer, so a round takes just over three minutes.

- Rounds have their own leaderboard and don't change ratings or house points, so extra accounts can't farm the cup. Guests can play.
- The server keeps the clock and holds back each answer until answering closes.
- Tonight's round is created by the first visitor of the day, so no scheduler is needed.
- To change the time, run this in the Neon SQL Editor (24-hour clock): `update private.round_config set local_hour = 21;`

## Hall of Fame

The rankings tab is now the Hall of Fame: signed-in players with at least one finished duel, by rating. The top 10 show first, with the top 3 on a podium, and the top 100 are a tap away.

- Titles by place: Headmaster (1st), Deputy Head (2nd and 3rd), Prefect (to 10th), Duellist (to 25th), Spellwright (to 50th), Apprentice (to 100th), then Wand-Bearer.
- Players can change their name and choose whether it shows. A hidden name appears as "Anonymous" with the house, and the database never sends it.
- Names are 3 to 20 characters, letters, numbers, spaces and . , ' - _ & only, and are checked against `private.name_blocklist`. Add a word in the Neon SQL Editor: `insert into private.name_blocklist values ('word', false);` (use `true` to block it only as a whole word).
- Duels still show opponents by house only.
