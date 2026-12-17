import assert from "node:assert/strict";
import { test } from "node:test";
import { fromBase64URL, newSecret, openPairing, seal, toBase64URL, unseal } from "../web/shared/crypto.js";
import { Conversation, envelope, FRESH_FOR_MS, Guard, retryDelay, Snapshot } from "../web/shared/protocol.js";

test("a pairing secret is 32 random bytes, different every time", () => {
  const one = newSecret();
  assert.equal(fromBase64URL(one).length, 32);
  assert.notEqual(one, newSecret());
  assert.deepEqual(fromBase64URL(toBase64URL(new Uint8Array([0, 250, 251, 255]))), new Uint8Array([0, 250, 251, 255]));
});

test("the room name comes from the secret but isn't the key", async () => {
  const secret = newSecret();
  const a = await openPairing(secret);
  const b = await openPairing(secret);
  assert.equal(a.room, b.room);
  assert.match(a.room, /^[A-Za-z0-9_-]{22}$/);
  assert.notEqual((await openPairing(newSecret())).room, a.room);
  await assert.rejects(openPairing(toBase64URL(new Uint8Array(16))));
});

test("only the same secret opens a sealed message, and changes are caught", async () => {
  const { key } = await openPairing(newSecret());
  const { key: stranger } = await openPairing(newSecret());
  const frame = await seal(key, { hello: "Mac" });
  assert.deepEqual(await unseal(key, frame), { hello: "Mac" });
  await assert.rejects(unseal(stranger, frame));
  const parts = JSON.parse(frame);
  const bytes = fromBase64URL(parts.ct);
  bytes[0] ^= 1;
  await assert.rejects(unseal(key, JSON.stringify({ ...parts, ct: toBase64URL(bytes) })));
  assert.notEqual(await seal(key, { hello: "Mac" }), frame, "a new nonce every time");
});

test("the guard refuses echoes, repeats and stale messages", () => {
  let now = 1_000_000;
  const guard = new Guard("phone", () => now);
  const ask = { ...envelope("phone", { type: "ask" }), at: now };
  assert.equal(guard.accept(ask), true);
  assert.equal(guard.accept(ask), false, "a repeat");
  assert.equal(guard.accept({ ...envelope("mac", { type: "reply" }), at: now }), false, "bounced from the other side");
  assert.equal(guard.accept({ ...envelope("phone", { type: "ask" }), at: now - FRESH_FOR_MS - 1 }), false, "too old");
  assert.equal(guard.accept({ v: 1, from: "phone" }), false, "malformed");
  now += FRESH_FOR_MS * 2;
  assert.equal(guard.seen.size, 1);
  guard.accept({ ...envelope("phone", { type: "ask" }), at: now });
  assert.equal(guard.seen.size, 1, "old ids are forgotten");
});

test("the snapshot keeps only what rebuilds the current question", () => {
  const snapshot = new Snapshot();
  snapshot.record({ type: "started", ask: "old", text: "old" });
  snapshot.record({ type: "started", ask: "a", text: "new" });
  snapshot.record({ type: "step", ask: "a", id: "s", words: "Ran: ls", done: false });
  snapshot.record({ type: "step", ask: "a", id: "s", words: "Ran: ls", done: true });
  snapshot.record({ type: "reply", ask: "a", text: "He" });
  snapshot.record({ type: "reply", ask: "a", text: "Hello" });
  snapshot.record({ type: "approval", ask: "a", approval: { id: "p", title: "Run?" } });
  snapshot.record({ type: "reply", ask: "old", text: "late" });
  assert.deepEqual(
    snapshot.messages.map((message) => message.type),
    ["started", "step", "reply", "approval"],
  );
  assert.equal(snapshot.messages[1].done, true);
  assert.equal(snapshot.messages[2].text, "Hello");
  snapshot.record({ type: "approvalClosed", id: "p" });
  assert.equal(snapshot.messages.length, 3);
  snapshot.record({ type: "cleared" });
  assert.deepEqual(snapshot.messages, []);
});

test("the phone's conversation builds a turn and survives a replay", () => {
  const messages = [
    { type: "started", ask: "a", text: "Tidy my desktop" },
    { type: "step", ask: "a", id: "s", words: "Ran: ls ~/Desktop", done: false },
    { type: "approval", ask: "a", approval: { id: "p", title: "Run this?" } },
  ];
  const once = new Conversation();
  once.asked("a", "Tidy my desktop");
  messages.forEach((message) => once.apply(message));
  const twice = new Conversation(structuredClone(once.turns));
  messages.forEach((message) => twice.apply(message));
  assert.deepEqual(twice.turns, once.turns);
  assert.equal(once.turns.length, 1);
  assert.equal(once.running.approvals.length, 1);

  once.apply({ type: "approvalClosed", id: "p" });
  once.apply({ type: "reply", ask: "a", text: "Moved 12 files." });
  once.apply({ type: "finished", ask: "a", error: null });
  assert.equal(once.running, null);
  assert.equal(once.turns[0].state, "done");
  assert.ok(once.turns[0].steps.every((step) => step.done));
});

test("reconnecting marks lost work, and the replay brings back what the Mac still has", () => {
  const conversation = new Conversation();
  conversation.apply({ type: "started", ask: "gone", text: "gone" });
  conversation.apply({ type: "started", ask: "kept", text: "kept" });
  conversation.apply({ type: "welcome", mac: "Mac" });
  conversation.apply({ type: "started", ask: "kept", text: "kept" });
  assert.deepEqual(
    conversation.turns.map((turn) => turn.state),
    ["lost", "running"],
  );
  conversation.apply({ type: "cleared" });
  assert.deepEqual(conversation.turns, []);
});

test("backoff doubles, then waits 30 seconds", () => {
  assert.deepEqual([1, 2, 3, 4, 5, 6, 7].map(retryDelay), [1000, 2000, 4000, 8000, 16000, 30000, 30000]);
});
