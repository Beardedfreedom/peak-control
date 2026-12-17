// Finds a Puffco Peak Pro over Web Bluetooth, pairs, unlocks it and drives it.
//
// The steps and their order are the same as PeakLink.swift in the Peak Control watch app:
// connect → read the version characteristic → subscribe to replies → ask for the access seed →
// answer with the unlock token → read and write paths, one command in flight at a time.
import * as P from './protocol.js';

const PAIRING_WINDOW_MS = 120_000;
const PREVIEW_SECONDS = 8;
const MAX_SEED_TRIES = 30;          // about a minute at 2 s each
const COMMAND_TIMEOUT_MS = 2000;
const LIGHT_PATHS = [P.PATH.sessionColor, P.PATH.stealth, P.PATH.lanternCommand, P.PATH.lanternColor, P.PATH.lanternTime];

// Settings kept in this browser between visits.
export const store = {
  get(key, fallback) {
    try { const v = localStorage.getItem('peak.' + key); return v === null ? fallback : JSON.parse(v); } catch { return fallback; }
  },
  set(key, value) {
    try { value === undefined ? localStorage.removeItem('peak.' + key) : localStorage.setItem('peak.' + key, JSON.stringify(value)); } catch { /* private mode */ }
  },
};

export class PeakLink extends EventTarget {
  constructor() {
    super();
    this.started = performance.now();
    this.log = [];
    this.stage = 'idle'; // idle, choosing, connecting, unlocking, unlocked, stopped
    this.headline = 'Not connected';
    this.hint = 'Wake the Peak, then press Find Peak.';
    this.device = null;
    this.generation = 0;
    this.commandToken = 0;
    this.lightSendToken = 0;
    this.demo = false;
    this.light = {
      hue: store.get('lightHue', 0.42),
      saturation: store.get('lightSaturation', 0.8),
      pattern: store.get('lightPattern', 'solid'),
      glowWhileIdle: store.get('glowWhileIdle', false),
    };
    this.lightsStatus = '';
    this.clearLink();
  }

  // ---- What the page reads

  get connected() { return this.stage === 'unlocked'; }
  /** True while the Peak is heating (7) or in its session (8). */
  get inSession() { return this.connected && (this.heatState === 7 || this.heatState === 8); }
  get lightRGB() { return P.rgb(this.light.hue, this.light.saturation); }
  get lightLabel() {
    const hex = '#' + this.lightRGB.map((x) => x.toString(16).padStart(2, '0')).join('').toUpperCase();
    return this.light.pattern === 'disco' ? 'Disco' : `${hex} · ${P.PATTERN_NAMES[this.light.pattern]}`;
  }
  /** Lights off (stealth) or on, as last chosen in this browser; undefined until a choice is made. */
  get wantsLightsOff() { return store.get('lightsOff', undefined); }

  /** Seconds left in the session, from the Peak's own timer when it has reported one. */
  remaining(now = Date.now()) {
    if (this.heatState !== 8) return null;
    if (this.sessionTotal > 1 && this.sessionElapsed != null) {
      return Math.max(0, this.sessionTotal - (this.sessionElapsed + (now - this.elapsedAt) / 1000));
    }
    if (this.activeSince && this.profileSeconds) return Math.max(0, this.profileSeconds - (now - this.activeSince) / 1000);
    return null;
  }

  /** 0…1 for the ring: chamber temperature while heating, time left during the session. */
  sessionProgress(now = Date.now()) {
    if (this.heatState === 7 && this.chamberF != null && this.profileTargetF > 80) {
      return Math.min(1, Math.max(0, (this.chamberF - 80) / (this.profileTargetF - 80)));
    }
    const left = this.remaining(now);
    if (left == null) return 0;
    const total = this.sessionTotal > 1 ? this.sessionTotal : this.profileSeconds || 0;
    return total > 0 ? Math.min(1, Math.max(0, left / total)) : 0;
  }

  // ---- Buttons

