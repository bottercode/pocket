// A real relay on a free port, a real MacLink, and a phone speaking the same sealed protocol.

import assert from "node:assert/strict";
import { once } from "node:events";
import { after, before, test } from "node:test";
import WebSocket from "ws";
import { MacLink } from "./support/mac.js";
import { startRelay } from "../relay/server.js";
import { newSecret, openPairing, seal, unseal } from "../web/shared/crypto.js";
import { envelope } from "../web/shared/protocol.js";

let relay;
let base;

// RELAY_URL runs the same tests against another relay, such as the Cloudflare one under `npx wrangler dev`.
before(async () => {
  if (process.env.RELAY_URL) return void (base = process.env.RELAY_URL);
  relay = startRelay({ port: 0, log: () => {} });
  await once(relay.server, "listening");
  base = `http://127.0.0.1:${relay.server.address().port}`;
});

after(() => relay?.close());

const until = async (check, ms = 3000) => {
  const end = Date.now() + ms;
  while (Date.now() < end) {
    if (check()) return true;
    await new Promise((resolve) => setTimeout(resolve, 15));
  }
  return check();
};

/** A test phone: connects to the relay and keeps everything it hears, opened with its key. */
async function phone(secret) {
  const { room, key } = await openPairing(secret);
  const socket = new WebSocket(`${base.replace("http", "ws")}/ws?room=${room}&role=phone`);
  const heard = [];
  const relayNotes = [];
  socket.on("message", async (data) => {
    const parsed = JSON.parse(data.toString());
    if (parsed.relay) return relayNotes.push(parsed.relay);
    try {
      heard.push((await unseal(key, data.toString())).body);
    } catch {
      heard.push({ type: "unreadable" });
    }
  });
  await once(socket, "open");
  return {
    heard,
    relayNotes,
    socket,
    say: async (body, from = "phone") => socket.send(await seal(key, envelope(from, body))),
    close: () => socket.close(),
  };
}

async function mac(secret, onMessage = () => {}) {
  const link = new MacLink({ relay: base, secret, macName: "Test Mac", onMessage });
  await link.start();
  await until(() => link.socket?.readyState === WebSocket.OPEN);
  return link;
}

test("serves the web app with strict headers, and nothing outside it", async () => {
  const page = await fetch(`${base}/`);
  assert.equal(page.status, 200);
  assert.match(await page.text(), /<title>Pocket<\/title>/);
  assert.match(page.headers.get("content-security-policy"), /default-src 'self'/);
  assert.equal((await fetch(`${base}/shared/crypto.js`)).headers.get("content-type").split(";")[0], "text/javascript");
  assert.equal((await fetch(`${base}/../package.json`)).status, 404);
  assert.equal((await fetch(`${base}/%2e%2e/relay/server.js`)).status, 404);
  assert.equal((await fetch(`${base}/healthz`)).status, 200);
});

test("refuses a bad room name", async () => {
  const socket = new WebSocket(`${base.replace("http", "ws")}/ws?room=short&role=phone`);
  const [code] = await once(socket, "close");
  assert.equal(code, 4400);
});

test("a paired phone talks to the Mac and catches up on what it missed", async () => {
  const secret = newSecret();
  const asked = [];
  const link = await mac(secret, (body) => asked.push(body));
  await link.broadcast({ type: "started", ask: "a", text: "Earlier question" });
  await link.broadcast({ type: "approval", ask: "a", approval: { id: "p", title: "Run?" } });

  const me = await phone(secret);
  assert.ok(await until(() => me.relayNotes.some((note) => note.mac === true)));
  await me.say({ type: "hello", device: "Test" });
  assert.ok(await until(() => me.heard.length >= 3));
  assert.deepEqual(
    me.heard.map((body) => body.type),
    ["welcome", "started", "approval"],
  );

  await me.say({ type: "ask", id: "b", text: "Hi" });
  assert.ok(await until(() => asked.length === 1));
  assert.deepEqual(asked[0], { type: "ask", id: "b", text: "Hi" });
  me.close();
  link.stop();
});

test("the Mac hears how many phones are connected", async () => {
  const secret = newSecret();
  const { room } = await openPairing(secret);
  const notes = [];
  const macSocket = new WebSocket(`${base.replace("http", "ws")}/ws?room=${room}&role=mac`);
  macSocket.on("message", (data) => notes.push(JSON.parse(data.toString()).relay));
  await once(macSocket, "open");
  const me = await phone(secret);
  assert.ok(await until(() => notes.some((note) => note?.phones === 1)));
  me.close();
  assert.ok(await until(() => notes.at(-1)?.phones === 0));
  macSocket.close();
});

test("a phone with another key can't be heard or read", async () => {
  const secret = newSecret();
  const asked = [];
  const link = await mac(secret, (body) => asked.push(body));
  const { room } = await openPairing(secret);

  // A stranger who somehow learned the room name, but not the key.
  const strangerKey = (await openPairing(newSecret())).key;
  const socket = new WebSocket(`${base.replace("http", "ws")}/ws?room=${room}&role=phone`);
  const seen = [];
  socket.on("message", (data) => seen.push(data.toString()));
  await once(socket, "open");
  socket.send(await seal(strangerKey, envelope("phone", { type: "ask", id: "x", text: "rm -rf ~" })));
  await link.broadcast({ type: "started", ask: "a", text: "private" });
  await until(() => seen.some((frame) => !JSON.parse(frame).relay));

  assert.equal(asked.length, 0, "the Mac ignored it");
  const frame = seen.find((text) => !JSON.parse(text).relay);
  await assert.rejects(unseal(strangerKey, frame), "the stranger can't read the Mac");
  assert.doesNotMatch(frame, /private/);
  socket.close();
  link.stop();
});

test("a replayed message is handled once", async () => {
  const secret = newSecret();
  const asked = [];
  const link = await mac(secret, (body) => asked.push(body));
  const { key } = await openPairing(secret);
  const me = await phone(secret);
  const frame = await seal(key, envelope("phone", { type: "ask", id: "once", text: "Send the email" }));
  me.socket.send(frame);
  me.socket.send(frame);
  await until(() => asked.length >= 1);
  await new Promise((resolve) => setTimeout(resolve, 100));
  assert.equal(asked.length, 1);
  me.close();
  link.stop();
});
