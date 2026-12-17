// The relay: serves the Pocket web app and passes sealed messages between a Mac and its phones.
// It can't read or forge them (they're sealed with a key it never sees) and it stores nothing.

import { createReadStream, statSync } from "node:fs";
import { createServer } from "node:http";
import { extname, join, normalize, resolve } from "node:path";
import { fileURLToPath } from "node:url";
import { WebSocketServer } from "ws";

const WEB = resolve(fileURLToPath(new URL("../web", import.meta.url)));
const PORT = Number(process.env.PORT ?? 8787);

export const LIMITS = {
  frameBytes: 256 * 1024,
  phonesPerRoom: 8,
  rooms: 10_000,
  // A token bucket per connection: 20 messages a second, bursts up to 60.
  perSecond: 20,
  burst: 60,
};

const ROOM = /^[A-Za-z0-9_-]{22}$/;

const TYPES = {
  ".html": "text/html; charset=utf-8",
  ".js": "text/javascript; charset=utf-8",
  ".css": "text/css; charset=utf-8",
  ".webmanifest": "application/manifest+json",
  ".png": "image/png",
  ".svg": "image/svg+xml",
};

const HEADERS = {
  "Content-Security-Policy":
    "default-src 'self'; connect-src 'self'; img-src 'self' data:; style-src 'self'; script-src 'self'; base-uri 'none'; frame-ancestors 'none'",
  "Referrer-Policy": "no-referrer",
  "X-Content-Type-Options": "nosniff",
  "Strict-Transport-Security": "max-age=31536000",
};

function serveFile(request, response) {
  const path = new URL(request.url, "http://x").pathname;
  if (path === "/healthz") {
    response.writeHead(200, { "Content-Type": "text/plain" }).end("ok");
    return;
  }
  const relative = normalize(path === "/" ? "/index.html" : path);
  const file = join(WEB, relative);
  const type = TYPES[extname(file)];
  let found = false;
  try {
    found = file.startsWith(WEB + "/") && type && statSync(file).isFile();
  } catch {}
  if (!found || request.method !== "GET") {
    response.writeHead(404, { "Content-Type": "text/plain", ...HEADERS }).end("Not found");
    return;
  }
  const revalidate = file.endsWith(".html") || file.endsWith("sw.js") || file.endsWith(".webmanifest");
  response.writeHead(200, {
    "Content-Type": type,
    "Cache-Control": revalidate ? "no-cache" : "public, max-age=300",
    ...HEADERS,
  });
  createReadStream(file).pipe(response);
}

export function startRelay({ port = PORT, log = console.log } = {}) {
  const rooms = new Map();
  const server = createServer(serveFile);
  const sockets = new WebSocketServer({ server, path: "/ws", maxPayload: LIMITS.frameBytes });

  const tell = (socket, value) => socket.readyState === 1 && socket.send(JSON.stringify({ relay: value }));
  const presence = (room) => {
    for (const phone of room.phones) tell(phone, { mac: Boolean(room.mac) });
    if (room.mac) tell(room.mac, { phones: room.phones.size });
  };

  sockets.on("connection", (socket, request) => {
    const query = new URL(request.url, "http://x").searchParams;
    const name = query.get("room");
    const role = query.get("role");
    if (!ROOM.test(name ?? "") || !["mac", "phone"].includes(role)) return socket.close(4400, "bad room or role");

    let room = rooms.get(name);
    if (!room) {
      if (rooms.size >= LIMITS.rooms) return socket.close(4503, "relay full");
      room = { mac: null, phones: new Set() };
      rooms.set(name, room);
    }
    if (role === "phone" && room.phones.size >= LIMITS.phonesPerRoom) return socket.close(4429, "too many phones");

    if (role === "mac") {
      // One Mac per room: a newer connection (say after the Mac woke up) takes over.
      room.mac?.close(4409, "replaced");
      room.mac = socket;
      presence(room);
    } else {
      room.phones.add(socket);
      presence(room);
    }

    let tokens = LIMITS.burst;
    let filled = Date.now();
    socket.alive = true;
    socket.on("pong", () => (socket.alive = true));

    socket.on("message", (data, isBinary) => {
      const now = Date.now();
      tokens = Math.min(LIMITS.burst, tokens + ((now - filled) / 1000) * LIMITS.perSecond);
      filled = now;
      if (tokens < 1) return socket.close(4429, "slow down");
      tokens -= 1;
      if (isBinary) return;
      const frame = data.toString();
      if (role === "mac") {
        for (const phone of room.phones) if (phone.readyState === 1) phone.send(frame);
      } else if (room.mac?.readyState === 1) {
        room.mac.send(frame);
      } else {
        tell(socket, { mac: false });
      }
    });

    socket.on("close", () => {
      if (role === "mac" && room.mac === socket) {
        room.mac = null;
        presence(room);
      }
      if (room.phones.delete(socket) && room.mac) tell(room.mac, { phones: room.phones.size });
      if (!room.mac && room.phones.size === 0) rooms.delete(name);
    });
    socket.on("error", () => {});
  });

  // Proxies drop quiet connections, so every socket is pinged; one that doesn't answer is cut.
  const heartbeat = setInterval(() => {
    for (const socket of sockets.clients) {
      if (!socket.alive) {
        socket.terminate();
        continue;
      }
      socket.alive = false;
      socket.ping();
    }
  }, 25_000);

  server.listen(port, () => log(`Pocket relay on :${server.address().port}`));
  return {
    server,
    rooms,
    close() {
      clearInterval(heartbeat);
      for (const socket of sockets.clients) socket.terminate();
      sockets.close();
      server.close();
    },
  };
}

if (process.argv[1] === fileURLToPath(import.meta.url)) startRelay();