  /** Opens the browser's device list. `all` lists every nearby device, for a Peak with an unusual name. */
  async choose({ all = false } = {}) {
    this.generation++;
    this.dropLink(false);
    this.demo = false;
    if (!navigator.bluetooth) return this.fail('This browser has no Bluetooth', 'Use Chrome or Edge, or a Bluetooth browser on iPhone.');
    try {
      if (!(await navigator.bluetooth.getAvailability())) {
        return this.fail('Bluetooth is off or not allowed', 'Turn Bluetooth on. On a Mac also check System Settings → Privacy & Security → Bluetooth for your browser.');
      }
    } catch { /* not every browser has getAvailability */ }
    this.set('choosing', 'Pick your Peak', 'Choose it in the browser\'s list, then press Pair or Connect.');
    const optionalServices = [P.LORAX_SERVICE, ...P.CLASSIC_SERVICES];
    const options = all
      ? { acceptAllDevices: true, optionalServices }
      : {
          filters: [{ services: [P.LORAX_SERVICE] }, { namePrefix: 'Peak' }, { namePrefix: 'PEAK' }, { namePrefix: 'Puffco' }, { namePrefix: 'PUFFCO' }],
          optionalServices,
        };
    let device;
    try {
      device = await navigator.bluetooth.requestDevice(options);
    } catch (e) {
      if (e.name === 'NotFoundError') {
        return this.set('idle', 'No Peak picked', 'A Peak that is asleep, or connected to a watch or phone, doesn\'t show up. Wake it, close the other app, and try again. Not in the list? Try "Show all devices".');
      }
      return this.fail('Bluetooth error', `${e.name}: ${e.message}`);
    }
    this.device = device;
    if (!device._peakListening) {
      device._peakListening = true;
      device.addEventListener('gattserverdisconnected', () => this.onDisconnected(device));
    }
    this.add(`Picked '${device.name || 'unnamed device'}'`);
    return this.connect();
  }

  /** Connects to the Peak picked earlier, without the device list. */
  async connect() {
    if (!this.device) return this.choose();
    const run = ++this.generation;
    this.dropLink(false);
    this.runEnds = Date.now() + PAIRING_WINDOW_MS;
    this.needsPairing = false;
    this.pairingRefusals = 0;
    this.failedConnects = 0;
    this.set('connecting', 'Connecting', 'Keep this device close to the Peak.');
    clearInterval(this.ticker);
    this.ticker = setInterval(() => this.tick(run), 1000);
    await this.openLink(run);
  }

  disconnect() {
    this.generation++;
    this.dropLink(true);
    this.set('idle', 'Disconnected', 'Press Find Peak to connect again.');
  }

  /** Writes the heat profile (target and length) without starting it. The Peak's own button then heats to it too. */
  setProfile(tempF, seconds) {
    if (!this.connected) return;
    this.enqueueProfile(clamp(tempF, 400, 620), clamp(seconds, 15, 180));
    this.pump();
  }

  /** Writes the profile, then sends the start command. */
  heat(tempF, seconds) {
    if (!this.connected) return;
    this.enqueueProfile(clamp(tempF, 400, 620), clamp(seconds, 15, 180));
    this.queue.push({ kind: 'write', path: P.PATH.modeCommand, data: Uint8Array.from([P.START_HEAT]), note: 'start heat' });
    if (this.demo) return this.demoHeat();
    this.pump();
  }

  stopHeat() {
    if (!this.connected) return;
    // Stop jumps the queue: anything waiting (including a pending start) is dropped first.
    this.queue = [{ kind: 'write', path: P.PATH.modeCommand, data: Uint8Array.from([P.STOP_HEAT]), note: 'stop heat' }];
    if (this.demo) return this.demoStop();
    this.pump();
  }

  /** Turns the Peak's lights off (stealth), and remembers the choice in this browser. */
  turnLightsOff() {
    this.lightSendToken++;
    store.set('lightsOff', true);
    if (this.demo) { this.lightsOff = true; this.lightsStatus = 'Demo: nothing sent'; return this.changed(); }
    if (!this.connected) { this.lightsStatus = 'Saved here; sent when the Peak connects'; return this.changed(); }
    this.lightsStatus = 'Turning lights off…';
    this.queue = this.queue.filter((q) => !(q.kind === 'write' && LIGHT_PATHS.includes(q.path)));
    this.pendingLightLabel = null;
    this.enqueueLights(true);
    this.pump();
    this.changed();
  }

  /** Lights back on in the chosen colour. */
  turnLightsOn() { this.sendLights(); }

