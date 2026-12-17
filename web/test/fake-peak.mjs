// Runs link.js against a pretend Peak Pro that speaks the same bytes, to check the connect →
// pair → unlock → read → write flow without hardware. Run from the PeakWeb folder:
//   node test/fake-peak.mjs
import * as P from '../protocol.js';

// ---- Browser bits link.js expects
const memory = new Map();
Object.defineProperty(globalThis, 'localStorage', {
  configurable: true,
  value: { getItem: (k) => (memory.has(k) ? memory.get(k) : null), setItem: (k, v) => memory.set(k, String(v)), removeItem: (k) => memory.delete(k) },
});

const SEED = Uint8Array.from({ length: 16 }, (_, i) => (i * 29 + 3) & 0xff);

class FakePeak {
  constructor({ refuseWrites = 0, legacyOnly = false } = {}) {
    this.refuseWrites = refuseWrites;
    this.legacyOnly = legacyOnly;
    this.writes = [];
    this.files = new Map();
    this.state = 5;
    this.chamberC = 24.5;
    this.unlocked = false;
    this.values = {
      [P.PATH.name]: new TextEncoder().encode('Fake Peak\0'),
      [P.PATH.firmware]: Uint8Array.from([0x21]),
      [P.PATH.battery]: P.floatBytes(69.4),
      [P.PATH.charging]: Uint8Array.from([0]),
      [P.PATH.profileTemp]: P.floatBytes(P.celsiusFromF(495)),
      [P.PATH.profileTime]: P.floatBytes(50),
      [P.PATH.stealth]: Uint8Array.from([0]),
    };
    const peak = this;
    this.reply = Object.assign(new EventTarget(), {
      uuid: '8dc5ec05-0000-0000-0000-000000000000', properties: { notify: true }, value: null,
      async startNotifications() {},
    });
    this.command = {
      uuid: '60133d5c-0000-0000-0000-000000000000', properties: { write: true, writeWithoutResponse: true },
      async writeValueWithResponse(bytes) {
        if (peak.refuseWrites > 0) { peak.refuseWrites--; throw new DOMException('GATT operation failed due to insufficient authentication.', 'NetworkError'); }
        setTimeout(() => peak.receive(Uint8Array.from(bytes)), 3);
      },
    };
    const version = { uuid: '05434bca-0000-0000-0000-000000000000', properties: { read: true }, async readValue() { return new DataView(Uint8Array.from([2, 0]).buffer); } };
    const service = { async getCharacteristics() { return [version, peak.command, peak.reply]; } };
    const server = { async getPrimaryService(uuid) { if (uuid === P.LORAX_SERVICE) return service; throw new DOMException('No service', 'NotFoundError'); } };
    this.device = Object.assign(new EventTarget(), {
      name: 'Peak Pro',
      gatt: {
        connected: false,
        async connect() { this.connected = true; peak.unlocked = false; return server; },
        disconnect() { if (!this.connected) return; this.connected = false; setTimeout(() => peak.device.dispatchEvent(new Event('gattserverdisconnected')), 1); },
      },
    });
  }

  /** The Peak drops the link by itself (out of range, asleep). */
  vanish() { this.device.gatt.connected = false; this.device.dispatchEvent(new Event('gattserverdisconnected')); }

  async receive(bytes) {
    const seq = bytes[0] | (bytes[1] << 8), op = bytes[2], payload = bytes.slice(3);
    const answer = (status, data = new Uint8Array()) => {
      const out = new Uint8Array(3 + data.length);
      out.set([seq & 0xff, seq >> 8, status]); out.set(data, 3);
      this.reply.value = new DataView(out.buffer);
      this.reply.dispatchEvent(new Event('characteristicvaluechanged'));
    };
    if (op === P.OP.getAccessSeed) return answer(0, SEED);
    if (op === P.OP.unlockAccess) {
      const want = await P.unlockToken(SEED, this.legacyOnly);
      this.unlocked = P.same(payload, want);
      return answer(this.unlocked ? 0 : 3);
    }
    if (!this.unlocked) return answer(2);
    if (op === P.OP.readShort) {
      const path = new TextDecoder().decode(payload.slice(4));
      if (path === P.PATH.heatState) return answer(0, Uint8Array.from([this.state]));
      if (path === P.PATH.chamberTemp) return answer(0, P.floatBytes(this.chamberC));
      if (path === P.PATH.elapsed) return answer(0, this.state === 8 ? P.floatBytes(3) : P.INFINITY_BYTES);
      if (path === P.PATH.total) return answer(0, this.state === 8 ? P.floatBytes(55) : P.INFINITY_BYTES);
      return this.values[path] ? answer(0, this.values[path]) : answer(1);
    }
    if (op === P.OP.writeShort) {
      const offset = payload[0] | (payload[1] << 8), flags = payload[2];
      const zero = payload.indexOf(0, 3);
      const path = new TextDecoder().decode(payload.slice(3, zero));
      const data = payload.slice(zero + 1);
      this.writes.push({ path, data, offset, flags });
      if (path === P.PATH.modeCommand) this.state = data[0] === P.START_HEAT ? 8 : 5;
      if (path === P.PATH.lanternColor || path === P.PATH.sessionColor) {
        const old = flags & 0x04 ? new Uint8Array() : this.files.get(path) ?? new Uint8Array();
        const file = new Uint8Array(Math.max(old.length, offset + data.length));
        file.set(old); file.set(data, offset);
        this.files.set(path, file);
      } else {
        this.values[path] = data;
      }
      return answer(0);
    }
    answer(9);
  }
}

