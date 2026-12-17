// The page: a 400–620° dial, Heat and Stop, presets, a colour wheel and the session countdown.
// All Bluetooth work is in link.js; this file only draws and handles input.
import { PeakLink, store } from './link.js';
import { PATTERN_NAMES } from './protocol.js';

const link = new PeakLink();
const $ = (id) => document.getElementById(id);

const TEMP = { min: 400, max: 620 };
const TIME = { min: 15, max: 180 };
// The four from the Peak Face design, the same as the watch app.
const PRESETS = [
  { name: 'Terp', tempF: 475, seconds: 45 },
  { name: 'Daily', tempF: 495, seconds: 50 },
  { name: 'Cloud', tempF: 525, seconds: 55 },
  { name: 'Peak', tempF: 555, seconds: 60 },
];

let targetF = clamp(store.get('targetF', 495), TEMP.min, TEMP.max);
let targetSeconds = clamp(store.get('targetSeconds', 50), TIME.min, TIME.max);
let adjusting = false;
let saveTimer = null;
let lastPeakTemp = null;
let lastPeakSeconds = null;

// ---- Dial geometry: a 270° arc from bottom left, over the top, to bottom right.

const C = 150, R = 118, START = 135, SWEEP = 270;
const point = (deg, r = R) => [C + r * Math.cos((deg * Math.PI) / 180), C + r * Math.sin((deg * Math.PI) / 180)];

function arc(fraction) {
  const f = clamp(fraction, 0, 1);
  const [x0, y0] = point(START);
  if (f < 0.002) return `M ${x0} ${y0} L ${x0} ${y0}`;
  const [x1, y1] = point(START + SWEEP * f);
  return `M ${x0} ${y0} A ${R} ${R} 0 ${SWEEP * f > 180 ? 1 : 0} 1 ${x1} ${y1}`;
}

function drawTicks() {
  const g = $('ticks');
  const parts = [];
  for (let t = TEMP.min; t <= TEMP.max; t += 20) {
    const deg = START + (SWEEP * (t - TEMP.min)) / (TEMP.max - TEMP.min);
    const [a, b] = point(deg, R + 14);
    const [c, d] = point(deg, R + 19);
    parts.push(`<line x1="${a}" y1="${b}" x2="${c}" y2="${d}"/>`);
  }
  for (const t of [TEMP.min, TEMP.max]) {
    const deg = START + (SWEEP * (t - TEMP.min)) / (TEMP.max - TEMP.min);
    const [x, y] = point(deg, R + 2);
    parts.push(`<text x="${x}" y="${y + 30}">${t}°</text>`);
  }
  g.innerHTML = parts.join('');
  $('track').setAttribute('d', arc(1));
}

/** Teal at 400°, amber at 510°, orange at 620°: the colour the dial takes, as on the watch. */
function heatColor(tempF) {
  const x = clamp(tempF, 400, 620);
  const [a, b] = x <= 510 ? [[400, 47, 224, 138], [510, 255, 176, 32]] : [[510, 255, 176, 32], [620, 255, 122, 47]];
  const k = (x - a[0]) / (b[0] - a[0]);
  const mix = (i) => Math.round(a[i] + (b[i] - a[i]) * k);
  return `rgb(${mix(1)}, ${mix(2)}, ${mix(3)})`;
}

// ---- Changing the target

function setTarget(tempF, seconds = targetSeconds, { save = true } = {}) {
  targetF = clamp(Math.round(tempF / 5) * 5, TEMP.min, TEMP.max);
  targetSeconds = clamp(Math.round(seconds / 5) * 5, TIME.min, TIME.max);
  store.set('targetF', targetF);
  store.set('targetSeconds', targetSeconds);
  if (save) saveSoon();
  render();
}

/** A second after the last change, the target is saved on the Peak, so its own button heats to it too. */
function saveSoon() {
  clearTimeout(saveTimer);
  saveTimer = setTimeout(() => {
    saveTimer = null;
    if (link.connected && !link.inSession && (link.profileTargetF !== targetF || link.profileSeconds !== targetSeconds)) {
      link.setProfile(targetF, targetSeconds);
    }
  }, 1000);
}

function dialFromPointer(event) {
  const box = $('dial').getBoundingClientRect();
  const x = ((event.clientX - box.left) / box.width) * 300 - C;
  const y = ((event.clientY - box.top) / box.height) * 300 - C;
  let off = ((Math.atan2(y, x) * 180) / Math.PI - START + 720) % 360;
  if (off > SWEEP) off = off > SWEEP + (360 - SWEEP) / 2 ? 0 : SWEEP; // the gap at the bottom snaps to the nearer end
  setTarget(TEMP.min + (off / SWEEP) * (TEMP.max - TEMP.min));
}