  setLightColor(hue, saturation) {
    this.light.hue = hue - Math.floor(hue);
    this.light.saturation = clamp(saturation, 0, 1);
    store.set('lightHue', this.light.hue);
    store.set('lightSaturation', this.light.saturation);
    this.scheduleLightSend();
  }

  choosePattern(pattern) {
    this.light.pattern = pattern;
    store.set('lightPattern', pattern);
    this.scheduleLightSend();
  }

  setGlowWhileIdle(on) {
    this.light.glowWhileIdle = on;
    store.set('glowWhileIdle', on);
    this.scheduleLightSend();
  }

  // ---- Demo: made-up readings so the page can be tried without a Peak

  startDemo() {
    this.generation++;
    this.dropLink(false);
    this.device = null;
    this.demo = true;
    Object.assign(this, {
      battery: 69, firmware: '33', deviceName: 'Demo Peak', profileTargetF: 495, profileSeconds: 50,
      lightsOff: this.wantsLightsOff ?? false, heatState: 5, chamberF: 76,
    });
    this.set('unlocked', 'Demo', 'Made-up readings: no Peak is connected and nothing is sent.');
    this.add('Demo mode: no Bluetooth');
    clearInterval(this.demoTimer);
    this.demoTimer = setInterval(() => this.demoTick(), 250);
  }

  demoHeat() {
    this.queue = [];
    this.heatState = 7;
    this.add('Demo: heating');
    this.changed();
  }

  demoStop() {
    this.queue = [];
    this.heatState = 9;
    this.sessionTotal = this.sessionElapsed = this.activeSince = null;
    this.add('Demo: stopped');
    this.changed();
  }

  demoTick() {
    if (!this.demo) return clearInterval(this.demoTimer);
    const now = Date.now();
    if (this.heatState === 7) {
      this.chamberF = Math.min(this.profileTargetF, this.chamberF + 9);
      if (this.chamberF >= this.profileTargetF) {
        this.heatState = 8;
        this.activeSince = now;
        this.sessionTotal = this.profileSeconds;
        this.sessionElapsed = 0;
        this.elapsedAt = now;
      }
    } else if (this.heatState === 8) {
      this.sessionElapsed = (now - this.activeSince) / 1000;
      this.elapsedAt = now;
      if (this.sessionElapsed >= this.sessionTotal) this.demoStop();
    } else if (this.chamberF > 76) {
      this.chamberF = Math.max(76, this.chamberF - 6);
      if (this.heatState === 9 && this.chamberF < 200) this.heatState = 5;
    }
    this.changed();
  }

  // ---- Connecting

  async openLink(run) {
    const startedAt = performance.now();
    try {
      const server = await this.device.gatt.connect();
      if (run !== this.generation) return;
      this.add(`Connected after ${((performance.now() - startedAt) / 1000).toFixed(1)} s. Reading services`);
      let service;
      try {
        service = await server.getPrimaryService(P.LORAX_SERVICE);
      } catch {
        for (const classic of P.CLASSIC_SERVICES) {
          try { await server.getPrimaryService(classic); return this.fail('Older Peak firmware', 'This Peak speaks the older protocol. This page only covers the current one.'); } catch { /* keep looking */ }
        }
        return this.fail('Not a Peak Pro', 'No Puffco service on this device.');
      }
      let version = null;
      this.command = this.reply = null;
      for (const c of await service.getCharacteristics()) {
        const id = c.uuid.toLowerCase();
        this.add(`  ${id.slice(0, 8)} ${describeProperties(c.properties)}`);
        if (id.startsWith(P.PREFIX.version)) version = c;
        if (id.startsWith(P.PREFIX.command)) this.command = c;
        if (id.startsWith(P.PREFIX.reply)) this.reply = c;
      }
      if (!this.command || !this.reply) return this.fail('Peak service is missing parts', 'The command or reply channel was not found.');
      this.set('unlocking', 'Pairing and unlocking', 'If your computer or phone asks to pair, accept.');
      // Reading the version first is what the ESP32 build does to prime the Peak.
      if (version) {
        try { this.add(`Lorax version: ${P.hex(bytesOf(await version.readValue()))}`); } catch (e) { this.add(`Version read failed: ${e.message}`); }
      }
      if (run !== this.generation) return;
      if (this.replyListener) this.reply.removeEventListener('characteristicvaluechanged', this.replyListener);
      this.replyListener = (event) => this.handleReply(bytesOf(event.target.value));
      this.reply.addEventListener('characteristicvaluechanged', this.replyListener);
      await this.subscribe(run);
    } catch (e) {
      if (run !== this.generation) return;
      this.failedConnects++;
      this.add(`Connection failed: ${e.name}: ${e.message}`);
      if (Date.now() < this.runEnds && this.failedConnects < 8) {
        setTimeout(() => { if (run === this.generation) this.openLink(run); }, 1500);
      } else {
        this.fail('Could not connect', 'Wake the Peak and try again. If a watch or phone app is connected to it, close that app first.');
      }
    }
  }

