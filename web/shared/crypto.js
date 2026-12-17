// End-to-end encryption between the phone and the Mac. The relay in between only ever sees
// a room name and sealed bytes. Runs unchanged in the browser and in Node 20+ (Web Crypto).

const subtle = globalThis.crypto.subtle;
const text = new TextEncoder();
const words = new TextDecoder();

export const SECRET_BYTES = 32;

export function toBase64URL(bytes) {
  let binary = "";
  for (const byte of bytes) binary += String.fromCharCode(byte);
  return btoa(binary).replaceAll("+", "-").replaceAll("/", "_").replace(/=+$/, "");
}

export function fromBase64URL(value) {
  if (typeof value !== "string" || !/^[A-Za-z0-9_-]*$/.test(value)) throw new Error("not base64url");
  const padded = value.replaceAll("-", "+").replaceAll("_", "/") + "=".repeat((4 - (value.length % 4)) % 4);
  const binary = atob(padded);
  return Uint8Array.from(binary, (char) => char.charCodeAt(0));
}

/** 32 random bytes: the whole pairing. Whoever has it can talk to the Mac. */
export function newSecret() {
  return toBase64URL(globalThis.crypto.getRandomValues(new Uint8Array(SECRET_BYTES)));
}

/**
 * Turns the pairing secret into a room name for the relay and a separate key for sealing.
 * Both come from HKDF with different labels, so knowing the room says nothing about the key.
 */
export async function openPairing(secret) {
  const bytes = fromBase64URL(secret);
  if (bytes.length !== SECRET_BYTES) throw new Error("A pairing secret is 32 bytes.");
  const base = await subtle.importKey("raw", bytes, "HKDF", false, ["deriveBits", "deriveKey"]);
  const params = (label) => ({ name: "HKDF", hash: "SHA-256", salt: new Uint8Array(0), info: text.encode(label) });
  const room = toBase64URL(new Uint8Array(await subtle.deriveBits(params("pocket room v1"), base, 128)));
  const key = await subtle.deriveKey(params("pocket seal v1"), base, { name: "AES-GCM", length: 256 }, false, [
    "encrypt",
    "decrypt",
  ]);
  return { room, key };
}

/** AES-GCM with a fresh random 96-bit nonce per message. */
export async function seal(key, value) {
  const iv = globalThis.crypto.getRandomValues(new Uint8Array(12));
  const sealed = await subtle.encrypt({ name: "AES-GCM", iv }, key, text.encode(JSON.stringify(value)));
  return JSON.stringify({ iv: toBase64URL(iv), ct: toBase64URL(new Uint8Array(sealed)) });
}

/** Throws if the frame wasn't sealed with this key or was changed on the way. */
export async function unseal(key, frame) {
  const { iv, ct } = JSON.parse(frame);
  const plain = await subtle.decrypt({ name: "AES-GCM", iv: fromBase64URL(iv) }, key, fromBase64URL(ct));
  return JSON.parse(words.decode(plain));
}