function wireDial() {
  const dial = $('dial');
  dial.addEventListener('pointerdown', (e) => {
    if (link.inSession) return;
    dial.setPointerCapture(e.pointerId);
    adjusting = true;
    dialFromPointer(e);
  });
  dial.addEventListener('pointermove', (e) => { if (adjusting && dial.hasPointerCapture(e.pointerId)) dialFromPointer(e); });
  const end = () => { if (adjusting) { adjusting = false; render(); } };
  dial.addEventListener('pointerup', end);
  dial.addEventListener('pointercancel', end);
  dial.addEventListener('keydown', (e) => {
    if (link.inSession) return;
    const by = { ArrowUp: 5, ArrowRight: 5, ArrowDown: -5, ArrowLeft: -5, PageUp: 25, PageDown: -25 }[e.key];
    if (by) { e.preventDefault(); setTarget(targetF + by); }
    if (e.key === 'Home') { e.preventDefault(); setTarget(TEMP.min); }
    if (e.key === 'End') { e.preventDefault(); setTarget(TEMP.max); }
  });
  // A mouse wheel or trackpad works like the watch's crown: 5° a notch.
  let wheelRest = 0;
  dial.addEventListener('wheel', (e) => {
    if (link.inSession) return;
    e.preventDefault();
    wheelRest += e.deltaY;
    if (Math.abs(wheelRest) < 30) return;
    setTarget(targetF + (wheelRest < 0 ? 5 : -5));
    wheelRest = 0;
  }, { passive: false });
}

// ---- Colour wheel

function wheelFromPointer(event) {
  const box = $('wheel').getBoundingClientRect();
  const dx = event.clientX - (box.left + box.width / 2);
  const dy = event.clientY - (box.top + box.height / 2);
  const hue = ((Math.atan2(dx, -dy) / (2 * Math.PI)) + 1) % 1;
  const saturation = Math.min(1, Math.hypot(dx, dy) / (box.width / 2));
  link.setLightColor(hue, saturation);
}

function wireWheel() {
  const wheel = $('wheel');
  wheel.addEventListener('pointerdown', (e) => { wheel.setPointerCapture(e.pointerId); wheelFromPointer(e); });
  wheel.addEventListener('pointermove', (e) => { if (wheel.hasPointerCapture(e.pointerId)) wheelFromPointer(e); });
  wheel.addEventListener('keydown', (e) => {
    const { hue, saturation } = link.light;
    const moves = { ArrowRight: [1 / 72, 0], ArrowLeft: [-1 / 72, 0], ArrowUp: [0, 0.05], ArrowDown: [0, -0.05] };
    const m = moves[e.key];
    if (!m) return;
    e.preventDefault();
    link.setLightColor(hue + m[0], saturation + m[1]);
  });

  const patterns = $('patterns');
  for (const [key, name] of Object.entries(PATTERN_NAMES)) {
    const b = document.createElement('button');
    b.textContent = name;
    b.dataset.pattern = key;
    b.addEventListener('click', () => link.choosePattern(key));
    patterns.append(b);
  }
  $('lightsOffBtn').addEventListener('click', () => link.turnLightsOff());
  $('lightsOnBtn').addEventListener('click', () => link.turnLightsOn());
  $('glowChk').addEventListener('change', (e) => link.setGlowWhileIdle(e.target.checked));
}

// ---- Buttons

function wireButtons() {
  const presets = $('presets');
  for (const p of PRESETS) {
    const b = document.createElement('button');
    b.className = 'preset';
    b.innerHTML = `<b>${p.name}</b><span>${p.tempF}°</span><span class="sep"> · </span><span>${p.seconds} s</span>`;
    b.addEventListener('click', () => { if (!link.inSession) setTarget(p.tempF, p.seconds); });
    presets.append(b);
  }
  for (const b of document.querySelectorAll('[data-step]')) {
    b.addEventListener('click', () => {
      if (link.inSession) return;
      const by = Number(b.dataset.by);
      if (b.dataset.step === 'temp') setTarget(targetF + by); else setTarget(targetF, targetSeconds + by);
    });
  }
  $('heatBtn').addEventListener('click', () => {
    clearTimeout(saveTimer);
    saveTimer = null;
    link.heat(targetF, targetSeconds);
  });
  $('stopBtn').addEventListener('click', () => link.stopHeat());
  $('findBtn').addEventListener('click', () => link.choose());
  $('allBtn').addEventListener('click', () => link.choose({ all: true }));
  $('reconnectBtn').addEventListener('click', () => link.connect());
  $('disconnectBtn').addEventListener('click', () => link.disconnect());
  $('demoBtn').addEventListener('click', () => link.startDemo());
  $('copyLogBtn').addEventListener('click', async () => {
    try { await navigator.clipboard.writeText(link.log.join('\n')); $('copyLogBtn').textContent = 'Copied'; } catch { $('copyLogBtn').textContent = 'Copy failed'; }
    setTimeout(() => { $('copyLogBtn').textContent = 'Copy log'; }, 1500);
  });
  $('log').closest('details').addEventListener('toggle', render);
}