  async subscribe(run) {
    try {
      await this.reply.startNotifications();
    } catch (e) {
      if (run === this.generation) this.waitForPairing(run, 'subscribe', e);
      return;
    }
    if (run !== this.generation) return;
    this.add('Subscribed to replies');
    // Short settle time before the first command, as on the ESP32 (150 ms).
    setTimeout(() => this.askForSeed(run), 200);
  }

  askForSeed(run) {
    if (run !== this.generation || this.stage !== 'unlocking' || !this.device?.gatt.connected) return;
    this.seedTries = 0;
    this.inflight = null;
    this.queue = [{ kind: 'seed' }];
    this.pump();
  }

  /** The Peak answered "this link is not encrypted": it wants pairing mode. Stay connected and keep asking. */
  waitForPairing(run, retry, error) {
    this.inflight = null;
    this.commandToken++;
    this.queue = [];
    this.pairingRefusals++;
    if (!this.needsPairing) {
      this.needsPairing = true;
      this.runEnds = Math.max(this.runEnds, Date.now() + PAIRING_WINDOW_MS);
      this.add(`The Peak wants an encrypted link (${error.message}). Staying connected and asking again every 2.5 s`);
    }
    this.hint = 'Now hold the Peak\'s button about 7 s until it flashes blue. If asked to pair, accept.';
    this.changed();
    setTimeout(() => {
      if (run !== this.generation || this.stage !== 'unlocking' || !this.device?.gatt.connected) return;
      if (retry === 'subscribe') this.subscribe(run); else this.askForSeed(run);
    }, 2500);
  }

  tick(run) {
    if (run !== this.generation) return clearInterval(this.ticker);
    const waitingToPair = this.stage === 'unlocking' && this.needsPairing;
    if (this.stage !== 'connecting' && !waitingToPair) return;
    const left = Math.max(0, Math.round((this.runEnds - Date.now()) / 1000));
    this.headline = `${waitingToPair ? 'Waiting for blue' : 'Connecting'} · ${Math.floor(left / 60)}:${String(left % 60).padStart(2, '0')}`;
    this.changed();
    if (left > 0) return;
    if (waitingToPair) this.fail('Pairing did not go through', `The Peak refused an encrypted link ${this.pairingRefusals} times. Hold its button about 7 s until it flashes blue, then try again.`);
    else this.fail('Could not connect', 'Wake the Peak and try again.');
  }

  onDisconnected(device) {
    if (device !== this.device) return;
    if (this.ignoreNextDisconnect) { this.ignoreNextDisconnect = false; return; }
    this.add('Disconnected');
    if (this.stage === 'unlocked') return this.fail('Link dropped', 'Press Reconnect.');
    if ((this.stage === 'connecting' || this.stage === 'unlocking') && Date.now() < this.runEnds && this.failedConnects < 8) {
      // Lost before the unlock: ask again, as the watch does.
      const run = this.generation;
      this.failedConnects++;
      this.clearLink();
      this.set('connecting', 'Connecting again', this.hint);
      setTimeout(() => { if (run === this.generation) this.openLink(run); }, 1500);
    }
  }

  // ---- Commands

