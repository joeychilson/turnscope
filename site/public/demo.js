const dish = document.querySelector('.dish');
dish.hidden = false;
dish.addEventListener('click', () => dish.parentElement.classList.add('calling'));
document.querySelector('.flyby').addEventListener('animationend', () => dish.parentElement.classList.remove('calling'));

// A snapshot on the visitor's clock. Scrubbing changes the last hour of sample readings
// while the reset and the present stay put, so all three demos agree.
const MIN = 60e3, DAY = 1440, WEEK = 7 * DAY;
const now = new Date();
const at = (minutes) => new Date(now.getTime() + minutes * MIN);
const ahead = (date) => (date - now) / MIN;

const format = (options) => new Intl.DateTimeFormat(undefined, options);
const hourOnly = format({ hour: 'numeric' }), hourMinute = format({ hour: 'numeric', minute: '2-digit' });
const weekday = format({ weekday: 'short' }), monthDay = format({ month: 'short', day: 'numeric' });
// "11 AM" for 11:00, except where the hour alone is a bare number that would read as a date.
const dropsWholeMinutes = !/^\d+$/.test(hourOnly.format(new Date(2026, 0, 1, 23)));
const clock = (d) => (dropsWholeMinutes && d.getMinutes() === 0 ? hourOnly : hourMinute).format(d);
const dayClock = (d) => `${weekday.format(d)} ${clock(d)}`;
const clockish = (d) => ahead(d) < DAY ? clock(d) : ahead(d) < 6 * DAY ? dayClock(d) : monthDay.format(d);
const when = (d) => ahead(d) < DAY ? `in ${span(ahead(d))}` : clockish(d);
const moment = (d) => `${clockish(d)} (in ${span(ahead(d))})`;
const list = (items) => items.length < 2 ? items.join('') : `${items.slice(0, -1).join(', ')} and ${items.at(-1)}`;
const usd = (n) => `$${n.toFixed(2)}`;
const runsOutIn = (l) => `Runs out in ~${span(ahead(l.runsOut))}`;
const runsOutAt = (l) => `~${clock(l.runsOut)} (in ~${span(ahead(l.runsOut))})`;
const sessions = (n) => n === 1 ? '1 session' : `${n} sessions`;
function span(minutes) {
  minutes = Math.max(Math.ceil(minutes), 1);
  if (minutes < 60) return `${minutes}m`;
  if (minutes < DAY) return minutes % 60 ? `${Math.floor(minutes / 60)}h ${minutes % 60}m` : `${minutes / 60}h`;
  return `${Math.max(Math.round(minutes / DAY), 1)}d`;
}

const accounts = [
  { section: 'In use', title: 'Claude Max', icon: 'claude', agents: ['Claude Code'], sessions: 3, limits: [
    { name: '5-hour', left: 18, window: 300, resets: at(130), overPace: true },
    { name: 'Weekly', left: 46, window: WEEK, resets: at(.52 * WEEK), overPace: true },
    { name: 'Extra usage', money: 8.2, of: 50 },
  ] },
  { section: 'In use', title: 'Google AI Pro', icon: 'google-ai', agents: ['Antigravity'], sessions: 1, limits: [
    { name: 'Gemini weekly', left: 70, window: WEEK, resets: at(.57 * WEEK) },
    { name: 'Gemini 5-hour', left: 88, window: 300, resets: at(180) },
  ] },
  { section: 'Ready', title: 'ChatGPT Plus', icon: 'chatgpt', agents: ['Codex'], headline: 1, limits: [
    { name: '5-hour', left: 100, window: 300, resets: at(300) },
    { name: 'Weekly', left: 81, window: WEEK, resets: at(.43 * WEEK) },
  ] },
  { section: 'Ready', title: 'OpenCode Go', icon: 'opencode', agents: ['OpenCode', 'Pi'], headline: 1, limits: [
    { name: 'Weekly', left: 84, window: WEEK, resets: at(.29 * WEEK) },
    { name: 'Monthly', left: 69, window: 30 * DAY, resets: at(.13 * 30 * DAY) },
  ] },
  { section: 'Ready', title: 'OpenRouter', icon: 'openrouter', agents: ['OpenCode'], headline: 1, limits: [
    { name: 'Credits', money: 12.4, of: 20 },
    { name: 'Key limit', money: 30, of: 50, resets: at(9 * DAY) },
  ] },
  { section: 'Out', title: 'ChatGPT Pro', who: 'Side project', icon: 'chatgpt', savedIn: ['OpenCode'], limits: [
    { name: 'Weekly', left: 0, window: WEEK, resets: at(.55 * WEEK) },
    { name: 'Credits', credits: 250 },
  ] },
];

