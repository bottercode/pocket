// Writes what the web side derives and seals, so PocketKit's tests can check Swift gets the same.
import { writeFileSync } from "node:fs";
import { openPairing, seal } from "../../web/shared/crypto.js";
import { envelope } from "../../web/shared/protocol.js";

const secret = "AAECAwQFBgcICQoLDA0ODxAREhMUFRYXGBkaGxwdHh8";
const { room, key } = await openPairing(secret);
const message = envelope("phone", { type: "ask", id: "q1", text: "Héllo from the web ✓" });
message.at = 1_800_000_000_000;
const frame = await seal(key, message);
writeFileSync(new URL("../../Packages/PocketKit/Tests/PocketKitTests/web-fixture.json", import.meta.url), JSON.stringify({ secret, room, frame }, null, 2));
console.log("room", room);