function checkSupport() {
  let message = '';
  if (!window.isSecureContext) {
    message = 'Browsers only allow Bluetooth on https pages or on localhost. Open this page from one of those.';
  } else if (!navigator.bluetooth) {
    const ios = /iPhone|iPad|iPod/.test(navigator.userAgent) || (navigator.platform === 'MacIntel' && navigator.maxTouchPoints > 1);
    message = ios
      ? 'Safari and the other iPhone browsers can\'t use Bluetooth. Open this page in a Bluetooth browser such as Bluefy.'
      : 'This browser can\'t use Bluetooth. Open this page in Chrome or Edge.';
  }
  if (message) {
    $('unsupported').textContent = message + ' You can still try the demo.';
    $('unsupported').hidden = false;
    $('findBtn').disabled = true;
    $('allBtn').hidden = true;
  }
}

// ---- Drawing

function render() {
  const L = link;
  const connected = L.connected;
  const busy = ['choosing', 'connecting', 'unlocking'].includes(L.stage);

  // Adopt what the Peak reports, unless you are changing it right now (the watch does the same).
  if (L.profileTargetF != null && L.profileTargetF !== lastPeakTemp) {
    lastPeakTemp = L.profileTargetF;
    if (!adjusting && !saveTimer && L.profileTargetF !== targetF) setTarget(L.profileTargetF, targetSeconds, { save: false });
  }
  if (L.profileSeconds != null && L.profileSeconds !== lastPeakSeconds) {
    lastPeakSeconds = L.profileSeconds;
    if (!adjusting && !saveTimer && L.profileSeconds !== targetSeconds) setTarget(targetF, L.profileSeconds, { save: false });
  }

  // Status pill and connect card
  const pill = $('pill');
  pill.className = 'pill' + (connected ? ' on' : busy ? ' busy' : L.stage === 'stopped' ? ' bad' : '');
  $('pillText').textContent = connected
    ? (L.demo ? 'Demo' : `Connected${L.battery != null ? ` · ${L.battery}%` : ''}`)
    : busy ? 'Connecting…' : L.stage === 'stopped' ? 'Not connected' : 'Not connected';
  $('headline').textContent = L.headline;
  $('hint').textContent = L.hint;
  $('hint').hidden = !L.hint;
  $('findBtn').hidden = connected || busy;
  $('reconnectBtn').hidden = !(L.stage === 'stopped' && L.device);
  $('disconnectBtn').hidden = !(connected || busy);
  $('disconnectBtn').textContent = L.demo ? 'End demo' : busy ? 'Cancel' : 'Disconnect';
  $('demoBtn').hidden = connected || busy;
  $('allBtn').hidden = connected || busy || !navigator.bluetooth;
  $('facts').hidden = !connected;
  $('factName').textContent = L.deviceName || '–';
  $('factBattery').textContent = L.battery != null ? `${L.battery}%` : '–';
  $('factChamber').textContent = L.chamberF != null ? `${L.chamberF}°F` : '–';
  $('factFirmware').textContent = L.firmware || '–';

  // Dial
  const inSession = L.inSession;
  const wrap = document.querySelector('.dial-wrap');
  wrap.classList.toggle('session', inSession);
  wrap.classList.toggle('adjusting', adjusting);
  wrap.classList.toggle('disabled', !connected);
  let fraction, color, lineA, big, lineB;
  const target = L.profileTargetF ?? targetF;
  if (inSession && L.heatState === 7) {
    fraction = L.sessionProgress();
    color = heatColor(target);
    lineA = 'Heating';
    big = L.chamberF != null ? `${L.chamberF}°` : '…';
    lineB = `to ${target}°`;
  } else if (inSession) {
    fraction = L.sessionProgress();
    color = heatColor(target);
    const left = L.remaining();
    lineA = 'Session';
    big = left != null ? clock(Math.ceil(left)) : `${target}°`;
    lineB = `${target}°`;
  } else {
    fraction = (targetF - TEMP.min) / (TEMP.max - TEMP.min);
    color = adjusting ? 'var(--accent)' : heatColor(targetF);
    const preset = PRESETS.find((p) => p.tempF === targetF && p.seconds === targetSeconds);
    const chamber = L.chamberF != null ? `chamber ${L.chamberF}°` : '';
    lineA = !connected ? 'Not connected'
      : L.heatState === 9 ? `Cooling · ${L.chamberF ?? ''}°`
      : [preset ? preset.name : 'Custom', chamber].filter(Boolean).join(' · ');
    big = `${targetF}°`;
    lineB = `${targetSeconds} s session`;
  }
  $('fill').setAttribute('d', arc(fraction));
  $('fill').style.stroke = color;
  const [kx, ky] = point(START + SWEEP * clamp((targetF - TEMP.min) / (TEMP.max - TEMP.min), 0, 1));
  $('knob').setAttribute('cx', kx);
  $('knob').setAttribute('cy', ky);
  $('dial').setAttribute('aria-valuenow', targetF);
  $('dial').setAttribute('aria-valuetext', `${targetF} degrees`);
  $('lineA').textContent = lineA;
  $('big').textContent = big;
  $('lineB').textContent = lineB;

  $('heatBtn').hidden = inSession;
  $('heatBtn').disabled = !connected;
  $('heatBtn').textContent = connected ? `Heat to ${targetF}°` : 'Heat';
  $('stopBtn').hidden = !inSession;
  for (const [i, b] of [...$('presets').children].entries()) {
    const p = PRESETS[i];
    b.setAttribute('aria-pressed', String(p.tempF === targetF && p.seconds === targetSeconds));
    b.disabled = inSession;
  }
  $('tempOut').textContent = `${targetF}°F`;
  $('timeOut').textContent = `${targetSeconds} s`;
  for (const b of document.querySelectorAll('[data-step]')) {
    const by = Number(b.dataset.by);
    const value = b.dataset.step === 'temp' ? targetF : targetSeconds;
    const range = b.dataset.step === 'temp' ? TEMP : TIME;
    b.disabled = inSession || (by < 0 ? value <= range.min : value >= range.max);
  }

  // Lights
  const off = L.lightsOff ?? L.wantsLightsOff ?? false;
  $('lightsOffBtn').setAttribute('aria-pressed', String(off));
  $('lightsOnBtn').setAttribute('aria-pressed', String(!off));
  $('wheel').classList.toggle('off', off);
  const { hue, saturation, pattern, glowWhileIdle } = L.light;
  const angle = hue * 2 * Math.PI;
  const dot = $('wheelDot');
  dot.style.left = `${50 + 50 * saturation * Math.sin(angle)}%`;
  dot.style.top = `${50 - 50 * saturation * Math.cos(angle)}%`;
  const [r, g, b] = L.lightRGB;
  dot.style.background = `rgb(${r}, ${g}, ${b})`;
  $('wheel').setAttribute('aria-valuenow', Math.round(hue * 360));
  $('wheel').setAttribute('aria-valuetext', L.lightLabel);
  $('swatch').style.background = off ? '#1e2522' : pattern === 'disco' ? 'conic-gradient(#f00, #ff8000, #ff0, #0f0, #0050ff, #b400ff, #f00)' : `rgb(${r}, ${g}, ${b})`;
  $('lightLabel').textContent = off ? 'Lights off' : L.lightLabel;
  for (const btn of $('patterns').children) btn.setAttribute('aria-pressed', String(btn.dataset.pattern === pattern));
  $('glowChk').checked = glowWhileIdle;
  $('lightsStatus').textContent = L.lightsStatus;

  // Log (only drawn while open)
  const details = $('log').closest('details');
  if (details.open) {
    const log = $('log');
    const atBottom = log.scrollTop + log.clientHeight >= log.scrollHeight - 20;
    log.textContent = L.log.join('\n');
    if (atBottom) log.scrollTop = log.scrollHeight;
  }
}

function clock(seconds) { return `${Math.floor(seconds / 60)}:${String(seconds % 60).padStart(2, '0')}`; }
function clamp(x, lo, hi) { return Math.min(hi, Math.max(lo, x)); }

// ---- Start

drawTicks();
wireDial();
wireWheel();
wireButtons();
checkSupport();
link.addEventListener('change', render);
setInterval(() => { if (link.inSession) render(); }, 250);
render();
if (new URLSearchParams(location.search).has('demo')) link.startDemo();