const headline = (a) => a.limits[a.headline ?? 0];
const isOut = (a) => headline(a).left === 0;
const isLow = (a) => a.limits.some((l) => l.runsOut);
const amount = (l) => l.money != null ? usd(l.money) : l.credits != null ? `${l.credits} credits` : `${l.left}%`;
const left = (l) => l.of ? `${usd(l.money)} of ${usd(l.of)}` : `${amount(l)} left`;
const share = (l) => l.of ? l.money / l.of : l.credits != null ? 1 : l.left / 100;
const timeShare = (l) => l.window && l.resets ? Math.min(Math.max(ahead(l.resets) / l.window, 0), 1) : null;
const resetDate = (l) => l.left === 100 ? null : l.resets;

// The panel.
function countdown(a) {
  const h = headline(a);
  if (isOut(a)) return `Back in ${span(ahead(h.resets))}`;
  if (h.runsOut) return runsOutIn(h);
  return resetDate(h) ? `Resets in ${span(ahead(h.resets))}` : '';
}
function limit(l) {
  const kind = l.left === 0 ? ' is-out' : l.runsOut ? ' is-low' : '';
  const mark = timeShare(l) != null && l.left < 100 ? `<u style="--t:${(timeShare(l) * 100).toFixed(1)}%"></u>` : '';
  const reset = resetDate(l) ? `${l.left === 0 ? 'Back' : 'Resets'} ${when(l.resets)}` : '';
  const pace = l.runsOut ? `<em>${runsOutIn(l)}</em>` : l.overPace ? '<span>Over pace</span>' : '';
  return `<div class="lim${kind}"><div class="lim-top"><b>${l.name}</b><span>${left(l)}</span></div>`
    + `<div class="lim-bar"><i style="--w:${(share(l) * 100).toFixed(1)}%"></i>${mark}</div>`
    + (reset || pace ? `<div class="lim-foot">${reset || '<span></span>'}${pace}</div>` : '') + '</div>';
}
function account(a, open) {
  const h = headline(a);
  const signedIn = a.agents ? list(a.agents) : `Saved in ${list(a.savedIn)}, not active`;
  return `<button class="row${isOut(a) ? ' out' : isLow(a) ? ' low' : ''}" type="button" aria-expanded="${open}">`
    + `<svg aria-hidden="true"><use href="#${a.icon}"/></svg><b>${a.title}${a.who ? `<small>${a.who}</small>` : ''}</b>`
    + `<strong>${amount(h)}</strong><span>${h.name}</span><span>${countdown(a)}</span></button>`
    + `<div class="details" aria-hidden="${!open}"><div class="details-inner"><div class="details-body">${a.limits.map(limit).join('')}`
    + `<dl class="facts"><dt>Signed in</dt><dd>${signedIn}</dd>${a.sessions ? `<dt>Running</dt><dd>${sessions(a.sessions)}</dd>` : ''}</dl>`
    + '</div></div></div>';
}
function panel(openIndex) {
  let html = '', section;
  for (const [index, a] of accounts.entries()) {
    if (a.section !== section) html += `<div class="cap">${section = a.section}</div>`;
    html += `<div class="item">${account(a, index === openIndex)}</div>`;
  }
  return html + `<div class="foot"><span>Updated just now</span>`
    + '<span title="Settings"><svg aria-hidden="true"><use href="#gear"/></svg></span>'
    + '<span title="Quit Turnscope"><svg aria-hidden="true"><use href="#power"/></svg></span></div>';
}

