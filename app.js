// Wizard's Quarrel front end. No build step: this file runs as-is on GitHub Pages.
// The database URL below is public by design. It holds no password: every request
// is checked by Neon Auth tokens, Postgres grants and row-level security.
import { createClient } from './vendor/neon.js';

const DB_URL = 'https://ep-withered-glade-bn23pp1h.c-10.us-east-2.aws.neon.tech/neondb';
const QUESTION_SECONDS = 15;

const db = createClient(DB_URL, { auth: { allowAnonymous: true } });

const app = document.getElementById('app');
const signOutBtn = document.getElementById('signOutBtn');

const state = {
  user: null,
  player: null,
  houses: [],
  tab: 'players',
  duel: null,
  timer: null,
};

// ---------- helpers ----------

const esc = (s) => String(s ?? '').replace(/[&<>"']/g, (c) => (
  { '&': '&amp;', '<': '&lt;', '>': '&gt;', '"': '&quot;', "'": '&#39;' }[c]
));

const errText = (e) => e?.message || e?.error?.message || e?.statusText || 'Something went wrong. Please try again.';

function friendly(message) {
  if (/players_display_name_key|duplicate key/i.test(message)) return 'That name is already taken. Try another.';
  if (/invalid.*(credentials|email or password)/i.test(message)) return 'Wrong email or password.';
  if (/Not enough questions/i.test(message)) return 'The question bank is still being filled. Try again soon.';
  return message;
}

async function rpc(name, args = {}) {
  const { data, error } = await db.rpc(name, args);
  if (error) throw new Error(error.message);
  return data;
}

async function rpcOne(name, args) {
  const data = await rpc(name, args);
  return Array.isArray(data) ? data[0] : data;
}

const houseById = (id) => state.houses.find((h) => h.id === id);

function houseLabel(id) {
  const h = houseById(id);
  if (!h) return '';
  return `<span class="swatch" style="background:${esc(h.colour)}"></span>${esc(h.name)}`;
}

function clearTimer() {
  if (state.timer) clearInterval(state.timer);
  state.timer = null;
}

function showError(where, e) {
  const box = document.getElementById(where);
  if (box) {
    box.textContent = friendly(errText(e));
    box.classList.remove('hidden');
  } else {
    app.insertAdjacentHTML('beforeend', `<div class="error">${esc(friendly(errText(e)))}</div>`);
  }
}

// ---------- start-up and routing ----------

async function boot() {
  try {
    const { data, error } = await db.from('houses').select('*').order('id');
    if (error) throw error;
    state.houses = data || [];
  } catch (e) {
    app.innerHTML = `<div class="error">Couldn't reach the game server. ${esc(errText(e))}</div>`;
    return;
  }
  try {
    const { data } = await db.auth.getSession();
    state.user = data?.user ?? null;
  } catch {
    state.user = null;
  }
  route();
}

async function route() {
  clearTimer();
  signOutBtn.classList.toggle('hidden', !state.user);
  if (!state.user) return renderSignIn();
  try {
    state.player = (await rpc('my_player'))?.[0] ?? null;
  } catch (e) {
    app.innerHTML = `<div class="error">${esc(errText(e))}</div>`;
    return;
  }
  if (!state.player) return renderProfile();
  renderLobby();
}

signOutBtn.addEventListener('click', async () => {
  try { await db.auth.signOut(); } catch { /* already signed out */ }
  state.user = null;
  state.player = null;
  route();
});

// ---------- sign in / create account ----------

