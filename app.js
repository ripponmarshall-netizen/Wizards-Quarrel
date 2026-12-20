// Wizard's Quarrel front end. No build step: this file runs as-is on GitHub Pages.
// The database URL below is public by design. It holds no password: every request
// is checked by Neon Auth tokens, Postgres grants and row-level security.
import { createClient } from './vendor/neon.js';

const DB_URL = 'https://ep-withered-glade-bn23pp1h.c-10.us-east-2.aws.neon.tech/neondb';
const QUESTION_SECONDS = 15;
const QUESTIONS_PER_DUEL = 5;
const RING_CIRCUMFERENCE = 2 * Math.PI * 56;
const LIVE_SEARCH_SECONDS = 3;    // how long to look for a live opponent before a recorded duel
const LIVE_POLL_MS = 1000;

const db = createClient(DB_URL, { auth: { allowAnonymous: true } });
const GUEST_KEY = 'wq_guest_token';

const app = document.getElementById('app');
const signOutBtn = document.getElementById('signOutBtn');

const state = {
  user: null,
  player: null,
  guestToken: readGuestToken(),
  houses: [],
  tab: 'players',
  hallAll: false,   // Hall of Fame: false shows the top 10, true the top 100
  duel: null,
  timer: null,
  introTimer: null,
  livePoll: null,
  searchId: 0,
};

// Look of each house, by house id. Names come from the houses table. Each house has
// two colours: a main colour and a second colour, picked to read well on the dark
// background. The database keeps only the main colour.
const HOUSE_LOOK = {
  1: { colour: '#d23a3f', second: '#e8b84a', blurb: 'Brave, bold and first to answer.',
    path: 'M12 3c2 4 6 6 6 11a6 6 0 0 1-12 0c0-3 2-5 3-7 1 2 2 3 3 3 0-3-1-5 0-7z' },
  2: { colour: '#2f62c4', second: '#c98f52', blurb: 'Sharp, curious and well read.',
    path: 'M20 4c-6 1-11 5-13 12l-1 4 4-1c7-2 11-7 12-13zM6 18l7-7' },
  3: { colour: '#2f9a63', second: '#c9ced6', blurb: 'Cunning, ambitious and quick to adapt.',
    path: 'M12 22V9M12 9l7-3-7-3M9 22h6M7 14h10' },
  4: { colour: '#f0c63a', second: '#141414', blurb: 'Loyal, patient and hard to rattle.',
    path: 'M12 21c0-6 0-10 6-15-8 0-12 4-12 9 0 3 2 5 6 6zM12 21c-1-4-3-7-6-9' },
};
const STAR_PATH = 'M12 3l2.6 5.6 6.1.7-4.5 4.2 1.2 6L12 16.6 6.6 19.5l1.2-6L3.3 9.3l6.1-.7z';
const WANDS_PATH = 'M4 20L16 8M20 20L8 8M16 8l1-4 3 3-4 1M8 8L7 4 4 7l4 1';

// ---------- helpers ----------

// ---------- guest play ----------
// A guest gets a long random token from the server once. It lives only in this
// browser and stands in for a sign-in on every game call. Losing it loses the guest.

function readGuestToken() {
  try { return localStorage.getItem(GUEST_KEY); } catch { return null; }
}

function setGuestToken(token) {
  state.guestToken = token || null;
  try {
    if (token) localStorage.setItem(GUEST_KEY, token);
    else localStorage.removeItem(GUEST_KEY);
  } catch { /* private browsing: the guest lasts for this visit only */ }
}

const isGuest = () => !state.user && !!state.guestToken;

// Adds the guest token to a game call when playing as a guest
const withGuest = (args = {}) => (isGuest() ? { ...args, p_guest_token: state.guestToken } : args);

const esc = (s) => String(s ?? '').replace(/[&<>"']/g, (c) => (
  { '&': '&amp;', '<': '&lt;', '>': '&gt;', '"': '&quot;', "'": '&#39;' }[c]
));

const errText = (e) => e?.message || e?.error?.message || e?.statusText || 'Something went wrong. Please try again.';

function friendly(message) {
  if (/players_display_name_key|duplicate key/i.test(message)) return 'That name is already taken. Try another.';
  if (/invalid.*(credentials|email or password)/i.test(message)) return 'Wrong email or password.';
  if (/Not enough questions/i.test(message)) return 'The question bank is still being filled. Try again soon.';
  if (/Sign in or play as a guest first/i.test(message)) return 'Your guest session has ended. Play as a guest again or sign in.';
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

const houseById = (id) => state.houses.find((h) => h.id === Number(id));

function houseColour(id, fallback) {
  return HOUSE_LOOK[id]?.colour || fallback || houseById(id)?.colour || '#7d7699';
}

function sigil(id, size = 24, colour) {
  const path = HOUSE_LOOK[id]?.path || STAR_PATH;
  return `<svg class="sigil" width="${size}" height="${size}" viewBox="0 0 24 24" fill="none"
    stroke="${esc(colour || houseColour(id))}" stroke-width="1.6" stroke-linecap="round"
    stroke-linejoin="round" aria-hidden="true"><path d="${path}"></path></svg>`;
}

const houseSecond = (id) => HOUSE_LOOK[id]?.second || houseColour(id);

// A small round mark split into the house's two colours.
const dot = (id, fallback) => `<span class="dot" style="--c1:${esc(houseColour(id, fallback))};--c2:${esc(houseSecond(id))}"></span>`;

// The house sigil on a disc: main colour behind, second colour for the sigil.
function badge(id, size = 40) {
  return `<span class="badge" style="width:${size}px;height:${size}px;--c1:${esc(houseColour(id))};--c2:${esc(houseSecond(id))}">
    ${sigil(id, Math.round(size * 0.6), houseSecond(id))}</span>`;
}

const fmt = (n) => Number(n ?? 0).toLocaleString('en-GB');

function ordinal(n) {
  const s = ['th', 'st', 'nd', 'rd'];
  const v = n % 100;
  return n + (s[(v - 20) % 10] || s[v] || s[0]);
}

function clearTimer() {
  if (state.timer) clearInterval(state.timer);
  if (state.introTimer) clearTimeout(state.introTimer);
  state.timer = null;
  state.introTimer = null;
}

function stopLivePoll() {
  if (state.livePoll) clearInterval(state.livePoll);
  state.livePoll = null;
}

const sleep = (ms) => new Promise((resolve) => { setTimeout(resolve, ms); });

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
  stopLivePoll();
  state.searchId += 1;   // stops any live search still running
  window.scrollTo(0, 0);
  signOutBtn.classList.toggle('hidden', !state.user);
  if (!state.user && !state.guestToken) return renderSignIn();
  try {
    state.player = (await rpc('my_player', withGuest()))?.[0] ?? null;
  } catch (e) {
    app.innerHTML = `<div class="error">${esc(errText(e))}</div>`;
    return;
  }

  if (!state.user) {
    // Guest: a token the server no longer knows means the guest is gone
    if (!state.player) {
      setGuestToken(null);
      return renderSignIn();
    }
    return renderLobby();
  }

  if (state.player) {
    // Signed in to an account that already plays: the guest isn't needed any more
    if (state.guestToken) setGuestToken(null);
    return renderLobby();
  }
  // A new account made while playing as a guest takes over the guest's player
  if (state.guestToken) return claimGuest(state.user?.name);
  renderProfile();
}

