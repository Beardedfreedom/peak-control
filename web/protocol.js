// The Puffco Peak Pro's "Lorax" command format: plain bytes in, bytes out, no Bluetooth.
//
// A line-by-line port of Sources/Peak/PeakProtocol.swift in the Peak Control watch app, which
// in turn follows the PeakDial ESP32 build that was checked against a real Peak Pro.
// test/check.mjs compares every function here with the Swift version's output.
//
// The unlock keys and the lamp format were first published by PuffcoBLE
// (https://github.com/Fr0st3h/PuffcoBLE, MIT licence).

export const LORAX_SERVICE = 'e276967f-ea8a-478a-a92e-d78f5dd15dd5';
/** Older "flat" firmware. Reported, not driven. */
export const CLASSIC_SERVICES = ['f9a98c15-c651-4f34-b656-d100bf580000', '06caf9c0-74d3-454f-9be9-e30cd999c17a'];

/** Characteristics are matched by the first group of their UUID, as the ESP32 build does. */
export const PREFIX = { version: '05434bca', command: '60133d5c', reply: '8dc5ec05' };

const LORAX_KEY = Uint8Array.from([0x64, 0xc6, 0x45, 0x62, 0x56, 0xf2, 0x6f, 0x5b, 0x1c, 0xa1, 0x27, 0x37, 0xa5, 0xdd, 0x71, 0xfb]);
const LEGACY_KEY = Uint8Array.from([0x15, 0x4a, 0xd9, 0x73, 0x45, 0xa2, 0x96, 0x15, 0x01, 0xb5, 0xe4, 0xf6, 0x26, 0x50, 0x9c, 0xf8]);

export const OP = { getAccessSeed: 0, unlockAccess: 1, readShort: 16, writeShort: 17 };

export const PATH = {
  name: '/u/sys/name',
  firmware: '/p/sys/fw/ver',
  battery: '/p/bat/soc',            // float, percent
  charging: '/p/bat/chg/stat',
  chamberTemp: '/p/app/htr/temp',   // float, °C
  heatState: '/p/app/stat/id',      // one byte
  profileTemp: '/u/app/hc/0/temp',  // float, °C
  profileTime: '/u/app/hc/0/time',  // float, seconds
  profileSlot: '/p/app/hcs',        // one byte, slot index
  modeCommand: '/p/app/mc',         // 7 = start heat, 8 = stop
  stealth: '/u/app/ui/stlm',        // one byte: 1 = the Peak's lights stay off
  sessionColor: '/u/app/hc/0/colr', // CBOR lamp document shown during a session
  elapsed: '/p/app/stat/elap',      // float, seconds into the current session
  total: '/p/app/stat/tott',        // float, seconds the current session lasts
  lanternCommand: '/p/app/ltrn/cmd',// one byte: 1 = glow on, 0 = glow off
  lanternColor: '/p/app/ltrn/colr', // CBOR lamp document, the idle glow's colour
  lanternTime: '/p/app/ltrn/time',  // float, seconds the glow stays on
};

export const START_HEAT = 7;
export const STOP_HEAT = 8;

/** Between sessions the Peak reports +infinity for its timer. */
export const INFINITY_BYTES = Uint8Array.from([0x00, 0x00, 0x80, 0x7f]);

const utf8 = new TextEncoder();

function concat(...parts) {
  const out = new Uint8Array(parts.reduce((n, p) => n + p.length, 0));
  let at = 0;
  for (const p of parts) { out.set(p, at); at += p.length; }
  return out;
}

// ---- Building packets

/** Every command is `seq (2 bytes, little-endian) + opcode + payload`. */
export function packet(seq, opcode, payload = new Uint8Array()) {
  return concat(Uint8Array.from([seq & 0xff, (seq >> 8) & 0xff, opcode]), payload);
}

/** The unlock answer: the first 16 bytes of SHA-256(key + the Peak's 16-byte seed). */
export async function unlockToken(seed, legacy = false) {
  const input = concat(legacy ? LEGACY_KEY : LORAX_KEY, seed.slice(0, 16));
  const digest = await crypto.subtle.digest('SHA-256', input);
  return new Uint8Array(digest).slice(0, 16);
}

/** `offset (2) + size (2) + path`. The Peak Pro answers status 122 to large short reads, so the size stays at 125. */
export function readPayload(path, limit = 125, offset = 0) {
  return concat(Uint8Array.from([offset & 0xff, offset >> 8, limit & 0xff, limit >> 8]), utf8.encode(path));
}

/** `offset (2) + flags (1) + path + 0x00 + data`. Name writes carry flag 0x04. */
export function writePayload(path, data, offset = 0, flags = 0) {
  const flag = flags | (path.includes('/name') ? 0x04 : 0x00);
  return concat(Uint8Array.from([offset & 0xff, offset >> 8, flag]), utf8.encode(path), Uint8Array.from([0]), data);
}

// ---- Light colours

export const PATTERN = { solid: 1, pulse: 5, orbit: 7, disco: 3 };
export const PATTERN_NAMES = { solid: 'Solid', pulse: 'Pulse', orbit: 'Orbit', disco: 'Disco' };

