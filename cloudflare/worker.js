// The relay on Cloudflare: the same job as relay/server.js, free to host. The Worker serves the web app
// (from web/, as static assets) and sends each /ws connection to its room, one Durable Object per pairing.
// Like the Node relay it can't read or forge messages, and it stores nothing.

import { DurableObject } from "cloudflare:workers";

const LIMITS = { frameBytes: 256 * 1024, phonesPerRoom: 8, perSecond: 20, burst: 60 };
const ROOM = /^[A-Za-z0-9_-]{22}$/;

export default {
  async fetch(request, env) {
    const url = new URL(request.url);
    if (url.pathname === "/healthz") return new Response("ok", { headers: { "Content-Type": "text/plain" } });
    if (url.pathname !== "/ws") return new Response("Not found", { status: 404, headers: { "Content-Type": "text/plain" } });
    if (request.headers.get("Upgrade") !== "websocket") return new Response("Expected a WebSocket", { status: 426 });
    const room = url.searchParams.get("room") ?? "";
    const role = url.searchParams.get("role");
    if (!ROOM.test(room) || !["mac", "phone"].includes(role)) return refuse(4400, "bad room or role");
    return env.ROOMS.get(env.ROOMS.idFromName(room)).fetch(request);
  },
};

/** Accepts the socket only to close it with a reason, as the Node relay does, so clients see the same codes. */
function refuse(code, reason) {
  const [client, server] = Object.values(new WebSocketPair());
  server.accept();
  server.close(code, reason);
  return new Response(null, { status: 101, webSocket: client });
}

/** One pairing's sockets: at most one Mac and a few phones. Hibernates while they're quiet, so idle costs nothing. */
export class Room extends DurableObject {
  async fetch(request) {
    const role = new URL(request.url).searchParams.get("role");
    const phones = this.open("phone");
    if (role === "phone" && phones.length >= LIMITS.phonesPerRoom) return refuse(4429, "too many phones");
    const [client, server] = Object.values(new WebSocketPair());
    if (role === "mac") {
      // One Mac per room: a newer connection (say after the Mac woke up) takes over.
      for (const old of this.open("mac")) old.close(4409, "replaced");
    }
    this.ctx.acceptWebSocket(server, [role]);
    server.serializeAttachment({ role, tokens: LIMITS.burst, filled: Date.now() });
    this.presence(role === "mac" ? null : undefined);
    return new Response(null, { status: 101, webSocket: client });
  }

  async webSocketMessage(socket, data) {
    const state = socket.deserializeAttachment();
    const now = Date.now();
    state.tokens = Math.min(LIMITS.burst, state.tokens + ((now - state.filled) / 1000) * LIMITS.perSecond);
    state.filled = now;
    if (state.tokens < 1) return socket.close(4429, "slow down");
    state.tokens -= 1;
    socket.serializeAttachment(state);
    if (typeof data !== "string") return;
    if (data.length > LIMITS.frameBytes) return socket.close(1009, "too big");
    if (state.role === "mac") {
      for (const phone of this.open("phone")) send(phone, data);
    } else {
      const mac = this.open("mac")[0];
      if (mac) send(mac, data);
      else tell(socket, { mac: false });
    }
  }

  async webSocketClose(socket) {
    this.presence(socket);
  }

  async webSocketError(socket) {
    this.presence(socket);
  }

  /** Sockets of a role that are still open, leaving out one that's closing. */
  open(role, leaving) {
    return this.ctx.getWebSockets(role).filter((socket) => socket !== leaving && socket.readyState === WebSocket.OPEN);
  }

  /** Tells phones whether the Mac is there, and the Mac how many phones are. */
  presence(leaving) {
    const mac = this.open("mac", leaving)[0];
    const phones = this.open("phone", leaving);
    for (const phone of phones) tell(phone, { mac: Boolean(mac) });
    if (mac) tell(mac, { phones: phones.length });
  }
}

function send(socket, frame) {
  try {
    socket.send(frame);
  } catch {}
}

function tell(socket, value) {
  send(socket, JSON.stringify({ relay: value }));
}
