// The Mac's end of the relay connection: seals everything it sends, checks everything it gets,
// keeps a snapshot for phones that connect late, and reconnects on its own.

import WebSocket from "ws";
import { openPairing, seal, unseal } from "../../web/shared/crypto.js";
import { envelope, Guard, retryDelay, Snapshot, VERSION } from "../../web/shared/protocol.js";

export class MacLink {
  constructor({ relay, secret, macName, onMessage, log = () => {} }) {
    this.relay = relay.replace(/^http/, "ws").replace(/\/$/, "");
    this.secret = secret;
    this.macName = macName;
    this.onMessage = onMessage;
    this.log = log;
    this.snapshot = new Snapshot();
    this.guard = new Guard("phone");
    this.attempts = 0;
    this.running = false;
  }

  async start() {
    const { room, key } = await openPairing(this.secret);
    this.room = room;
    this.key = key;
    this.running = true;
    this.connect();
  }

  stop() {
    this.running = false;
    clearTimeout(this.retry);
    this.socket?.close();
  }

  /** Sends to every connected phone and keeps it for phones that come later. */
  async broadcast(body) {
    this.snapshot.record(body);
    await this.send(body);
  }

  async send(body) {
    if (this.socket?.readyState !== WebSocket.OPEN) return;
    this.socket.send(await seal(this.key, envelope("mac", body)));
  }

  connect() {
    const socket = new WebSocket(`${this.relay}/ws?room=${this.room}&role=mac`);
    this.socket = socket;
    socket.on("open", () => {
      this.attempts = 0;
      this.log("Connected to the relay. Waiting for your phone.");
    });
    socket.on("message", (data) => this.receive(data.toString()));
    socket.on("close", (code) => {
      if (this.socket !== socket || !this.running) return;
      if (code === 4409) this.log("Another copy of Pocket took over this pairing.");
      this.attempts += 1;
      const wait = retryDelay(this.attempts);
      this.log(`Lost the relay. Trying again in ${wait / 1000}s.`);
      this.retry = setTimeout(() => this.connect(), wait);
    });
    socket.on("error", () => {});
  }

  async receive(frame) {
    let message;
    try {
      const parsed = JSON.parse(frame);
      if (parsed.relay) return;
      message = await unseal(this.key, frame);
    } catch {
      return; // Not sealed with our key: from a stranger or changed on the way.
    }
    if (!this.guard.accept(message)) return;
    const body = message.body;
    if (body.type === "hello") {
      this.log(`${body.device ?? "A phone"} connected.`);
      await this.send({ type: "welcome", mac: this.macName, version: VERSION });
      for (const kept of this.snapshot.messages) await this.send(kept);
      return;
    }
    this.onMessage(body);
  }
}