const pill = document.querySelector('.status-pill');
const panelEl = document.getElementById('panel');
document.querySelector('.clock').textContent = hourMinute.format(now);
pill.addEventListener('click', () => {
  panelEl.inert = !panelEl.inert;
  pill.setAttribute('aria-expanded', String(!panelEl.inert));
});

let expanded = 0;
panelEl.innerHTML = panel(expanded);
const firstAccount = panelEl.querySelector('.item');
function expand(index) {
  expanded = index;
  panelEl.querySelectorAll('.row').forEach((row, i) => {
    row.setAttribute('aria-expanded', String(i === index));
    row.nextElementSibling.setAttribute('aria-hidden', String(i !== index));
  });
}
panelEl.addEventListener('click', (event) => {
  const row = event.target.closest('.row');
  if (!row) return;
  const index = [...panelEl.querySelectorAll('.row')].indexOf(row);
  expand(expanded === index ? -1 : index);
});
panelEl.addEventListener('keydown', (event) => {
  if (event.key !== 'Escape') return;
  if (expanded !== -1) expand(-1);
  else {
    pill.focus();
    pill.click();
  }
});

const slider = document.getElementById('pace');
const chart = document.querySelector('.chart');
const plot = chart.querySelector('svg');
const claude = headline(accounts[0]);
const untilReset = ahead(claude.resets);
// The axes span one hour of history through reset, and the largest possible starting balance down to zero.
const duration = 60 + untilReset;
const ceiling = claude.left + Number(slider.max);
const used = ceiling - claude.left;
plot.setAttribute('viewBox', `0 0 ${duration} ${ceiling}`);
chart.style.setProperty('--now', `${60 / duration * 100}%`);
const marker = chart.querySelector('.current');
marker.textContent = amount(claude);
marker.style.top = `${used / ceiling * 100}%`;

function preview() {
  const rate = slider.valueAsNumber;
  const minutes = Math.round(60 * claude.left / rate);
  // Pace.lastHour only warns when the projection beats the reset by at least five minutes.
  const low = minutes <= untilReset - 5;
  claude.runsOut = low ? at(minutes) : null;

  const speed = `${rate}% per hour`;
  const result = low ? `Out ${span(untilReset - minutes)} early` : 'Lasts until reset';
  slider.setAttribute('aria-valuetext', speed);
  slider.style.setProperty('--fill', `${100 * (rate - slider.min) / (slider.max - slider.min)}%`);
  document.getElementById('rate').textContent = speed;
  document.querySelector('output').textContent = low ? `${runsOutIn(claude)}. ${result}.` : result;
  chart.querySelector('.result').textContent = result;
  chart.classList.toggle('low', low);

  let path = `M0 ${used - rate}`;
  for (let i = 1; i <= 12; i++) path += `H${i * 5}V${used - Math.round(rate * (12 - i) / 12)}`;
  chart.querySelector('.history').setAttribute('d', path);
  const end = low ? `${60 + minutes} ${ceiling}` : `${duration} ${used + rate * untilReset / 60}`;
  chart.querySelector('.prediction').setAttribute('d', `M60 ${used}L${end}`);
  const wait = chart.querySelector('.wait');
  wait.setAttribute('x', 60 + minutes);
  wait.setAttribute('width', low ? untilReset - minutes : 0);
  wait.setAttribute('height', ceiling);

  pill.firstElementChild.classList.toggle('low', low);
  firstAccount.innerHTML = account(accounts[0], expanded === 0);
}

const reducedMotion = matchMedia('(prefers-reduced-motion: reduce)');
const ready = accounts.filter(a => a.section === 'Ready');
const exchange = document.querySelector('.exchange');
const channels = exchange.querySelector('.channels');
const reply = exchange.querySelector('.reply');