  pump() {
    if (this.demo) { this.queue = []; return; }
    if (this.inflight || this.writing || !this.queue.length || !this.command || !this.device?.gatt.connected) return;
    const op = this.queue.shift();
    this.seq = this.seq === 0xffff ? 1 : this.seq + 1;
    let packet;
    switch (op.kind) {
      case 'seed':
        this.seedTries++;
        if (!this.needsPairing && this.seedTries <= 3) this.add(`→ ask for access seed (try ${this.seedTries})`);
        packet = P.packet(this.seq, P.OP.getAccessSeed);
        break;
      case 'unlock':
        this.add(`→ unlock${op.legacy ? ' with the older key' : ''}`);
        packet = P.packet(this.seq, P.OP.unlockAccess, op.token);
        break;
      case 'read':
        packet = P.packet(this.seq, P.OP.readShort, P.readPayload(op.path));
        break;
      default:
        this.add(`→ ${op.note}`);
        packet = P.packet(this.seq, P.OP.writeShort, P.writePayload(op.path, op.data, op.offset ?? 0, op.flags ?? 0));
    }
    this.inflight = { seq: this.seq, op };
    const token = ++this.commandToken;
    const run = this.generation;
    this.writing = true;
    // A write that expects an answer is the one that makes the computer pair and reports a refusal.
    const write = this.command.properties.write ? this.command.writeValueWithResponse(packet) : this.command.writeValueWithoutResponse(packet);
    write.then(
      () => {},
      (e) => { if (token === this.commandToken && run === this.generation) this.writeFailed(op, e, run); },
    ).finally(() => { this.writing = false; this.pump(); });
    setTimeout(() => { if (token === this.commandToken && this.inflight) this.timedOut(); }, COMMAND_TIMEOUT_MS);
  }

  writeFailed(op, error, run) {
    if (this.stage === 'unlocking') return this.waitForPairing(run, 'seed', error);
    this.inflight = null;
    this.commandToken++;
    this.add(`Write refused: ${error.message}`);
    if (op.kind === 'write') {
      if (LIGHT_PATHS.includes(op.path)) this.lightsStatus = 'Not sent. Try again.';
      this.dropQueuedWrites();
    }
    this.changed();
  }

  timedOut() {
    const stuck = this.inflight;
    if (!stuck) return;
    this.inflight = null;
    switch (stuck.op.kind) {
      case 'seed':
        // A pairing prompt can sit on screen for a while, and the Peak answers nothing until it is accepted.
        if (this.seedTries < MAX_SEED_TRIES) {
          if (this.seedTries <= 3 || this.seedTries % 5 === 0) this.add(`No seed yet (try ${this.seedTries}): asking again`);
          this.queue.unshift({ kind: 'seed' });
        } else {
          return this.fail('Peak did not answer', 'Connected, but the Peak stayed silent. Hold its button about 7 s until it flashes blue, then try again.');
        }
        break;
      case 'unlock':
        return this.fail('No answer to the unlock', 'Try again with the Peak in pairing mode (blue).');
      case 'read':
        this.add(`No answer reading ${stuck.op.path}`);
        break;
      default:
        this.add(`✗ ${stuck.op.note}: no answer`);
        if (LIGHT_PATHS.includes(stuck.op.path)) { this.lightsStatus = 'No answer. Try again.'; this.pendingLightLabel = null; }
        this.dropQueuedWrites();
    }
    this.changed();
    this.pump();
  }