function renderSignIn(mode = 'signin') {
  const creating = mode === 'create';
  app.innerHTML = `
    <section class="panel">
      <h2>${creating ? 'Create your account' : 'Sign in to duel'}</h2>
      <p class="muted">Five questions from the books and films. Beat another fan's recorded run and climb the rankings.</p>
      <form id="authForm">
        ${creating ? `<label for="name">Your name</label>
        <input id="name" autocomplete="nickname" required minlength="3" maxlength="20">` : ''}
        <label for="email">Email</label>
        <input id="email" type="email" autocomplete="email" required>
        <label for="password">Password</label>
        <input id="password" type="password" autocomplete="${creating ? 'new-password' : 'current-password'}" required minlength="8">
        <button class="btn" type="submit">${creating ? 'Create account' : 'Sign in'}</button>
      </form>
      <div id="authError" class="error hidden"></div>
      <p class="center"><button id="switchMode" class="link" type="button">
        ${creating ? 'I already have an account' : 'New here? Create an account'}</button></p>
    </section>
    <section class="panel" id="boards"></section>`;

  document.getElementById('switchMode').onclick = () => renderSignIn(creating ? 'signin' : 'create');
  document.getElementById('authForm').onsubmit = async (ev) => {
    ev.preventDefault();
    const btn = ev.target.querySelector('button');
    btn.disabled = true;
    const email = document.getElementById('email').value.trim();
    const password = document.getElementById('password').value;
    try {
      if (creating) {
        const name = document.getElementById('name').value.trim();
        await db.auth.signUp.email({ email, password, name });
      } else {
        await db.auth.signIn.email({ email, password });
      }
      const { data } = await db.auth.getSession();
      state.user = data?.user ?? null;
      if (!state.user) throw new Error('Signed in, but no session came back. Please try again.');
      route();
    } catch (e) {
      btn.disabled = false;
      showError('authError', e);
    }
  };
  renderBoards(document.getElementById('boards'));
}

// ---------- pick a name and house ----------

function renderProfile() {
  let chosen = null;
  app.innerHTML = `
    <section class="panel">
      <h2>Choose your name and house</h2>
      <p class="muted">Your house is for keeps, so choose carefully. Every duel you finish earns points for it.</p>
      <label for="displayName">Display name (3 to 20 characters)</label>
      <input id="displayName" maxlength="20" value="${esc(state.user?.name || '')}">
      <div class="houses">
        ${state.houses.map((h) => `
          <button type="button" class="house" data-id="${h.id}">
            <span class="swatch" style="background:${esc(h.colour)}"></span>${esc(h.name)}
          </button>`).join('')}
      </div>
      <button id="saveProfile" class="btn" type="button" disabled>Join the duel</button>
      <div id="profileError" class="error hidden"></div>
    </section>`;

  const save = document.getElementById('saveProfile');
  app.querySelectorAll('.house').forEach((b) => {
    b.onclick = () => {
      app.querySelectorAll('.house').forEach((x) => x.classList.remove('selected'));
      b.classList.add('selected');
      chosen = Number(b.dataset.id);
      save.disabled = false;
    };
  });
  save.onclick = async () => {
    const name = document.getElementById('displayName').value.trim();
    if (name.length < 3) return showError('profileError', new Error('Pick a name with at least 3 characters.'));
    save.disabled = true;
    const { error } = await db.from('players').insert({ display_name: name, house_id: chosen });
    if (error) {
      save.disabled = false;
      return showError('profileError', error);
    }
    route();
  };
}

// ---------- lobby ----------

function renderLobby() {
  const p = state.player;
  app.innerHTML = `
    <section class="panel">
      <h2>${esc(p.display_name)}</h2>
      <div class="muted">${houseLabel(p.house_id)}</div>
      <div class="stats">
        <div class="stat"><b>${p.rating}</b><span>Rating</span></div>
        <div class="stat"><b>${p.games}</b><span>Duels</span></div>
        <div class="stat"><b>${p.wins}</b><span>Wins</span></div>
      </div>
      <button id="duelBtn" class="btn" type="button">Start a duel</button>
      <div id="lobbyError" class="error hidden"></div>
    </section>
    <section class="panel" id="boards"></section>`;
  document.getElementById('duelBtn').onclick = startDuel;
  renderBoards(document.getElementById('boards'));
}

async function renderBoards(el) {
  const tabs = [['players', 'Players'], ['cup', 'House cup']];
  if (state.user) tabs.push(['mine', 'My duels']);
  if (!tabs.some(([k]) => k === state.tab)) state.tab = 'players';

  el.innerHTML = `
    <div class="tabs">${tabs.map(([k, label]) =>
      `<button type="button" class="tab ${state.tab === k ? 'active' : ''}" data-tab="${k}">${label}</button>`).join('')}
    </div>
    <div id="boardBody"><p class="muted">Loading…</p></div>`;
  el.querySelectorAll('.tab').forEach((b) => {
    b.onclick = () => { state.tab = b.dataset.tab; renderBoards(el); };
  });

  const body = el.querySelector('#boardBody');
  try {
    if (state.tab === 'players') body.innerHTML = await playersTable();
    if (state.tab === 'cup') body.innerHTML = await cupTables();
    if (state.tab === 'mine') body.innerHTML = await myDuelsTable();
  } catch (e) {
    body.innerHTML = `<div class="error">${esc(errText(e))}</div>`;
  }
}