function showReply() {
  const agent = channels.querySelector(':checked').value;
  const [own, other] = accounts.filter(a => a.agents?.includes(agent));
  const limit = headline(own);
  const icon = agent === 'Pi' ? 'pi' : own.icon;
  let answer;
  if (limit === claude) {
    answer = `We’ve got ${left(limit)} on ${own.title}. ` + (limit.runsOut
      ? `That’s about ${ahead(limit.runsOut)} minutes at this pace. ${ready[0].title} is ready in ${ready[0].agents[0]}.`
      : 'At this pace we should make it to the reset.');
  } else if (own.icon === 'opencode') {
    answer = `${own.title} has ${limit.left}% left this month and ${own.limits[0].left}% this week.`;
    if (other) answer += ` We’ve also got ${amount(other.limits[0])} in ${other.title} credits.`;
  } else {
    const hourly = own.limits.find(l => l.window === 300);
    answer = `We’ve got ${left(limit)} this week on ${own.title} and ${amount(hourly)} left in the 5-hour window.`;
  }
  reply.innerHTML = `<svg aria-hidden="true"><use href="#${icon}"/></svg><p><span class="sr">${agent} says </span>${answer}</p>`;
}
exchange.hidden = false;
channels.addEventListener('change', () => {
  showReply();
  if (!reducedMotion.matches) {
    document.querySelectorAll('.signal path').forEach((ray, i) => {
      ray.animate([{ opacity: 0, translate: '6px 6px' }, { opacity: 1 }, { opacity: 0 }], { duration: 480, delay: i * 65 });
    });
  }
});

const terminal = document.querySelector('.terminal');
const commands = document.querySelector('.commands');
const command = terminal.querySelector('.command');
const result = terminal.querySelector('.result-text');
const copy = terminal.querySelector('.copy');
const feedback = copy.querySelector('span');
let clearFeedback;

function showCommand() {
  if (commands.querySelector(':checked').value === 'json') {
    command.textContent = `turnscope --json | jq -r '
  .accounts[]
  | select(.section == "ready")
  | .title'`;
    result.textContent = ready.map(a => a.title).join('\n');
  } else {
    const note = claude.runsOut ? `At this pace it runs out ${runsOutAt(claude)}.` : 'Going faster than the clock.';
    command.textContent = 'turnscope';
    result.innerHTML = [
      accounts[0].section,
      `  ${accounts[0].title}${claude.runsOut ? ', <strong>running low</strong>' : ''}`,
      `<span>${claude.name}: ${left(claude)} with ${Math.round(timeShare(claude) * 100)}% of the time left. Resets ${moment(claude.resets)}. ${note}</span>`,
      '    …',
    ].join('\n');
  }
}
function resetCopy() {
  copy.classList.remove('copied');
  feedback.textContent = '';
}
commands.addEventListener('change', () => {
  resetCopy();
  showCommand();
  if (!reducedMotion.matches) {
    result.animate([{ opacity: .2, translate: '0 4px' }, { opacity: 1, translate: '0 0' }], 180);
  }
});
copy.addEventListener('click', async () => {
  try {
    await navigator.clipboard.writeText(command.textContent);
    copy.classList.add('copied');
    feedback.textContent = 'Copied';
  } catch {
    const selection = window.getSelection();
    selection.selectAllChildren(command);
    feedback.textContent = 'Selected';
  }
  clearTimeout(clearFeedback);
  clearFeedback = setTimeout(resetCopy, 1500);
});

// The slider has its own announcement. Only announce these examples at their controls.
for (const [controls, output] of [[channels, reply], [commands, result]]) {
  controls.addEventListener('focusin', () => output.setAttribute('aria-live', 'polite'));
  controls.addEventListener('focusout', () => output.removeAttribute('aria-live'));
}

function updateExamples() {
  showReply();
  showCommand();
}
slider.addEventListener('input', preview);
slider.addEventListener('change', updateExamples);
preview();
updateExamples();
