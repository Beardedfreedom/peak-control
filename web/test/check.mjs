// Checks protocol.js against bytes produced by the watch app's Swift code (vectors.json).
// Run from the PeakWeb folder:  node test/check.mjs
import { readFileSync } from 'node:fs';
import * as P from '../protocol.js';

const v = JSON.parse(readFileSync(new URL('./vectors.json', import.meta.url), 'utf8'));
const fromHex = (h) => Uint8Array.from(h.match(/../g) ?? [], (x) => parseInt(x, 16));
let passed = 0, failed = 0;
function check(what, got, want) {
  if (got === want) { passed++; return; }
  failed++;
  console.log(`✗ ${what}\n    got  ${got}\n    want ${want}`);
}

for (const u of v.unlock) {
  const seed = fromHex(u.seed);
  check(`unlock token ${u.seed}`, P.hex(await P.unlockToken(seed)), u.token);
  check(`legacy token ${u.seed}`, P.hex(await P.unlockToken(seed, true)), u.legacy);
}

const builders = {
  'seed': () => P.packet(1, P.OP.getAccessSeed),
  'read battery': () => P.packet(258, P.OP.readShort, P.readPayload(P.PATH.battery)),
  'start heat': () => P.packet(0x1234, P.OP.writeShort, P.writePayload(P.PATH.modeCommand, Uint8Array.from([7]))),
  'name': () => P.packet(65535, P.OP.writeShort, P.writePayload(P.PATH.name, new TextEncoder().encode('Hi'))),
  'glow piece 2': () => P.packet(9, P.OP.writeShort, P.writePayload(P.PATH.lanternColor, Uint8Array.from([1, 2, 3]), 80, 0)),
};
for (const p of v.packets) check(`packet: ${p.what}`, P.hex(builders[p.what]()), p.hex);

for (const c of v.colors) {
  const doc = P.colorDocument(c.pattern, ...c.rgb);
  check(`colour document: ${c.pattern}`, P.hex(doc), c.doc);
  const pieces = P.colorPieces(doc).map((x) => ({ offset: x.offset, flags: x.flags, data: P.hex(x.data) }));
  check(`colour pieces: ${c.pattern}`, JSON.stringify(pieces), JSON.stringify(c.pieces.map((x) => ({ offset: x.offset, flags: x.flags, data: x.data }))));
}

for (const c of v.rgb) check(`rgb(${c.h}, ${c.s})`, P.rgb(c.h, c.s).join(','), c.rgb.join(','));
for (const c of v.celsius) check(`${c.f}°F as °C bytes`, P.hex(P.floatBytes(P.celsiusFromF(c.f))), c.bytes);
for (const c of v.seconds) check(`${c.s} s as bytes`, P.hex(P.floatBytes(c.s)), c.bytes);
for (const c of v.fahrenheit) check(`chamber ${c.bytes} in °F`, String(P.fahrenheitFromC(P.float32(fromHex(c.bytes)))), String(c.f));

// Replies and small helpers (no Swift counterpart needed).
const r = P.parseReply(Uint8Array.from([0x34, 0x12, 0, 0, 0, 0x80, 0x7f]));
check('reply seq', r.seq, 0x1234);
check('reply status', r.status, 0);
check('timer infinity', P.same(r.payload, P.INFINITY_BYTES), true);
check('infinity is not a reading', P.float32(r.payload), null);
check('text with trailing zero', P.text(Uint8Array.from([80, 101, 97, 107, 0, 0])), 'Peak');
check('firmware byte', P.number(Uint8Array.from([0x21])), 33);

console.log(`${passed} passed, ${failed} failed`);
process.exit(failed ? 1 : 0);