async function playersTable() {
  const { data, error } = await db.from('players')
    .select('display_name, house_id, rating, games, wins')
    .gte('games', 1)
    .order('rating', { ascending: false })
    .limit(50);
  if (error) throw error;
  if (!data.length) return '<p class="muted">No finished duels yet. Be the first on the board.</p>';
  return `<table>
    <tr><th>#</th><th>Player</th><th class="num">Rating</th><th class="num">W/D</th></tr>
    ${data.map((r, i) => `<tr>
      <td>${i + 1}</td>
      <td>${esc(r.display_name)}<br><small class="muted">${houseLabel(r.house_id)}${r.games < 5 ? ' · provisional' : ''}</small></td>
      <td class="num">${r.rating}</td>
      <td class="num">${r.wins}/${r.games}</td>
    </tr>`).join('')}
  </table>
  <p class="muted"><small>Ratings count as settled after five duels.</small></p>`;
}

async function cupTables() {
  const week = await rpc('house_cup');
  const allTime = await rpc('house_cup', { p_since: '-infinity' });
  const table = (rows, scoreLabel, scoreKey) => `<table>
    <tr><th>House</th><th class="num">${scoreLabel}</th><th class="num">Points</th><th class="num">Players</th></tr>
    ${rows.map((r) => `<tr>
      <td><span class="swatch" style="background:${esc(r.colour)}"></span>${esc(r.name)}</td>
      <td class="num">${r[scoreKey] ?? '–'}</td>
      <td class="num">${r.points}</td>
      <td class="num">${r.active_members}</td>
    </tr>`).join('')}
  </table>`;
  const allTimeSorted = [...allTime].sort((a, b) => Number(b.points) - Number(a.points));
  return `<h3>This week (resets Monday, Jamaica time)</h3>
    ${table(week, 'Per player', 'cup_score')}
    <p class="muted"><small>The weekly cup ranks houses by points per active player, so a small house can win.</small></p>
    <h3>All time</h3>
    ${table(allTimeSorted, 'Per player', 'cup_score')}`;
}

async function myDuelsTable() {
  const rows = await rpc('my_duels');
  if (!rows.length) return '<p class="muted">No duels yet.</p>';
  const label = { win: 'Won', loss: 'Lost', draw: 'Draw', waiting: 'Waiting for a challenger', expired: 'Expired', 'in progress': 'In progress' };
  return `<table>
    <tr><th>Opponent</th><th class="num">Score</th><th>Result</th></tr>
    ${rows.map((r) => `<tr>
      <td>${r.opponent_name ? esc(r.opponent_name) : '<span class="muted">–</span>'}</td>
      <td class="num">${r.my_score}${r.opponent_score != null ? ` – ${r.opponent_score}` : ''}</td>
      <td>${label[r.status] || esc(r.status)}${r.rating_change != null ? ` <small class="muted">(${r.rating_change > 0 ? '+' : ''}${r.rating_change})</small>` : ''}</td>
    </tr>`).join('')}
  </table>`;
}

// ---------- the duel ----------

async function startDuel() {
  const btn = document.getElementById('duelBtn');
  if (btn) btn.disabled = true;
  try {
    const d = await rpcOne('start_duel');
    state.duel = {
      run: d.run_id,
      opponent: d.waiting ? null : { name: d.opponent_name, house: d.opponent_house, rating: d.opponent_rating },
      q: d.next_q,
      myTotal: 0,
      ghostTotal: 0,
    };
    renderDuelIntro(d.next_q > 0);
  } catch (e) {
    if (btn) btn.disabled = false;
    showError('lobbyError', e);
  }
}