async function claimGuest(name) {
  try {
    state.player = (await rpc('claim_guest', { p_guest_token: state.guestToken, p_display_name: name || null }))?.[0] ?? null;
    setGuestToken(null);
    return route();
  } catch (e) {
    const message = errText(e);
    if (/could not be found/i.test(message)) {
      setGuestToken(null);
      return renderProfile();
    }
    return renderClaimName(friendly(message));
  }
}

// Shown when the name from sign-up is taken: pick another, keep the guest's history
function renderClaimName(problem) {
  app.innerHTML = `
    <section class="stack">
      <span class="eyebrow">Almost there</span>
      <h1 class="page-title">Pick your player name</h1>
      <p class="muted">Your account is ready. Your guest duels, house and wins come with you.</p>
    </section>
    <div>
      <label for="claimName">Display name, 3 to 20 characters</label>
      <input id="claimName" maxlength="20" value="${esc(state.user?.name || '')}">
    </div>
    <button id="claimBtn" class="btn" type="button">Save my progress</button>
    <div id="claimError" class="error ${problem ? '' : 'hidden'}">${esc(problem || '')}</div>`;
  document.getElementById('claimBtn').onclick = (ev) => {
    const name = document.getElementById('claimName').value.trim();
    if (name.length < 3) return showError('claimError', new Error('Pick a name with at least 3 characters.'));
    ev.target.disabled = true;
    claimGuest(name);
  };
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
  const saving = !!state.guestToken;
  app.innerHTML = `
    ${saving ? `<section class="stack">
      <span class="eyebrow">Save your progress</span>
      <p class="muted">Create an account and your guest duels, house and wins come with you. Signing in to an account you already have keeps that account's player instead.</p>
    </section>` : `<section class="hero">
      <div class="sigils">${[1, 2, 3, 4].map((id) => badge(id, 40)).join('')}</div>
      <h1>Wizard's Quarrel</h1>
      <p>Five questions, fifteen seconds each. Beat another fan's recorded run and climb the rankings.</p>
    </section>`}
    <section class="panel stack">
      <div class="seg" role="group" aria-label="Sign in or create an account">
        <button type="button" class="${creating ? '' : 'active'}" data-mode="signin" aria-pressed="${!creating}">Sign in</button>
        <button type="button" class="${creating ? 'active' : ''}" data-mode="create" aria-pressed="${creating}">Create account</button>
      </div>
      <form id="authForm" class="stack">
        ${creating ? `<div><label for="name">Your name</label>
        <input id="name" autocomplete="nickname" required minlength="3" maxlength="20"></div>` : ''}
        <div><label for="email">Email</label>
        <input id="email" type="email" autocomplete="email" placeholder="you@example.com" required></div>
        <div><label for="password">Password</label>
        <input id="password" type="password" autocomplete="${creating ? 'new-password' : 'current-password'}" placeholder="At least 8 characters" required minlength="8"></div>
        <button class="btn" type="submit">${creating ? 'Create account' : 'Sign in to duel'}</button>
      </form>
      <div id="authError" class="error hidden"></div>
    </section>
    ${saving
      ? '<button id="backToGame" class="btn secondary" type="button">Back to the game</button>'
      : `<section class="stack">
      <button id="guestBtn" class="btn secondary" type="button">Play as a guest</button>
      <p class="muted small center">Pick a house and play now. Guest duels are practice: no rating, no house points, and they stay on this device until you save them with an account.</p>
    </section>`}
    <section class="stack" id="boards"></section>`;
  if (saving) document.getElementById('backToGame').onclick = route;
  else document.getElementById('guestBtn').onclick = () => renderProfile('guest');

  app.querySelectorAll('[data-mode]').forEach((b) => {
    b.onclick = () => { if (b.dataset.mode !== mode) renderSignIn(b.dataset.mode); };
  });
  document.getElementById('authForm').onsubmit = async (ev) => {
    ev.preventDefault();
    const btn = ev.target.querySelector('button[type="submit"]');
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

function renderProfile(mode = 'account') {
  const guest = mode === 'guest';
  let chosen = null;
  app.innerHTML = `
    <section class="stack">
      <span class="eyebrow">${guest ? 'Play as a guest' : 'One last step'}</span>
      <h1 class="page-title">${guest ? 'Choose your house' : 'Choose your name and house'}</h1>
      <p class="muted">${guest
        ? 'Your house is for keeps, even if you make an account later. Guest duels earn it points once you save your progress.'
        : 'Your house is for keeps. Every duel you finish earns it points in the weekly cup.'}</p>
    </section>
    ${guest ? '' : `<div>
      <label for="displayName">Display name, 3 to 20 characters</label>
      <input id="displayName" maxlength="20" value="${esc(state.user?.name || '')}">
    </div>`}
    <div class="houses">
      ${state.houses.map((h) => `
        <button type="button" class="house" data-id="${h.id}" aria-pressed="false"
          style="--house:${esc(houseColour(h.id, h.colour))};--house-2:${esc(houseSecond(h.id))}">
          ${badge(h.id, 48)}
          <span class="name">${esc(h.name)}</span>
          ${HOUSE_LOOK[h.id]?.blurb ? `<span class="blurb">${esc(HOUSE_LOOK[h.id].blurb)}</span>` : ''}
        </button>`).join('')}
    </div>
    <button id="saveProfile" class="btn" type="button" disabled>Pick a house to join</button>
    ${guest ? '<button id="backBtn" class="btn secondary" type="button">Back</button>' : ''}
    <div id="profileError" class="error hidden"></div>`;
  if (guest) document.getElementById('backBtn').onclick = () => renderSignIn();

  const save = document.getElementById('saveProfile');
  app.querySelectorAll('.house').forEach((b) => {
    b.onclick = () => {
      app.querySelectorAll('.house').forEach((x) => {
        x.classList.remove('selected');
        x.setAttribute('aria-pressed', 'false');
      });
      b.classList.add('selected');
      b.setAttribute('aria-pressed', 'true');
      chosen = Number(b.dataset.id);
      save.textContent = `${guest ? 'Play for' : 'Join'} ${houseById(chosen)?.name || 'the duel'}`;
      save.disabled = false;
    };
  });
  save.onclick = async () => {
    if (guest) {
      save.disabled = true;
      try {
        setGuestToken(await rpc('guest_start', { p_house: chosen }));
        return route();
      } catch (e) {
        save.disabled = false;
        return showError('profileError', e);
      }
    }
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

// ---------- home ----------

function renderLobby() {
  const p = state.player;
  app.innerHTML = `
    <section class="panel">
      <div class="me">
        ${badge(p.house_id, 52)}
        <div>
          <h1>${esc(p.display_name)}</h1>
          <span class="muted small">${esc(houseById(p.house_id)?.name || '')}${p.is_guest ? '' : ' · <span id="myTitle">…</span>'}</span>
        </div>
        ${p.is_guest ? '' : '<button id="nameBtn" class="ghost-btn spacer" type="button">Name</button>'}
      </div>
      <div class="stats">
        <div class="stat"><b>${p.is_guest ? '–' : fmt(p.rating)}</b><span>Rating</span></div>
        <div class="stat"><b>${fmt(p.games)}</b><span>Duels</span></div>
        <div class="stat"><b>${fmt(p.wins)}</b><span>Wins</span></div>
      </div>
    </section>
    <button id="duelBtn" class="duel-cta" type="button">
      <svg width="34" height="34" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.8"
        stroke-linecap="round" stroke-linejoin="round" aria-hidden="true"><path d="${WANDS_PATH}"></path></svg>
      <span><b>Start a duel</b><span>${QUESTIONS_PER_DUEL} questions · ${QUESTION_SECONDS} seconds each</span></span>
    </button>
    ${p.is_guest ? `<section class="panel stack">
      <h2>You're playing as a guest</h2>
      <p class="muted small">Your duels, live or recorded, are practice. Create an account to get a rating, earn points for ${esc(houseById(p.house_id)?.name || 'your house')} and keep everything you've played.</p>
      <button id="saveBtn" class="btn secondary" type="button">Save my progress</button>
    </section>` : ''}
    <section class="panel stack" id="roundCard"><p class="muted small">Checking tonight's live round…</p></section>
    <div id="lobbyError" class="error hidden"></div>
    <section class="stack" id="boards"></section>`;
  document.getElementById('duelBtn').onclick = startDuel;
  loadRoundCard(document.getElementById('roundCard'));
  if (p.is_guest) document.getElementById('saveBtn').onclick = () => renderSignIn('create');
  else {
    document.getElementById('nameBtn').onclick = renderNameSettings;
    loadMyTitle();
  }
  renderBoards(document.getElementById('boards'));
}

async function loadMyTitle() {
  const el = document.getElementById('myTitle');
  try {
    const s = await rpcOne('my_standing');
    if (!el || !s) return;
    el.textContent = s.place ? `${s.title}, ${ordinal(Number(s.place))} of ${fmt(s.ranked_players)}` : s.title;
  } catch {
    if (el) el.textContent = 'Wand-Bearer';
  }
}

// ---------- your name in the Hall of Fame ----------

function renderNameSettings() {
  const p = state.player;
  window.scrollTo(0, 0);
  app.innerHTML = `
    <section class="stack">
      <span class="eyebrow">Your name</span>
      <h1 class="page-title">How others see you</h1>
      <p class="muted">In duels, opponents only ever see your house. This name is for the Hall of Fame and the nightly round leaderboard.</p>
    </section>
    <section class="panel stack">
      <div>
        <label for="newName">Display name, 3 to 20 characters</label>
        <input id="newName" maxlength="20" value="${esc(p.display_name)}">
      </div>
      <label class="row" for="showName" style="gap:10px">
        <input id="showName" type="checkbox" ${p.show_name !== false ? 'checked' : ''} style="width:auto">
        <span>Show my name publicly. When off, you appear as Anonymous with your house.</span>
      </label>
      <button id="saveName" class="btn" type="button">Save</button>
      <div id="nameError" class="error hidden"></div>
    </section>
    <button id="nameBack" class="btn secondary" type="button">Back home</button>`;
  document.getElementById('nameBack').onclick = route;
  document.getElementById('saveName').onclick = async (ev) => {
    const name = document.getElementById('newName').value.trim();
    if (name.length < 3) return showError('nameError', new Error('Names need 3 to 20 characters'));
    ev.target.disabled = true;
    const { error } = await db.from('players')
      .update({ display_name: name, show_name: document.getElementById('showName').checked })
      .eq('user_id', p.user_id);
    if (error) {
      ev.target.disabled = false;
      return showError('nameError', error);
    }
    route();
  };
}

async function renderBoards(el) {
  const tabs = [['players', 'Hall of Fame'], ['cup', 'House cup']];
  if (state.user || isGuest()) tabs.push(['mine', 'My duels']);
  if (!tabs.some(([k]) => k === state.tab)) state.tab = 'players';

  el.innerHTML = `
    <h3>Rankings</h3>
    <div class="seg on-ink brass" role="tablist">${tabs.map(([k, label]) =>
      `<button type="button" role="tab" aria-selected="${state.tab === k}" class="${state.tab === k ? 'active' : ''}" data-tab="${k}">${label}</button>`).join('')}
    </div>
    <div id="boardBody" class="stack"><p class="muted">Loading…</p></div>`;
  el.querySelectorAll('[data-tab]').forEach((b) => {
    b.onclick = () => { state.tab = b.dataset.tab; renderBoards(el); };
  });

  const body = el.querySelector('#boardBody');
  try {
    if (state.tab === 'players') {
      body.innerHTML = await hallBoard();
      const more = body.querySelector('#hallMore');
      if (more) more.onclick = () => { state.hallAll = !state.hallAll; renderBoards(el); };
    }
    if (state.tab === 'cup') body.innerHTML = await cupBoard();
    if (state.tab === 'mine') body.innerHTML = await myDuelsBoard();
  } catch (e) {
    body.innerHTML = `<div class="error">${esc(errText(e))}</div>`;
  }
}

// Hall of Fame: signed-in players by rating, with titles. Top 10 up front, top 100 on tap.
// Players who hide their name come back from the server as "Anonymous".
async function hallBoard() {
  const rows = await rpc('hall_of_fame', withGuest({ p_limit: state.hallAll ? 100 : 10 }));
  if (!rows?.length) return '<p class="muted">No finished duels yet. Be the first in the Hall of Fame.</p>';

  const sub = (r) => `${r.title} · ${r.wins} win${r.wins === 1 ? '' : 's'} from ${r.games}${r.games < 5 ? ', provisional' : ''}`;
  const row = (r) => `
    <div class="list-row ${r.is_me ? 'me-row' : ''}">
      <span class="rank">${r.place}</span>
      ${dot(r.house_id)}
      <span class="who"><b>${esc(r.name)}${r.is_me ? ' (you)' : ''}</b><small>${esc(sub(r))}</small></span>
      <span class="num">${fmt(r.rating)}</span>
    </div>`;

  let podium = '';
  let rest = rows;
  if (rows.length >= 3) {
    const slot = (r, cls, colour) => `
      <div class="${cls}">
        <span class="place" style="color:${colour}">${ordinal(Number(r.place))}</span>
        <b>${esc(r.name)}${r.is_me ? ' (you)' : ''}</b>
        <small class="muted">${esc(r.title)}</small>
        <span class="rating">${dot(r.house_id)} ${fmt(r.rating)}</span>
      </div>`;
    podium = `<div class="podium">
      ${slot(rows[1], '', '#c9ced8')}
      ${slot(rows[0], 'first', 'var(--brass)')}
      ${slot(rows[2], '', '#d9a27a')}
    </div>`;
    rest = rows.slice(3);
  }
  const canExpand = state.hallAll || rows.length >= 10;
  return `${podium}
    ${rest.length ? `<div class="list">${rest.map(row).join('')}</div>` : ''}
    ${canExpand ? `<button id="hallMore" class="btn secondary" type="button">${state.hallAll ? 'Show the top 10' : 'Show the top 100'}</button>` : ''}
    <p class="muted small center">Titles: Headmaster for 1st, Deputy Head for 2nd and 3rd, Prefect to 10th, Duellist to 25th, Spellwright to 50th, Apprentice to 100th, then Wand-Bearer.</p>`;
}

async function cupBoard() {
  const week = await rpc('house_cup');
  const allTime = await rpc('house_cup', { p_since: '-infinity' });
  const top = Math.max(...week.map((r) => Number(r.cup_score) || 0), 0);
  const weekCards = week.map((r, i) => {
    const score = Number(r.cup_score) || 0;
    const width = top > 0 ? Math.max(4, Math.round((score / top) * 100)) : 0;
    return `
      <div class="house-card ${i === 0 && score > 0 ? 'leader' : ''}">
        <div class="row">
          <span class="muted" style="width:20px;font-weight:800">${i + 1}</span>
          ${badge(r.house_id, 36)}
          <span class="name">${esc(r.name)}</span>
          <span class="score"><b>${r.cup_score ?? '–'}</b><span>per player</span></span>
        </div>
        <div class="bar"><div style="width:${width}%;--c1:${esc(houseColour(r.house_id, r.colour))};--c2:${esc(houseSecond(r.house_id))}"></div></div>
        <span class="muted small">${fmt(r.points)} points from ${fmt(r.active_members)} player${Number(r.active_members) === 1 ? '' : 's'}</span>
      </div>`;
  }).join('');
  const allTimeSorted = [...allTime].sort((a, b) => Number(b.points) - Number(a.points));
  return `
    <div class="row"><h2>This week</h2><span class="spacer muted small">Resets Monday, Jamaica time</span></div>
    ${weekCards}
    <p class="muted small">Houses rank by points per active player, so a small house can still lift the cup.</p>
    <h3 style="margin-top:8px">All time</h3>
    <div class="list">${allTimeSorted.map((r, i) => `
      <div class="list-row">
        <span class="rank">${i + 1}</span>
        ${dot(r.house_id, r.colour)}
        <span class="who"><b>${esc(r.name)}</b><small>${fmt(r.active_members)} player${Number(r.active_members) === 1 ? '' : 's'}</small></span>
        <span class="num">${fmt(r.points)}</span>
      </div>`).join('')}
    </div>`;
}

async function myDuelsBoard() {
  const rows = await rpc('my_duels', withGuest());
  if (!rows.length) return '<p class="muted">No duels yet. Start one above.</p>';
  const label = { win: 'Won', loss: 'Lost', draw: 'Draw', waiting: 'Waiting for a challenger', expired: 'Expired', 'in progress': 'In progress', practice: 'Practice run' };
  return `<div class="list">${rows.map((r) => {
    const change = r.rating_change;
    const changeStyle = change > 0 ? 'color:var(--good)' : (change < 0 ? 'color:var(--bad)' : 'color:var(--muted)');
    const status = label[r.status] || r.status;
    return `
      <div class="list-row">
        <span class="who"><b>${esc(r.opponent_name || status)}</b>
          <small>${r.opponent_name ? esc(status) : (r.status === 'practice' ? 'No opponent' : 'No opponent yet')}</small></span>
        <span class="muted">${r.my_score}${r.opponent_score != null ? ` – ${r.opponent_score}` : ''}</span>
        <span class="num" style="width:44px;${changeStyle}">${change != null ? `${change > 0 ? '+' : (change < 0 ? '−' : '')}${Math.abs(change)}` : '–'}</span>
      </div>`;
  }).join('')}</div>`;
}

// ---------- scheduled live rounds ----------
// Every night everyone who joins plays the same 10 questions at the same moment.
// The server keeps the clock: each question gets 15 seconds to answer, then 5
// seconds showing the answer. The site just checks in every second.

const ROUND_QUESTIONS = 10;

const clock = (secs) => {
  const s = Math.max(0, Math.ceil(Number(secs) || 0));
  if (s >= 3600) return `${Math.floor(s / 3600)} h ${Math.floor((s % 3600) / 60)} min`;
  return `${Math.floor(s / 60)}:${String(s % 60).padStart(2, '0')}`;
};

const roundTime = (iso) => new Date(iso).toLocaleTimeString([], { hour: 'numeric', minute: '2-digit' });

async function loadRoundCard(el) {
  let r;
  try {
    r = await rpcOne('round_info', withGuest());
  } catch {
    el.remove();   // the round is a bonus: never block the lobby on it
    return;
  }
  if (!r || !document.body.contains(el)) return;
  const lines = {
    upcoming: [`Live round tonight at ${roundTime(r.starts_at)}`,
      `Ten questions, everyone at once. Joining opens 10 minutes before.`, 'See the round'],
    lobby: [`Live round starts in ${clock(r.seconds_left)}`,
      `${fmt(r.players)} player${Number(r.players) === 1 ? '' : 's'} in so far.`, r.joined ? 'Go to the round' : 'Join the round'],
    live: ['Live round on now', r.can_join ? 'You can still join for the rest of it.' : 'Joining has closed, but you can watch the leaderboard.',
      r.joined || r.can_join ? 'Go to the round' : 'Watch the leaderboard'],
    finished: ["Tonight's round is over", `${fmt(r.players)} player${Number(r.players) === 1 ? '' : 's'} took part.`, 'See the results'],
  }[r.phase];
  if (!lines) return el.remove();
  el.innerHTML = `
    <h2>${esc(lines[0])}</h2>
    <p class="muted small">${esc(lines[1])}</p>
    <button id="roundBtn" class="btn secondary" type="button">${esc(lines[2])}</button>`;
  document.getElementById('roundBtn').onclick = renderRound;
}

function renderRound() {
  clearTimer();
  stopLivePoll();
  state.searchId += 1;
  window.scrollTo(0, 0);
  const view = { key: null, busy: false, ticks: 0, info: null };
  app.innerHTML = `
    <section class="stack">
      <span class="eyebrow">Live round</span>
      <div id="roundHead"><p class="muted">Loading…</p></div>
    </section>
    <section id="roundPlay" class="stack"></section>
    <section class="stack">
      <h3>Leaderboard</h3>
      <div id="roundBoard" class="stack"><p class="muted small">No one yet.</p></div>
    </section>
    <button id="roundBack" class="btn secondary" type="button">Back home</button>
    <div id="roundError" class="error hidden"></div>`;
  document.getElementById('roundBack').onclick = route;

  const tick = async () => {
    if (view.busy) return;
    view.busy = true;
    try {
      const r = await rpcOne('round_info', withGuest());
      if (!document.getElementById('roundHead') || !r) return;
      view.info = r;
      renderRoundHead(r);
      const key = `${r.phase}:${r.joined}:${r.q_index}:${r.in_reveal}`;
      const changed = key !== view.key;
      if (changed) {
        view.key = key;
        await renderRoundPlay(r);
      } else {
        const t = document.getElementById('roundSecs');
        if (t) t.textContent = `${Math.ceil(Number(r.seconds_left) || 0)}`;
      }
      if (changed || view.ticks % 3 === 0) await renderRoundBoard();
      view.ticks += 1;
      if (r.phase === 'finished' && view.ticks > 1) clearTimer();   // results don't change any more
    } catch (e) {
      showError('roundError', e);
    } finally {
      view.busy = false;
    }
  };
  tick();
  state.timer = setInterval(tick, 1000);
}

function renderRoundHead(r) {
  const head = document.getElementById('roundHead');
  let html;
  if (r.phase === 'upcoming') {
    html = `<h1 class="page-title">Tonight at ${esc(roundTime(r.starts_at))}</h1>
      <p class="muted">Ten questions, everyone at once. Joining opens 10 minutes before the start, in ${esc(clock(Number(r.seconds_left) - 600))}.</p>`;
  } else if (r.phase === 'lobby') {
    html = `<h1 class="page-title">Starting in ${esc(clock(r.seconds_left))}</h1>
      <p class="muted">${fmt(r.players)} player${Number(r.players) === 1 ? '' : 's'} in. Stay on this screen: the first question appears by itself.</p>`;
  } else if (r.phase === 'live') {
    html = `<h1 class="page-title">Question ${r.q_index + 1} of ${ROUND_QUESTIONS}</h1>
      <p class="muted">${r.joined ? `Your score: <b>${fmt(r.my_score)}</b>` : `${fmt(r.players)} playing.`}</p>`;
  } else {
    html = `<h1 class="page-title">Round over</h1>
      <p class="muted">${r.joined ? `You scored <b>${fmt(r.my_score)}</b>.` : `${fmt(r.players)} took part.`} The next round is tomorrow at ${esc(roundTime(r.starts_at))}.</p>`;
  }
  head.innerHTML = html;
}

async function renderRoundPlay(r) {
  const play = document.getElementById('roundPlay');
  if (!play) return;
  if (!r.joined) {
    if (r.can_join) {
      play.innerHTML = `<button id="joinRound" class="btn" type="button">Join the round</button>
        <p class="muted small center">Rounds have their own leaderboard. They don't change ratings or house points.</p>`;
      document.getElementById('joinRound').onclick = async (ev) => {
        ev.target.disabled = true;
        try {
          await rpc('round_join', withGuest());
          play.innerHTML = '<p class="muted center">You\u2019re in.</p>';
        } catch (e) {
          ev.target.disabled = false;
          showError('roundError', e);
        }
      };
    } else {
      play.innerHTML = '';
    }
    return;
  }
  if (r.phase !== 'live') {
    play.innerHTML = r.phase === 'lobby' ? '<p class="muted center">You\u2019re in. Get ready.</p>' : '';
    return;
  }

  const q = await rpcOne('round_question', withGuest());
  if (!q || !document.getElementById('roundPlay')) return;
  const reveal = q.in_reveal;
  let verdict = '';
  if (reveal) {
    if (q.my_choice == null) verdict = '<p class="verdict bad">No answer</p>';
    else if (q.my_choice === q.correct_idx) verdict = `<p class="verdict good">Correct! +${q.my_points}</p>`;
    else verdict = '<p class="verdict bad">Not quite</p>';
  }
  const tagText = { book: 'Book', film: 'Film', both: 'Book and film', fantastic_beasts: 'Fantastic Beasts' }[q.source] || '';
  play.innerHTML = `
    <div class="row"><span class="muted small">${reveal ? 'Next question in' : 'Time left'}</span>
      <span class="spacer"><b id="roundSecs">${Math.ceil(Number(q.seconds_left) || 0)}</b> <span class="muted small">s</span></span></div>
    ${tagText ? `<span class="tag">${esc(tagText)}</span>` : ''}
    <p class="prompt">${esc(q.prompt)}</p>
    <div class="options">
      ${q.options.map((opt, i) => {
        let cls = '';
        if (reveal && i === q.correct_idx) cls = 'correct';
        else if (reveal && i === q.my_choice) cls = 'wrong';
        else if (!reveal && i === q.my_choice) cls = 'selected';
        return `<button type="button" class="option ${cls}" data-i="${i}" ${reveal || q.answered ? 'disabled' : ''}><span class="letter">${'ABCD'[i] || i + 1}</span><span>${esc(opt)}</span></button>`;
      }).join('')}
    </div>
    ${verdict}
    ${!reveal && q.answered ? '<p class="muted center">Locked in. The answer shows when the time is up.</p>' : ''}`;
  if (reveal || q.answered) return;
  play.querySelectorAll('.option').forEach((b) => {
    b.onclick = async () => {
      play.querySelectorAll('.option').forEach((x) => { x.disabled = true; });
      b.classList.add('selected');
      try {
        await rpc('round_answer', withGuest({ p_q_index: q.q_index, p_choice: Number(b.dataset.i) }));
        play.insertAdjacentHTML('beforeend', '<p class="muted center">Locked in. The answer shows when the time is up.</p>');
      } catch (e) {
        showError('roundError', e);
      }
    };
  });
}

async function renderRoundBoard() {
  const el = document.getElementById('roundBoard');
  if (!el) return;
  const rows = await rpc('round_board', withGuest());
  if (!document.getElementById('roundBoard')) return;
  if (!rows?.length) {
    el.innerHTML = '<p class="muted small">No one has joined yet.</p>';
    return;
  }
  el.innerHTML = `<div class="list">${rows.map((r) => `
    <div class="list-row ${r.is_me ? 'me-row' : ''}">
      <span class="rank">${r.place}</span>
      ${dot(r.house_id)}
      <span class="who"><b>${esc(r.display_name)}${r.is_me ? ' (you)' : ''}</b><small>${r.correct} correct</small></span>
      <span class="num">${fmt(r.score)}</span>
    </div>`).join('')}</div>`;
}

// ---------- the duel ----------

// ---------- live matchmaking ----------
// Look for another player starting a duel right now. If nobody turns up within
// LIVE_SEARCH_SECONDS, fall back to a recorded duel. Any live hiccup falls back too.

async function startDuel() {
  const search = ++state.searchId;
  const started = Date.now();
  clearTimer();
  window.scrollTo(0, 0);
  app.innerHTML = `
    <section class="result-hero">
      <div class="seek" id="seek" aria-hidden="true">
        <svg class="orbit" width="128" height="128" viewBox="0 0 128 128" fill="none">
          <circle cx="64" cy="64" r="56" stroke="var(--brass)" stroke-width="1.5" stroke-dasharray="4 10" opacity="0.7"></circle>
          <circle cx="64" cy="8" r="4" fill="var(--brass)"></circle>
        </svg>
        <span class="seek-core" id="seekCore">
          <svg class="glow" width="52" height="52" viewBox="0 0 24 24" fill="none" stroke="var(--brass)" stroke-width="1.4"
            stroke-linecap="round" stroke-linejoin="round"><path d="${WANDS_PATH}"></path></svg>
        </span>
      </div>
      <h1 id="seekTitle">Seeking a challenger…</h1>
      <p class="muted" id="seekText">Looking for someone starting a duel right now.</p>
    </section>`;

  // Show how the search ended for a moment, then move on
  const reveal = async (title, text, house) => {
    const seek = document.getElementById('seek');
    if (!seek) return;
    seek.classList.add('found');
    if (house) document.getElementById('seekCore').innerHTML = badge(house, 64);
    document.getElementById('seekTitle').textContent = title;
    document.getElementById('seekText').textContent = text;
    await sleep(900);
  };

  let match = null;
  try {
    while (search === state.searchId) {
      const d = await rpcOne('live_find', withGuest());
      if (search !== state.searchId) return;
      if (d?.status === 'matched') { match = d; break; }
      if (d?.status === 'resume') return ghostDuel();
      if (Date.now() - started >= LIVE_SEARCH_SECONDS * 1000) break;
      await sleep(LIVE_POLL_MS);
    }
    if (search !== state.searchId) return;
    // Leaving can still hand back a match made a moment ago
    if (!match) {
      const d = await rpcOne('live_leave', withGuest());
      if (search !== state.searchId) return;
      if (d?.status === 'matched') match = d;
    }
  } catch {
    if (search !== state.searchId) return;
    // A call failed. The server may still have paired us (say the reply was lost),
    // so ask once more before falling back to a recorded duel.
    try {
      const d = await rpcOne('live_leave', withGuest());
      if (d?.status === 'matched') match = d;
    } catch { /* live matchmaking unavailable: carry on with a recorded duel */ }
    if (search !== state.searchId) return;
  }
  if (match) {
    const house = houseById(match.opponent_house)?.name || 'another house';
    await reveal('Opponent found', `A challenger from ${house}.`, match.opponent_house);
    if (search !== state.searchId) return;
    return beginLive(match);
  }
  await reveal('Summoning a ghost', 'No one free right now, so you\u2019ll face a recorded run.');
  if (search !== state.searchId) return;
  return ghostDuel();
}

function beginLive(d) {
  state.searchId += 1;
  state.duel = {
    run: d.run_id,
    live: true,
    rated: !!d.rated,
    opponent: opponentOf(d),
    oppAnswered: 0,
    q: d.next_q,
    myTotal: 0,
    ghostTotal: 0,
    marks: Array.from({ length: QUESTIONS_PER_DUEL }, (_, i) => (i < d.next_q ? 'done' : '')),
  };
  startLivePoll();
  renderDuelIntro(d.next_q > 0);
}

// Keep the opponent's score and progress fresh while a live duel runs
function startLivePoll() {
  stopLivePoll();
  const run = state.duel.run;
  const poll = async () => {
    try {
      const s = await rpcOne('live_status', withGuest({ p_run: run }));
      if (!state.duel || state.duel.run !== run || !s) return;
      if (s.settled) {
        // The match closed (both finished, or the 3-minute limit): show the result now
        clearTimer();
        state.duel.ghostTotal = s.their_score ?? state.duel.ghostTotal;
        renderResult({ run_score: s.my_score, result: s.result, rating_change: s.rating_change, finished: true });
        return;
      }
      state.duel.ghostTotal = s.opponent_score ?? state.duel.ghostTotal;
      state.duel.oppAnswered = s.opponent_answered ?? state.duel.oppAnswered;
      const score = document.getElementById('oppScore');
      const prog = document.getElementById('oppProgress');
      if (score) score.textContent = fmt(state.duel.ghostTotal);
      if (prog) prog.textContent = oppProgressText();
    } catch { /* try again on the next tick */ }
  };
  poll();
  state.livePoll = setInterval(poll, 2000);
}

const oppProgressText = () => (state.duel.oppAnswered >= QUESTIONS_PER_DUEL
  ? 'finished'
  : `on ${Math.min(state.duel.oppAnswered + 1, QUESTIONS_PER_DUEL)} of ${QUESTIONS_PER_DUEL}`);

// Opponents are shown by house only, never by player name (the server doesn't send it)
function opponentOf(d) {
  const house = houseById(d.opponent_house)?.name || 'Another house';
  return { house: d.opponent_house, rating: d.opponent_rating, short: house, label: `the ${house} player` };
}
const cap = (t) => t.charAt(0).toUpperCase() + t.slice(1);

async function ghostDuel() {
  state.searchId += 1;
  try {
    const d = await rpcOne('start_duel', withGuest());
    state.duel = {
      run: d.run_id,
      opponent: d.waiting ? null : opponentOf(d),
      q: d.next_q,
      myTotal: 0,
      ghostTotal: 0,
      marks: Array.from({ length: QUESTIONS_PER_DUEL }, (_, i) => (i < d.next_q ? 'done' : '')),
    };
    renderDuelIntro(d.next_q > 0);
  } catch (e) {
    await route();
    showError('lobbyError', e);
  }
}

function renderDuelIntro(resumed) {
  const o = state.duel.opponent;
  window.scrollTo(0, 0);
  app.innerHTML = `
    <section class="result-hero">
      <svg width="52" height="52" viewBox="0 0 24 24" fill="none" stroke="var(--brass)" stroke-width="1.4"
        stroke-linecap="round" stroke-linejoin="round" aria-hidden="true"><path d="${WANDS_PATH}"></path></svg>
      <h1>${resumed ? 'Back to your duel' : (state.duel.live ? 'Live duel found' : 'Duel ready')}</h1>
    </section>
    <section class="panel stack">
      ${state.duel.live
        ? `<div class="row">${badge(o.house, 44)}<div><b>${esc(o.short)}</b><br>
            <span class="muted small">Your opponent's house${state.duel.rated ? ` · rating ${fmt(o.rating)}` : ''}</span></div></div>
           <p class="muted">You both get the same five questions now, and you'll see their score as you go.</p>
           <p class="muted small">${state.duel.rated
             ? 'This one is rated, and house points count.'
             : 'A guest is playing, so this one is practice: no ratings or house points.'}</p>`
        : o
        ? `<div class="row">${badge(o.house, 44)}<div><b>${esc(o.short)}</b><br>
            <span class="muted small">Your opponent's house · rating ${fmt(o.rating)}</span></div></div>
           <p class="muted">You're facing their recorded run. You'll see their answers and times as you go.${state.player?.is_guest ? ' As a guest this is practice, so no ratings change.' : ''}</p>`
        : (state.player?.is_guest
          ? `<p>No recorded runs to face right now, so this one is a practice run.</p>
           <p class="muted">Save your progress with an account and your runs can be challenged by other players.</p>`
          : `<p>No one is waiting right now, so you'll set the run.</p>
           <p class="muted">The next player to take you on plays your answers. Your result appears under My duels.</p>`)}
      <p class="muted small">${QUESTIONS_PER_DUEL} questions, ${QUESTION_SECONDS} seconds each. Faster correct answers score more.</p>
      ${resumed ? `<p class="muted small">You're on question ${state.duel.q + 1} of ${QUESTIONS_PER_DUEL}. The clock kept running while you were away.</p>` : ''}
    </section>
    <button id="beginBtn" class="btn" type="button">${resumed ? 'Carry on' : 'Begin'}</button>`;
  const begin = document.getElementById('beginBtn');
  begin.onclick = askQuestion;
  if (state.duel.live && !resumed) {
    // Both players start together: a short countdown, then the first question
    let n = 3;
    const tick = () => {
      if (n <= 0) return askQuestion();
      begin.textContent = `Starting in ${n}…`;
      n -= 1;
      state.introTimer = setTimeout(tick, 1000);
    };
    tick();
  }
}

function progressDots(current) {
  return `<div class="progress-dots" aria-hidden="true">${state.duel.marks.map((m, i) =>
    `<span class="${m || (i === current ? 'now' : '')}"></span>`).join('')}</div>`;
}

function versusStrip() {
  const o = state.duel.opponent;
  const me = state.player;
  return `<div class="versus">
    <div class="side"><span>${me ? dot(me.house_id) : ''}You</span><b>${fmt(state.duel.myTotal)}</b></div>
    <span class="vs">vs</span>
    ${o && state.duel.live
      ? `<div class="side right"><span>${esc(o.short)} <span id="oppProgress">${oppProgressText()}</span> ${dot(o.house)}</span><b id="oppScore">${fmt(state.duel.ghostTotal)}</b></div>`
      : (o
        ? `<div class="side right"><span>${esc(o.short)}'s run ${dot(o.house)}</span><b>${fmt(state.duel.ghostTotal)}</b></div>`
        : '<div class="side right"><span>Setting the run</span><b>–</b></div>')}
  </div>`;
}

async function askQuestion() {
  clearTimer();
  let q;
  try {
    q = await rpcOne('next_question', withGuest({ p_run: state.duel.run }));
  } catch (e) {
    return showError(null, e);
  }
  // A live duel past its 3-minute limit serves no question: go to the result
  if (!q && state.duel.live) return renderLiveWaiting({ run_score: state.duel.myTotal });
  state.duel.current = q;
  let answered = false;
  window.scrollTo(0, 0);

  app.innerHTML = `
    <div class="row"><b>Question ${q.q_index + 1} of ${QUESTIONS_PER_DUEL}</b><span class="spacer">${progressDots(q.q_index)}</span></div>
    ${versusStrip()}
    <div class="ring" id="ring" role="timer">
      <svg width="132" height="132" viewBox="0 0 132 132" aria-hidden="true">
        <circle class="track" cx="66" cy="66" r="56" fill="none" stroke-width="8"></circle>
        <circle class="fill" id="ringFill" cx="66" cy="66" r="56" fill="none" stroke-width="8" stroke-linecap="round"
          stroke-dasharray="${RING_CIRCUMFERENCE.toFixed(1)}" stroke-dashoffset="0" transform="rotate(-90 66 66)"></circle>
      </svg>
      <div class="count"><b id="secs"></b><span>seconds</span></div>
    </div>
    <p class="prompt">${esc(q.prompt)}</p>
    <div class="options">
      ${q.options.map((opt, i) => `<button type="button" class="option" data-i="${i}"><span class="letter">${'ABCD'[i] || i + 1}</span><span>${esc(opt)}</span></button>`).join('')}
    </div>`;

  const ring = document.getElementById('ring');
  const fill = document.getElementById('ringFill');
  const secs = document.getElementById('secs');
  const deadline = Date.now() + Number(q.seconds_left) * 1000;

  const tick = () => {
    const left = Math.max(0, (deadline - Date.now()) / 1000);
    const frac = Math.min(1, left / QUESTION_SECONDS);
    fill.style.strokeDashoffset = `${RING_CIRCUMFERENCE * (1 - frac)}`;
    ring.classList.toggle('low', left < 5);
    secs.textContent = `${Math.ceil(left)}`;
    ring.setAttribute('aria-label', `${Math.ceil(left)} seconds left`);
    if (left <= 0 && !answered) choose(null);
  };

  async function choose(choice) {
    if (answered) return;
    answered = true;
    clearTimer();
    app.querySelectorAll('.option').forEach((b) => { b.disabled = true; });
    try {
      const res = await rpcOne('submit_answer', withGuest({ p_run: state.duel.run, p_choice: choice }));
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
  if (!state.duel.live) state.duel.ghostTotal += res.ghost_points || 0;
  // Your last answer: keep this reveal up until you tap "See the result"
  if (state.duel.live && res.finished) stopLivePoll();
  state.duel.marks[q.q_index] = res.was_correct ? 'good' : 'bad';
  const o = state.duel.opponent;
  const tagText = { book: 'Book', film: 'Film', both: 'Book and film', fantastic_beasts: 'Fantastic Beasts' }[res.source] || res.source;
  const refs = [res.book_ref, res.film_ref].filter(Boolean).join(' · ');

  let verdict;
  if (res.was_correct) verdict = `<p class="verdict good">Correct! +${res.points}</p>`;
  else if (choice === null) verdict = '<p class="verdict bad">Out of time</p>';
  else verdict = '<p class="verdict bad">Not quite</p>';

  let ghostLine = '';
  if (o && state.duel.live && res.ghost_choice == null) {
    ghostLine = `<p class="muted small">${esc(cap(o.label))} hasn't answered this one yet.</p>`;
  } else if (o) {
    const ghostPick = res.ghost_choice == null ? 'ran out of time' : `picked "${esc(q.options[res.ghost_choice])}"`;
    const ghostTime = res.ghost_seconds != null && res.ghost_choice != null ? ` in ${res.ghost_seconds}s` : '';
    ghostLine = `<p class="muted small">${esc(cap(o.label))} ${ghostPick}${ghostTime} for ${res.ghost_points || 0} points.</p>`;
  }

  window.scrollTo(0, 0);
  app.innerHTML = `
    <div class="row"><b>Question ${q.q_index + 1} of ${QUESTIONS_PER_DUEL}</b><span class="spacer">${progressDots(-1)}</span></div>
    ${versusStrip()}
    ${tagText ? `<span class="tag">${esc(tagText)}</span>` : ''}
    <p class="prompt">${esc(q.prompt)}</p>
    <div class="options">
      ${q.options.map((opt, i) => {
        const cls = i === res.correct_idx ? 'correct' : (i === choice ? 'wrong' : '');
        return `<button type="button" class="option ${cls}" disabled><span class="letter">${'ABCD'[i] || i + 1}</span><span>${esc(opt)}</span></button>`;
      }).join('')}
    </div>
    ${verdict}
    ${res.reveal_note ? `<div class="note">${esc(res.reveal_note)}</div>` : ''}
    ${refs ? `<p class="muted small">${esc(refs)}</p>` : ''}
    ${ghostLine}
    <button id="nextBtn" class="btn" type="button">${res.finished ? 'See the result' : 'Next question'}</button>`;
  document.getElementById('nextBtn').onclick = () => {
    if (!res.finished) return askQuestion();
    return state.duel.live ? renderLiveWaiting(res) : renderResult(res);
  };
}

// Live duel finished on your side: wait for the opponent (or the 3-minute limit)
async function renderLiveWaiting(res) {
  stopLivePoll();
  const run = state.duel.run;
  const o = state.duel.opponent;
  window.scrollTo(0, 0);
  app.innerHTML = `
    <section class="result-hero">
      <h1>Waiting for ${esc(o.label)}</h1>
      <div class="final">
        <div><b>${fmt(res.run_score)}</b><span>You</span></div>
        <span class="vs muted">to</span><div><b class="muted" id="oppScore">${fmt(state.duel.ghostTotal)}</b><span>${esc(o.short)} <span id="oppProgress">${oppProgressText()}</span></span></div>
      </div>
      <p class="muted small">The result comes in as soon as they finish. Live duels close after three minutes.</p>
    </section>`;
  while (state.duel && state.duel.run === run) {
    try {
      const s = await rpcOne('live_status', withGuest({ p_run: run }));
      if (!state.duel || state.duel.run !== run) return;
      if (s) {
        state.duel.ghostTotal = s.their_score ?? s.opponent_score ?? state.duel.ghostTotal;
        state.duel.oppAnswered = s.opponent_answered ?? state.duel.oppAnswered;
        if (s.settled) {
          return renderResult({ ...res, run_score: s.my_score, result: s.result, rating_change: s.rating_change });
        }
        const score = document.getElementById('oppScore');
        const prog = document.getElementById('oppProgress');
        if (score) score.textContent = fmt(state.duel.ghostTotal);
        if (prog) prog.textContent = oppProgressText();
      }
    } catch { /* keep waiting */ }
    await sleep(2000);
  }
}

async function renderResult(res) {
  stopLivePoll();
  const o = state.duel.opponent;
  let headline;
  if (res.result === 'waiting') headline = 'Your run is saved';
  else if (res.result === 'practice') headline = 'Practice run done';
  else if (res.result === 'win') headline = 'You won the duel';
  else if (res.result === 'draw') headline = "It's a draw";
  else headline = 'You lost this one';

  const change = res.rating_change;
  const myHouse = state.player ? houseById(state.player.house_id)?.name : null;
  const guest = !!state.player?.is_guest;
  let footnote;
  if (guest) footnote = `Guest duels don't change ratings or earn house points. Save your progress to start earning points for ${esc(myHouse || 'your house')}.`;
  else if (state.duel?.live && !state.duel.rated) footnote = 'A guest was playing, so this live duel was practice: no ratings or house points changed.';
  else if (res.result === 'waiting') footnote = 'The next player to duel you plays these same five questions against your answers. Check My duels for the result.';
  else footnote = 'House points have gone to both houses.';
  window.scrollTo(0, 0);
  app.innerHTML = `
    <section class="result-hero">
      <svg width="56" height="56" viewBox="0 0 24 24" fill="none" stroke="var(--brass)" stroke-width="1.4"
        stroke-linecap="round" stroke-linejoin="round" aria-hidden="true"><path d="${WANDS_PATH}M12 2v2M9.5 3l.8 1.6M14.5 3l-.8 1.6"></path></svg>
      <h1>${headline}</h1>
      <div class="final${o ? '' : ' solo'}">
        <div><b>${fmt(res.run_score)}</b><span>You</span></div>
        ${o ? `<span class="vs muted">to</span><div><b class="muted">${fmt(state.duel.ghostTotal)}</b><span>${esc(o.short)}</span></div>` : ''}
      </div>
      <div class="chips">
        ${change != null ? `<span class="pill ${change >= 0 ? 'good' : 'bad'}">Rating ${change > 0 ? '+' : (change < 0 ? '−' : '')}${Math.abs(change)}</span>` : ''}
        ${!guest && res.result !== 'waiting' && !(state.duel?.live && !state.duel.rated) && myHouse ? `<span class="pill">Points for ${esc(myHouse)}</span>` : ''}
      </div>
      <p class="muted small">${footnote}</p>
    </section>
    <div class="stack">
      <button id="againBtn" class="btn" type="button">Duel again</button>
      ${guest ? '<button id="saveBtn" class="btn secondary" type="button">Save my progress</button>' : ''}
      <button id="backBtn" class="btn secondary" type="button">Back home</button>
    </div>
    <section class="panel" id="flagPanel"></section>`;
  const runId = state.duel.run;
  state.duel = null;
  renderFlagPanel(document.getElementById('flagPanel'), runId);
  document.getElementById('backBtn').onclick = route;
  if (guest) document.getElementById('saveBtn').onclick = () => renderSignIn('create');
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
  el.innerHTML = '<h2>Something off with a question?</h2><p class="muted small">Loading this duel’s questions…</p>';
  let rows;
  try {
    rows = await rpc('run_review', withGuest({ p_run: runId }));
  } catch (e) {
    el.innerHTML = `<div class="error">${esc(errText(e))}</div>`;
    return;
  }
  el.innerHTML = `
    <h2>Something off with a question?</h2>
    <p class="muted small" style="margin:4px 0 10px">Flag it for review. A question flagged by three players leaves new duels until it's checked.</p>
    ${rows.map((r) => `
      <div class="flag-row" data-q="${r.q_index}">
        <div class="flag-head">
          <span class="flag-num">${r.q_index + 1}</span>
          <span class="flag-text"><b>${esc(r.prompt)}</b><small>Answer: ${esc(r.options[r.correct_idx])}</small></span>
          <span class="flag-slot">${r.flagged_by_me
            ? '<span class="muted small">Flagged</span>'
            : '<button type="button" class="flag-open">Flag</button>'}</span>
        </div>
        <div class="flag-action hidden"></div>
      </div>`).join('')}`;

  el.querySelectorAll('.flag-open').forEach((btn) => {
    btn.onclick = () => {
      const row = btn.closest('.flag-row');
      const qIndex = Number(row.dataset.q);
      const slot = row.querySelector('.flag-slot');
      const box = row.querySelector('.flag-action');
      let reason = null;
      slot.innerHTML = '';
      box.classList.remove('hidden');
      box.innerHTML = `
        <div class="chips" style="justify-content:flex-start">${FLAG_REASONS.map(([k, label]) =>
          `<button type="button" class="chip" data-r="${k}" aria-pressed="false">${label}</button>`).join('')}</div>
        <div><label for="flagNote${qIndex}">What's wrong? (optional)</label>
        <input id="flagNote${qIndex}" class="flag-note" maxlength="300"></div>
        <button type="button" class="btn flag-send" disabled>Send flag</button>
        <div class="error hidden flag-err"></div>`;
      const send = box.querySelector('.flag-send');
      box.querySelectorAll('.chip').forEach((c) => {
        c.onclick = () => {
          box.querySelectorAll('.chip').forEach((x) => {
            x.classList.remove('selected');
            x.setAttribute('aria-pressed', 'false');
          });
          c.classList.add('selected');
          c.setAttribute('aria-pressed', 'true');
          reason = c.dataset.r;
          send.disabled = false;
        };
      });
      send.onclick = async () => {
        send.disabled = true;
        try {
          await rpc('flag_question', withGuest({
            p_run: runId,
            p_q_index: qIndex,
            p_reason: reason,
            p_note: box.querySelector('.flag-note').value.trim() || null,
          }));
          box.classList.add('hidden');
          box.innerHTML = '';
          slot.innerHTML = '<span class="muted small">Thanks, flagged</span>';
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