  handleReply(bytes) {
    const answer = P.parseReply(bytes);
    if (!answer) return;
    const current = this.inflight;
    if (!current || current.seq !== answer.seq) {
      // The Peak repeats some notifications; only mention replies that are new.
      if (answer.seq !== this.lastHandledSeq) this.add(`Unexpected reply seq ${answer.seq} status ${answer.status}`);
      return;
    }
    this.inflight = null;
    this.commandToken++;
    this.lastHandledSeq = answer.seq;
    const op = current.op;
    switch (op.kind) {
      case 'seed':
        if (answer.status === 0 && answer.payload.length >= 16) {
          const seed = answer.payload.slice(0, 16);
          this.add(this.needsPairing ? `← access seed received after ${this.pairingRefusals} refusals: the link is encrypted now` : '← access seed received');
          this.needsPairing = false;
          const run = this.generation;
          Promise.all([P.unlockToken(seed), P.unlockToken(seed, true)]).then(([token, legacyToken]) => {
            if (run !== this.generation) return;
            this.legacyToken = legacyToken;
            this.queue.unshift({ kind: 'unlock', legacy: false, token });
            this.pump();
          });
          return;
        }
        if (this.seedTries < MAX_SEED_TRIES) {
          this.add(`← seed request answered with status ${answer.status}, ${answer.payload.length} bytes`);
          this.queue.unshift({ kind: 'seed' });
        } else {
          return this.fail('Peak would not give a seed', `Status ${answer.status}. Try again with the Peak in pairing mode (blue).`);
        }
        break;
      case 'unlock':
        if (answer.status === 0) this.unlocked();
        else if (!op.legacy) {
          this.add(`← unlock refused (status ${answer.status}): trying the older key`);
          this.queue.unshift({ kind: 'unlock', legacy: true, token: this.legacyToken });
        } else {
          return this.fail('Peak refused the unlock', `Both keys were refused (status ${answer.status}). The firmware may have changed.`);
        }
        break;
      case 'read':
        if (answer.status === 0) this.apply(op.path, answer.payload);
        else this.add(`← ${op.path} status ${answer.status}`);
        break;
      default:
        if (answer.status === 0) {
          this.add(`← ✓ ${op.note}`);
          if (op.path === P.PATH.stealth) {
            const off = op.data[0] === 1;
            this.lightsOff = off;
            if (off) this.lightsStatus = 'Lights off · saved';
            else if (!this.pendingLightLabel) this.lightsStatus = 'Lights on · saved';
          }
          // The last piece of a colour set: both the glow and the session colour are stored.
          if (op.path === P.PATH.sessionColor && this.pendingLightLabel && !this.queue.some((q) => q.path === P.PATH.sessionColor)) {
            this.lightsStatus = 'Saved on the Peak';
            this.pendingLightLabel = null;
          }
        } else {
          this.add(`← ✗ ${op.note} refused (status ${answer.status})`);
          if (LIGHT_PATHS.includes(op.path)) { this.lightsStatus = `Refused (status ${answer.status})`; this.pendingLightLabel = null; }
          this.dropQueuedWrites();
        }
    }
    this.changed();
    this.pump();
  }

  /** A refused or unanswered write cancels the writes behind it, so a heat start never follows a profile the Peak did not accept. */
  dropQueuedWrites() { this.queue = this.queue.filter((q) => q.kind !== 'write'); }

  unlocked() {
    this.add('← UNLOCKED. This browser is talking to the Peak.');
    this.set('unlocked', 'Connected', '');
    clearInterval(this.ticker);
    this.lightPreferenceApplied = false;
    const p = P.PATH;
    for (const path of [p.name, p.firmware, p.battery, p.charging, p.heatState, p.chamberTemp, p.profileTemp, p.profileTime, p.stealth]) {
      this.queue.push({ kind: 'read', path });
    }
    this.pollTick = 0;
    clearInterval(this.pollTimer);
    this.pollTimer = setInterval(() => this.poll(), 1000);
  }

  poll() {
    if (!this.connected || this.inflight || this.queue.length) return;
    this.pollTick++;
    this.queue.push({ kind: 'read', path: P.PATH.heatState }, { kind: 'read', path: P.PATH.chamberTemp });
    if (this.heatState === 7 || this.heatState === 8) {
      this.queue.push({ kind: 'read', path: P.PATH.elapsed }, { kind: 'read', path: P.PATH.total });
    }
    if (this.pollTick % 20 === 0) this.queue.push({ kind: 'read', path: P.PATH.battery });
    this.pump();
  }