function renderDuelIntro(resumed) {
  const o = state.duel.opponent;
  app.innerHTML = `
    <section class="panel">
      <h2>${resumed ? 'Back to your duel' : 'Duel ready'}</h2>
      ${o
        ? `<p>You're up against <b>${esc(o.name)}</b> (${houseLabel(o.house)}, rating ${o.rating}). You'll see their answers and times as you go.</p>`
        : `<p>No one is waiting right now, so you'll set the run. The next player to take you on sees your answers, and your result appears under My duels.</p>`}
      <p class="muted">Five questions, ${QUESTION_SECONDS} seconds each. Faster correct answers score more.</p>
      ${resumed ? `<p class="muted">You're on question ${state.duel.q + 1} of 5. The clock kept running while you were away.</p>` : ''}
      <button id="beginBtn" class="btn" type="button">${resumed ? 'Carry on' : 'Begin'}</button>
    </section>`;
  document.getElementById('beginBtn').onclick = askQuestion;
}

async function askQuestion() {
  clearTimer();
  let q;
  try {
    q = await rpcOne('next_question', { p_run: state.duel.run });
  } catch (e) {
    return showError(null, e);
  }
  state.duel.current = q;
  let answered = false;

  app.innerHTML = `
    <section class="panel">
      <div class="progress"><span>Question ${q.q_index + 1} of 5</span><span id="secs"></span></div>
      <div class="timer" id="timerBar"><div></div></div>
      <p class="prompt">${esc(q.prompt)}</p>
      ${q.options.map((opt, i) => `<button type="button" class="option" data-i="${i}">${esc(opt)}</button>`).join('')}
    </section>`;

  const bar = document.querySelector('#timerBar');
  const fill = bar.querySelector('div');
  const secs = document.getElementById('secs');
  const deadline = Date.now() + Number(q.seconds_left) * 1000;

  const tick = () => {
    const left = Math.max(0, (deadline - Date.now()) / 1000);
    fill.style.width = `${(left / QUESTION_SECONDS) * 100}%`;
    bar.classList.toggle('low', left < 5);
    secs.textContent = `${Math.ceil(left)}s`;
    if (left <= 0 && !answered) choose(null);
  };

  async function choose(choice) {
    if (answered) return;
    answered = true;
    clearTimer();
    app.querySelectorAll('.option').forEach((b) => { b.disabled = true; });
    try {
      const res = await rpcOne('submit_answer', { p_run: state.duel.run, p_choice: choice });
      renderReveal(q, choice, res);
    } catch (e) {
      showError(null, e);
    }
  }

  app.querySelectorAll('.option').forEach((b) => {
    b.onclick = () => choose(Number(b.dataset.i));
  });
  tick();
  state.timer = setInterval(tick, 200);
}

function renderReveal(q, choice, res) {
  state.duel.myTotal = res.run_score;
  state.duel.ghostTotal += res.ghost_points || 0;
  const o = state.duel.opponent;
  const tagText = { book: 'Book', film: 'Film', both: 'Book and film', fantastic_beasts: 'Fantastic Beasts' }[res.source] || res.source;
  const refs = [res.book_ref, res.film_ref].filter(Boolean).join(' · ');

  let verdict;
  if (res.was_correct) verdict = `<p class="verdict good">Correct! +${res.points}</p>`;
  else if (choice === null) verdict = '<p class="verdict bad">Out of time</p>';
  else verdict = '<p class="verdict bad">Not quite</p>';

  let ghostLine = '';
  if (o) {
    const ghostPick = res.ghost_choice == null ? 'ran out of time' : `picked "${esc(q.options[res.ghost_choice])}"`;
    const ghostTime = res.ghost_seconds != null && res.ghost_choice != null ? ` in ${res.ghost_seconds}s` : '';
    ghostLine = `<p class="muted">${esc(o.name)} ${ghostPick}${ghostTime} for ${res.ghost_points || 0} points.</p>`;
  }

  app.innerHTML = `
    <section class="panel">
      <div class="progress"><span>Question ${q.q_index + 1} of 5</span><span class="tag">${esc(tagText)}</span></div>
      <p class="prompt" style="margin-top:12px">${esc(q.prompt)}</p>
      ${q.options.map((opt, i) => {
        const cls = i === res.correct_idx ? 'correct' : (i === choice ? 'wrong' : '');
        return `<button type="button" class="option ${cls}" disabled>${esc(opt)}</button>`;
      }).join('')}
      <div style="margin-top:14px">${verdict}</div>
      ${res.reveal_note ? `<div class="note">${esc(res.reveal_note)}</div>` : ''}
      ${refs ? `<p class="muted"><small>${esc(refs)}</small></p>` : ''}
      ${ghostLine}
      <div class="score-line"><span>You</span><b>${state.duel.myTotal}</b></div>
      ${o ? `<div class="score-line"><span>${esc(o.name)}</span><b>${state.duel.ghostTotal}</b></div>` : ''}
      <button id="nextBtn" class="btn" type="button">${res.finished ? 'See the result' : 'Next question'}</button>
    </section>`;
  document.getElementById('nextBtn').onclick = () => (res.finished ? renderResult(res) : askQuestion());
}

async function renderResult(res) {
  const o = state.duel.opponent;
  let headline;
  if (res.result === 'waiting') headline = 'Your run is saved';
  else if (res.result === 'win') headline = 'You won the duel!';
  else if (res.result === 'draw') headline = "It's a draw";
  else headline = 'You lost this one';

  const change = res.rating_change;
  app.innerHTML = `
    <section class="panel center">
      <h2>${headline}</h2>
      <div class="score-line"><span>You</span><b>${res.run_score}</b></div>
      ${o ? `<div class="score-line"><span>${esc(o.name)}</span><b>${state.duel.ghostTotal}</b></div>` : ''}
      ${change != null ? `<p class="verdict ${change >= 0 ? 'good' : 'bad'}">Rating ${change > 0 ? '+' : ''}${change}</p>` : ''}
      ${res.result === 'waiting'
        ? '<p class="muted">The next player to duel you will play these same five questions against your answers. Check My duels for the result.</p>'
        : '<p class="muted">House points have gone to both houses.</p>'}
      <button id="againBtn" class="btn" type="button">Duel again</button>
      <button id="backBtn" class="btn secondary" type="button">Back to the lobby</button>
    </section>
    <section class="panel" id="flagPanel"></section>`;
  const runId = state.duel.run;
  state.duel = null;
  renderFlagPanel(document.getElementById('flagPanel'), runId);
  document.getElementById('backBtn').onclick = route;
  document.getElementById('againBtn').onclick = async () => {
    await route();
    startDuel();
  };
}

// ---------- flag a question for review ----------

const FLAG_REASONS = [
  ['wrong_answer', 'Wrong answer'],
  ['unclear', 'Unclear'],
  ['typo', 'Typo'],
  ['other', 'Other'],
];

async function renderFlagPanel(el, runId) {
  el.innerHTML = '<h3>Something off with a question?</h3><p class="muted">Loading this duel’s questions…</p>';
  let rows;
  try {
    rows = await rpc('run_review', { p_run: runId });
  } catch (e) {
    el.innerHTML = `<div class="error">${esc(errText(e))}</div>`;
    return;
  }
  el.innerHTML = `
    <h3>Something off with a question?</h3>
    <p class="muted"><small>Flag it and it goes to review. A question flagged by three players is taken out of new duels until it's checked.</small></p>
    ${rows.map((r) => `
      <div class="flag-row" data-q="${r.q_index}">
        <p class="flag-q">${r.q_index + 1}. ${esc(r.prompt)}<br>
          <small class="muted">Answer: ${esc(r.options[r.correct_idx])}</small></p>
        <div class="flag-action">${r.flagged_by_me
          ? '<span class="muted"><small>You flagged this</small></span>'
          : '<button type="button" class="link flag-open">Flag</button>'}</div>
      </div>`).join('')}`;

  el.querySelectorAll('.flag-open').forEach((btn) => {
    btn.onclick = () => {
      const row = btn.closest('.flag-row');
      const qIndex = Number(row.dataset.q);
      const box = row.querySelector('.flag-action');
      let reason = null;
      box.innerHTML = `
        <div class="chips">${FLAG_REASONS.map(([k, label]) =>
          `<button type="button" class="chip" data-r="${k}">${label}</button>`).join('')}</div>
        <input class="flag-note" maxlength="300" placeholder="What's wrong? (optional)">
        <button type="button" class="btn secondary flag-send" disabled>Send flag</button>
        <div class="error hidden flag-err"></div>`;
      const send = box.querySelector('.flag-send');
      box.querySelectorAll('.chip').forEach((c) => {
        c.onclick = () => {
          box.querySelectorAll('.chip').forEach((x) => x.classList.remove('selected'));
          c.classList.add('selected');
          reason = c.dataset.r;
          send.disabled = false;
        };
      });
      send.onclick = async () => {
        send.disabled = true;
        try {
          await rpc('flag_question', {
            p_run: runId,
            p_q_index: qIndex,
            p_reason: reason,
            p_note: box.querySelector('.flag-note').value.trim() || null,
          });
          box.innerHTML = '<span class="muted"><small>Thanks, flagged for review</small></span>';
        } catch (e) {
          send.disabled = false;
          const err = box.querySelector('.flag-err');
          err.textContent = friendly(errText(e));
          err.classList.remove('hidden');
        }
      };
    };
  });
}

boot();