// ---- Test helpers
let passed = 0, failed = 0;
function check(what, ok, detail = '') { if (ok) passed++; else { failed++; console.log(`✗ ${what} ${detail}`); } }
async function until(what, cond, ms = 9000) {
  const end = Date.now() + ms;
  while (Date.now() < end) { if (cond()) return true; await new Promise((r) => setTimeout(r, 20)); }
  check(`timed out waiting for: ${what}`, false);
  return false;
}
const wrote = (peak, path) => peak.writes.filter((w) => w.path === path);
const { PeakLink } = await import('../link.js');

// 1. A Peak that refuses the first two commands (not paired yet), then unlocks.
let peak = new FakePeak({ refuseWrites: 2 });
Object.defineProperty(globalThis, 'navigator', { configurable: true, value: { bluetooth: { getAvailability: async () => true, requestDevice: async () => peak.device } } });
const link = new PeakLink();
link.choose();
// The first readings arrive in order; the lights setting is the last of them.
await until('unlocked after pairing refusals', () => link.connected && link.lightsOff !== null);
check('waited for pairing', link.log.some((l) => l.includes('wants an encrypted link')));
check('reads: name', link.deviceName === 'Fake Peak', link.deviceName);
check('reads: firmware byte', link.firmware === '33', link.firmware);
check('reads: battery', link.battery === 69, link.battery);
check('reads: profile', link.profileTargetF === 495 && link.profileSeconds === 50, `${link.profileTargetF} ${link.profileSeconds}`);
check('reads: chamber', link.chamberF === 76, link.chamberF);
check('reads: lights on', link.lightsOff === false);

// 2. Heat writes the profile, then starts.
link.heat(525, 55);
await until('session state', () => link.heatState === 8 && link.sessionTotal === 55);
const order = peak.writes.map((w) => w.path);
check('heat: profile before start', order.indexOf(P.PATH.profileTemp) < order.indexOf(P.PATH.modeCommand) && order.indexOf(P.PATH.profileSlot) < order.indexOf(P.PATH.modeCommand));
check('heat: temperature bytes', P.same(wrote(peak, P.PATH.profileTemp).at(-1).data, P.floatBytes(P.celsiusFromF(525))));
check('heat: seconds bytes', P.same(wrote(peak, P.PATH.profileTime).at(-1).data, P.floatBytes(55)));
check('heat: start byte', wrote(peak, P.PATH.modeCommand).at(-1).data[0] === 7);
check('session: countdown', Math.abs(link.remaining() - 52) < 1.5, link.remaining());

// 3. Stop.
link.stopHeat();
await until('back to idle', () => link.heatState === 5);
check('stop: byte 8', wrote(peak, P.PATH.modeCommand).at(-1).data[0] === 8);
check('stop: timer cleared', link.remaining() === null);

// 4. Colour: red, Pulse. Both the glow and the session colour are replaced with the new document.
link.choosePattern('pulse');
link.setLightColor(0, 1);
await until('colour saved', () => link.lightsStatus === 'Saved on the Peak');
const doc = P.colorDocument('pulse', 255, 0, 0);
check('colour: glow file', P.same(peak.files.get(P.PATH.lanternColor), doc));
check('colour: session file', P.same(peak.files.get(P.PATH.sessionColor), doc));
check('colour: glow on', wrote(peak, P.PATH.lanternCommand).at(-1).data[0] === 1);
check('colour: preview length', P.same(wrote(peak, P.PATH.lanternTime).at(-1).data, P.floatBytes(10)));
check('colour: remembered', localStorage.getItem('peak.lightPattern') === '"pulse"' && localStorage.getItem('peak.lightsOff') === 'false');

// 5. Lights off.
link.turnLightsOff();
await until('lights off', () => link.lightsOff === true);
check('off: stealth 1', wrote(peak, P.PATH.stealth).at(-1).data[0] === 1);
await until('glow off after stealth', () => wrote(peak, P.PATH.lanternCommand).at(-1).data[0] === 0);

// 6. The Peak drops the link; Reconnect brings it back without pairing again, and re-applies "off".
peak.values[P.PATH.stealth] = Uint8Array.from([0]); // pretend the phone app turned the lights on meanwhile
peak.vanish();
await until('link dropped', () => link.stage === 'stopped' && link.headline === 'Link dropped');
const writesBefore = peak.writes.length;
link.connect();
await until('reconnected', () => link.connected && link.battery != null);
await until('lights choice re-applied', () => peak.writes.slice(writesBefore).some((w) => w.path === P.PATH.stealth && w.data[0] === 1));

// 7. Disconnect from the page.
link.disconnect();
await until('idle after disconnect', () => link.stage === 'idle' && !peak.device.gatt.connected);
await new Promise((r) => setTimeout(r, 50));
check('own disconnect is not a dropped link', link.stage === 'idle', link.stage);

// 8. A Peak that only accepts the older key.
peak = new FakePeak({ legacyOnly: true });
const link2 = new PeakLink();
link2.choose();
await until('unlocked with the older key', () => link2.connected);
check('older key used', link2.log.some((l) => l.includes('trying the older key')));
link2.disconnect();

// 9. Picking nothing in the browser's list.
globalThis.navigator.bluetooth.requestDevice = async () => { throw new DOMException('User cancelled the requestDevice() chooser.', 'NotFoundError'); };
const link3 = new PeakLink();
await link3.choose();
check('cancelled list', link3.stage === 'idle' && link3.headline === 'No Peak picked', link3.headline);

console.log(`${passed} passed, ${failed} failed`);
process.exit(failed ? 1 : 0);