  apply(path, payload) {
    const p = P.PATH;
    const f = P.float32(payload);
    switch (path) {
      case p.name:
        this.deviceName = P.text(payload);
        this.add(`← name: ${this.deviceName || '(empty)'}`);
        break;
      case p.firmware: {
        // Text when it is text, otherwise a small number (a Peak Pro answered the byte 0x21 = 33).
        const t = P.text(payload);
        const readable = t.length >= 2 && /^[\x20-\x7e]+$/.test(t);
        this.firmware = readable ? t : String(P.number(payload) ?? P.hex(payload));
        this.add(`← firmware: ${this.firmware}`);
        break;
      }
      case p.battery:
        if (f == null || f < 0 || f > 100) return this.add(`← battery: odd reply ${P.hex(payload)}`);
        if (this.battery !== Math.round(f)) this.add(`← battery: ${Math.round(f)}%`);
        this.battery = Math.round(f);
        break;
      case p.charging:
        this.charging = payload.length ? payload[0] : null;
        break;
      case p.chamberTemp:
        if (f == null || f < 0 || f > 450) return this.add(`← chamber: odd reply ${P.hex(payload)}`);
        if (this.chamberF == null) this.add(`← chamber: ${P.fahrenheitFromC(f)}°F`);
        this.chamberF = P.fahrenheitFromC(f);
        break;
      case p.heatState: {
        if (payload.length !== 1) return this.add(`← state: odd reply ${P.hex(payload)}`);
        const state = payload[0];
        if (this.heatState !== state) {
          this.add(`← state: ${state} (${P.describeState(state)})`);
          this.sessionElapsed = null;
          if (state === 8) this.activeSince = Date.now();
          if (state !== 7 && state !== 8) { this.sessionTotal = null; this.activeSince = null; }
        }
        this.heatState = state;
        break;
      }
      case p.elapsed:
        // Between sessions the Peak reports +infinity: no timer running.
        if (P.same(payload, P.INFINITY_BYTES)) { this.sessionElapsed = null; break; }
        if (f == null || f < 0 || f > 600) return this.add(`← timer: odd reply ${P.hex(payload)}`);
        this.sessionElapsed = f;
        this.elapsedAt = Date.now();
        break;
      case p.total:
        if (P.same(payload, P.INFINITY_BYTES)) { this.sessionTotal = null; break; }
        if (f == null || f < 0 || f > 600) return this.add(`← timer: odd reply ${P.hex(payload)}`);
        if (this.sessionTotal !== f) this.add(`← timer total ${f.toFixed(1)} s`);
        this.sessionTotal = f;
        break;
      case p.stealth: {
        if (payload.length !== 1) return this.add(`← lights setting: odd reply ${P.hex(payload)}`);
        this.lightsOff = payload[0] !== 0;
        this.add(`← Peak lights: ${this.lightsOff ? 'off (stealth)' : 'on'}`);
        // Bring the Peak in line with the choice remembered in this browser, once per connection.
        if (!this.lightPreferenceApplied) {
          this.lightPreferenceApplied = true;
          const want = this.wantsLightsOff;
          if (want !== undefined && want !== this.lightsOff) this.enqueueLights(want);
        }
        break;
      }
      case p.profileTemp:
        if (f != null) { this.profileTargetF = P.fahrenheitFromC(f); this.add(`← profile 0 target: ${this.profileTargetF}°F`); }
        break;
      case p.profileTime:
        if (f != null) { this.profileSeconds = Math.round(f); this.add(`← profile 0 length: ${this.profileSeconds} s`); }
        break;
      default:
        this.add(`← ${path}: ${P.hex(payload)}`);
    }
  }

  // ---- Queued writes

  enqueueProfile(tempF, seconds) {
    this.profileTargetF = tempF;
    this.profileSeconds = seconds;
    this.queue.push(
      { kind: 'write', path: P.PATH.profileTemp, data: P.floatBytes(P.celsiusFromF(tempF)), note: `set ${tempF}°F` },
      { kind: 'write', path: P.PATH.profileTime, data: P.floatBytes(seconds), note: `set ${seconds} s` },
      { kind: 'write', path: P.PATH.profileSlot, data: Uint8Array.from([0]), note: 'select profile 0' },
    );
  }

  enqueueLights(off) {
    this.queue.push({ kind: 'write', path: P.PATH.stealth, data: Uint8Array.from([off ? 1 : 0]), note: off ? 'Peak lights off' : 'Peak lights on' });
    if (off) this.queue.push({ kind: 'write', path: P.PATH.lanternCommand, data: Uint8Array.from([0]), note: 'glow off' });
  }

  /** Dragging produces many colours a second; only the last one is sent. */
  scheduleLightSend() {
    const token = ++this.lightSendToken;
    this.changed();
    setTimeout(() => { if (token === this.lightSendToken) this.sendLights(); }, 300);
  }