/** The Peak Pro stores a light colour as a small CBOR "lamp" document (see the Swift port for the history). */
export function colorDocument(patternName, r, g, b) {
  const mode = PATTERN[patternName];
  const out = [];
  const head = (major, value) => {
    if (value < 24) out.push((major << 5) | value);
    else if (value <= 255) out.push((major << 5) | 24, value);
    else out.push((major << 5) | 25, (value >> 8) & 0xff, value & 0xff);
  };
  const text = (t) => { const b = utf8.encode(t); head(3, b.length); out.push(...b); };
  const pair = (key, value) => { text(key); head(0, value); };

  head(5, 1); text('lamp');
  head(5, 2); text('name');
  text(mode === 1 ? 'solid' : 'pikaled2');
  text('param'); head(5, mode === 1 ? 1 : 8);
  if (mode !== 1) pair('anim', mode === 5 ? 5 : 7);
  text('color');
  const count = mode === 3 ? 6 : mode === 7 ? 2 : 1;
  head(2, count * 3);
  if (mode === 3) {
    out.push(255, 0, 0, 255, 128, 0, 255, 255, 0, 0, 255, 0, 0, 80, 255, 180, 0, 255);
  } else {
    out.push(r, g, b);
    if (mode === 7) out.push(0, 0, 0);
  }
  if (mode !== 1) {
    pair('plNum', 0); pair('speed', mode === 3 ? 64 : 20);
    pair('bright', 255);
    text('offset'); head(4, 20);
    // Physical LED offsets from the source reference's circling preset.
    const offsets = [15360, 18773, 1707, 5120, 8533, 11947, 15360, 10240, 10240, 5120,
      2844, 1138, 853, 19627, 19342, 17636, 0, 0, 0, 0];
    for (const o of offsets) head(0, mode === 5 ? 0 : o);
    pair('plDenom', 0); pair('colorLen', count);
  }
  return Uint8Array.from(out);
}

/** A colour document goes over in 80-byte pieces. The first carries flag 0x04 so the Peak replaces the old file. */
export function colorPieces(doc, size = 80) {
  const pieces = [];
  for (let start = 0; start < doc.length; start += size) {
    pieces.push({ offset: start, flags: start === 0 ? 0x04 : 0x00, data: doc.slice(start, start + size) });
  }
  return pieces;
}

/** HSV with full brightness to 0…255 RGB (hue 0…1 round the wheel, saturation 0…1 from the white centre out). */
export function rgb(hue, saturation) {
  const h = (hue - Math.floor(hue)) * 6, s = Math.min(1, Math.max(0, saturation));
  const i = Math.floor(h) % 6, f = h - Math.floor(h);
  const p = 1 - s, q = 1 - s * f, t = 1 - s * (1 - f);
  const [r, g, b] = [[1, t, p], [q, 1, p], [p, 1, t], [p, q, 1], [t, p, 1], [1, p, q]][i];
  const byte = (x) => Math.round(x * 255);
  return [byte(r), byte(g), byte(b)];
}

// ---- Reading replies

/** Every reply is `seq (2 bytes) + status (0 = OK) + payload`. */
export function parseReply(bytes) {
  if (bytes.length < 3) return null;
  return { seq: bytes[0] | (bytes[1] << 8), status: bytes[2], payload: bytes.slice(3) };
}

/** A four-byte little-endian float, or null when the payload is some other size or not a number. */
export function float32(bytes) {
  if (bytes.length !== 4) return null;
  const v = new DataView(bytes.buffer, bytes.byteOffset, 4).getFloat32(0, true);
  return Number.isFinite(v) ? v : null;
}

export function floatBytes(value) {
  const out = new Uint8Array(4);
  new DataView(out.buffer).setFloat32(0, value, true);
  return out;
}

// Both follow the Swift app's 32-bit float arithmetic step by step, so the bytes match.
export const celsiusFromF = (f) => Math.fround(((f - 32) * 5) / 9);
export const fahrenheitFromC = (c) => Math.round(Math.fround(Math.fround(Math.fround(c) * Math.fround(1.8)) + 32));

/** Text paths come back as bytes, sometimes with a trailing zero. */
export function text(bytes) {
  const end = bytes.indexOf(0);
  return new TextDecoder().decode(end === -1 ? bytes : bytes.slice(0, end));
}

/** Short values that are a number, not text: firmware came back as the single byte 0x21 (33). */
export function number(bytes) {
  if (bytes.length < 1 || bytes.length > 4) return null;
  return bytes.reduce((n, b, i) => n | (b << (8 * i)), 0) >>> 0;
}

export const hex = (bytes) => Array.from(bytes, (b) => b.toString(16).padStart(2, '0')).join('');

export const same = (a, b) => a.length === b.length && a.every((x, i) => x === b[i]);

/** What the heat-state byte means, using the knob firmware's names. */
export function describeState(state) {
  return { 5: 'idle', 7: 'heating', 8: 'session active', 9: 'cooling', 13: 'sleeping' }[state] ?? `state ${state}`;
}