  /** The colour goes to the idle glow (shows straight away) and to the session colour (heat profile 0). */
  sendLights() {
    store.set('lightsOff', false);
    const label = this.lightLabel;
    if (this.demo) { this.lightsOff = false; this.lightsStatus = 'Demo: nothing sent'; return this.changed(); }
    if (!this.connected) { this.lightsStatus = 'Saved here; sent when the Peak connects'; return this.changed(); }
    const [r, g, b] = this.lightRGB;
    const pieces = P.colorPieces(P.colorDocument(this.light.pattern, r, g, b));
    const glow = this.light.glowWhileIdle;
    // A newer choice replaces any colour still waiting to go.
    this.queue = this.queue.filter((q) => !(q.kind === 'write' && LIGHT_PATHS.includes(q.path)));
    this.queue.push({ kind: 'write', path: P.PATH.stealth, data: Uint8Array.from([0]), note: 'Peak lights on' });
    pieces.forEach((piece, n) => this.queue.push({ kind: 'write', path: P.PATH.lanternColor, data: piece.data, offset: piece.offset, flags: piece.flags, note: `glow ${label} (${n + 1}/${pieces.length})` }));
    this.queue.push({ kind: 'write', path: P.PATH.lanternTime, data: P.floatBytes(glow ? 7200 : PREVIEW_SECONDS + 2), note: glow ? 'glow for 2 hours' : 'glow for a short preview' });
    this.queue.push({ kind: 'write', path: P.PATH.lanternCommand, data: Uint8Array.from([1]), note: 'glow on' });
    pieces.forEach((piece, n) => this.queue.push({ kind: 'write', path: P.PATH.sessionColor, data: piece.data, offset: piece.offset, flags: piece.flags, note: `session colour ${label} (${n + 1}/${pieces.length})` }));
    this.pendingLightLabel = label;
    this.lightsStatus = 'Sending…';
    this.pump();
    this.changed();
    if (!glow) {
      // End the preview ourselves too, in case the Peak keeps the glow on past its timer.
      const token = this.lightSendToken;
      setTimeout(() => {
        if (token !== this.lightSendToken || this.light.glowWhileIdle || !this.connected) return;
        this.queue.push({ kind: 'write', path: P.PATH.lanternCommand, data: Uint8Array.from([0]), note: 'preview over: glow off' });
        this.pump();
      }, PREVIEW_SECONDS * 1000);
    }
  }

  // ---- State and log

  /** Forgets the channels and readings. The pairing-window ticker keeps going, so a retry still times out. */
  clearLink() {
    clearInterval(this.pollTimer);
    clearInterval(this.demoTimer);
    this.command = this.reply = null;
    this.queue = [];
    this.inflight = null;
    this.writing = false;
    this.commandToken++;
    this.seq = 0;
    this.lastHandledSeq = 0;
    Object.assign(this, {
      battery: null, charging: null, chamberF: null, heatState: null, deviceName: '', firmware: '', lightsOff: null,
      sessionElapsed: null, sessionTotal: null, elapsedAt: 0, activeSince: null, profileTargetF: null, profileSeconds: null,
    });
  }

  dropLink(log) {
    clearInterval(this.ticker);
    this.clearLink();
    if (this.device?.gatt.connected) {
      // Our own disconnect also fires 'gattserverdisconnected'; that one is not a lost link.
      this.ignoreNextDisconnect = true;
      this.device.gatt.disconnect();
    }
    if (log) this.add('Link dropped by this page');
  }

  set(stage, headline, hint) {
    this.stage = stage;
    this.headline = headline;
    this.hint = hint;
    this.changed();
  }

  fail(headline, hint) {
    this.generation++;
    this.dropLink(false);
    this.demo = false;
    this.add(`Stopped: ${headline}`);
    this.set('stopped', headline, hint);
  }

  add(text) {
    const line = ((performance.now() - this.started) / 1000).toFixed(1).padStart(6) + '  ' + text;
    this.log.push(line);
    if (this.log.length > 400) this.log.splice(0, this.log.length - 400);
    this.changed();
  }

  changed() {
    if (this.changePending) return;
    this.changePending = true;
    queueMicrotask(() => { this.changePending = false; this.dispatchEvent(new Event('change')); });
  }
}

function clamp(x, lo, hi) { return Math.min(hi, Math.max(lo, x)); }

function bytesOf(view) { return new Uint8Array(view.buffer.slice(view.byteOffset, view.byteOffset + view.byteLength)); }

function describeProperties(p) {
  return [['read', 'read'], ['write', 'write'], ['writeWithoutResponse', 'write-no-reply'], ['notify', 'notify'], ['indicate', 'indicate']]
    .filter(([k]) => p[k]).map(([, name]) => name).join(',');
}
