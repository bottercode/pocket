import { openPairing, seal, unseal } from "./shared/crypto.js";
import { Conversation, envelope, Guard, retryDelay } from "./shared/protocol.js";

const SECRET = "pocket.secret";
const MAC = "pocket.mac";
const TURNS = "pocket.turns";
const INSTALL_HIDDEN = "pocket.install-hidden";
const KEPT_TURNS = 40;

const $ = (id) => document.getElementById(id);
const standalone = matchMedia("(display-mode: standalone)").matches || navigator.standalone === true;

const state = {
  key: null,
  room: null,
  socket: null,
  status: "connecting", // connecting · offline (the Mac isn't there) · connected
  attempts: 0,
  retry: null,
  guard: new Guard("mac"),
  conversation: new Conversation(loadTurns()),
};

// ---------- Pairing ----------

async function start() {
  if ("serviceWorker" in navigator) navigator.serviceWorker.register("/sw.js").catch(() => {});
  const fromLink = new URLSearchParams(location.hash.slice(1)).get("k");
  if (fromLink) {
    await pair(fromLink);
    // In Safari the key stays in the address so "Add to Home Screen" carries it into the installed app,
    // which keeps its own storage. Once installed, it's taken out of sight.
    if (standalone) history.replaceState(null, "", location.pathname);
    return;
  }
  const saved = localStorage.getItem(SECRET);
  if (saved) await pair(saved);
  else showPairing();
}

async function pair(secret, problemIfBad = true) {
  try {
    const { room, key } = await openPairing(secret);
    if (localStorage.getItem(SECRET) !== secret) {
      localStorage.setItem(SECRET, secret);
      localStorage.removeItem(TURNS);
      state.conversation = new Conversation();
    }
    Object.assign(state, { room, key });
    showChat();
    connect();
  } catch {
    showPairing(problemIfBad ? "That isn't a working pairing link. Make a new one on your Mac." : null);
  }
}

function showPairing(problem = null) {
  $("chat").hidden = true;
  $("pair").hidden = false;
  $("pair-problem").hidden = !problem;
  $("pair-problem").textContent = problem ?? "";
}

function showChat() {
  $("pair").hidden = true;
  $("chat").hidden = false;
  $("mac-name").textContent = localStorage.getItem(MAC) ?? "Your Mac";
  const isAppleTouch = /iPhone|iPad|iPod/.test(navigator.userAgent);
  $("install").hidden = standalone || !isAppleTouch || localStorage.getItem(INSTALL_HIDDEN) === "yes";
  render();
}

$("paste-form").addEventListener("submit", (event) => {
  event.preventDefault();
  const value = $("paste-input").value.trim();
  const secret = value.includes("#k=") ? new URLSearchParams(value.split("#")[1]).get("k") : value;
  pair(secret);
});

// ---------- Connection ----------

function connect() {
  clearTimeout(state.retry);
  const socket = new WebSocket(`${location.protocol === "https:" ? "wss" : "ws"}://${location.host}/ws?room=${state.room}&role=phone`);
  state.socket = socket;
  setStatus("connecting");
  socket.addEventListener("open", () => {
    state.attempts = 0;
  });
  socket.addEventListener("message", (event) => receive(event.data));
  socket.addEventListener("close", () => {
    if (state.socket !== socket) return;
    state.socket = null;
    setStatus("connecting");
    state.attempts += 1;
    state.retry = setTimeout(connect, retryDelay(state.attempts));
  });
}

async function receive(frame) {
  let parsed;
  try {
    parsed = JSON.parse(frame);
  } catch {
    return;
  }
  if (parsed.relay) {
    if (parsed.relay.mac) send({ type: "hello", device: deviceName() });
    else setStatus("offline");
    return;
  }
  let message;
  try {
    message = await unseal(state.key, frame);
  } catch {
    return;
  }
  if (!state.guard.accept(message)) return;
  const body = message.body;
  if (body.type === "toolCall") {
    // A browser can't text, call or run Shortcuts, so Case hears that at once instead of waiting it out.
    send({ type: "toolResult", id: body.id, ok: false, text: "The person is using Pocket in a browser, which can't do phone actions. The Pocket iPhone app can." });
    return;
  }
  if (body.type === "welcome") {
    localStorage.setItem(MAC, body.mac);
    $("mac-name").textContent = body.mac;
    setStatus("connected");
  }
  state.conversation.apply(body);
  saveTurns();
  render();
}

/** Sends now or not at all: nothing waits to be sent while the Mac is away. */
async function send(body) {
  if (state.socket?.readyState !== WebSocket.OPEN) return false;
  state.socket.send(await seal(state.key, envelope("phone", body)));
  return true;
}

function setStatus(status) {
  state.status = status;
  const words = { connecting: "Connecting…", offline: "Mac is offline", connected: "Connected" }[status];
  $("status").dataset.state = status;
  $("status").lastElementChild.textContent = words;
  render();
}

document.addEventListener("visibilitychange", () => {
  if (document.visibilityState === "visible" && state.key && !state.socket) {
    state.attempts = 0;
    connect();
  }
});

function deviceName() {
  if (/iPhone/.test(navigator.userAgent)) return "iPhone";
  if (/iPad/.test(navigator.userAgent)) return "iPad";
  if (/Android/.test(navigator.userAgent)) return "Android phone";
  return "Browser";
}

// ---------- Asking ----------

$("composer").addEventListener("submit", async (event) => {
  event.preventDefault();
  const text = $("question").value.trim();
  if (!text || state.conversation.running) return;
  if (state.status !== "connected") return flash("Your Mac isn't connected, so nothing was sent.");
  const id = crypto.randomUUID();
  if (!(await send({ type: "ask", id, text }))) return flash("Couldn't send. Try again in a moment.");
  state.conversation.asked(id, text);
  $("question").value = "";
  grow();
  saveTurns();
  render();
});

$("question").addEventListener("keydown", (event) => {
  if (event.key === "Enter" && !event.shiftKey && !event.isComposing && matchMedia("(pointer: fine)").matches) {
    event.preventDefault();
    $("composer").requestSubmit();
  }
});
$("question").addEventListener("input", grow);

function grow() {
  const box = $("question");
  box.style.height = "auto";
  box.style.height = `${Math.min(box.scrollHeight, 140)}px`;
}

$("stop").addEventListener("click", () => {
  const running = state.conversation.running;
  if (running) send({ type: "stop", ask: running.id });
});

$("menu-button").addEventListener("click", () => toggleMenu());
document.addEventListener("click", (event) => {
  if (!$("menu").hidden && !event.target.closest("#menu, #menu-button")) toggleMenu(false);
});

function toggleMenu(open = $("menu").hidden) {
  $("menu").hidden = !open;
  $("menu-button").setAttribute("aria-expanded", String(open));
}

$("new-chat").addEventListener("click", async () => {
  toggleMenu(false);
  if (state.conversation.running) return flash("Stop the current question first.");
  if (!(await send({ type: "newChat" }))) return flash("Your Mac isn't connected.");
});

$("forget").addEventListener("click", () => {
  toggleMenu(false);
  if (!confirm("Forget this Mac? You'll need to scan its code again.")) return;
  state.socket?.close();
  state.socket = null;
  clearTimeout(state.retry);
  for (const key of [SECRET, MAC, TURNS]) localStorage.removeItem(key);
  state.conversation = new Conversation();
  showPairing();
});

$("install-close").addEventListener("click", () => {
  localStorage.setItem(INSTALL_HIDDEN, "yes");
  $("install").hidden = true;
});

// ---------- Drawing ----------

function render() {
  const { turns, running } = state.conversation;
  const list = $("turns");
  $("empty").hidden = turns.length > 0;
  const nearBottom = list.scrollHeight - list.scrollTop - list.clientHeight < 120;

  for (const old of list.querySelectorAll(".turn")) old.remove();
  for (const turn of turns) list.append(drawTurn(turn));

  $("send").hidden = Boolean(running);
  $("stop").hidden = !running;
  $("send").disabled = state.status !== "connected";
  if (nearBottom) list.scrollTop = list.scrollHeight;
}

function element(tag, className, text) {
  const node = document.createElement(tag);
  if (className) node.className = className;
  if (text != null) node.textContent = text;
  return node;
}

function drawTurn(turn) {
  const box = element("article", "turn");
  box.append(element("p", "question", turn.question));

  if (turn.steps.length) {
    const steps = element("ul", "steps");
    for (const step of turn.steps) {
      const line = element("li", step.done ? "done" : "busy");
      line.append(element("i", "", step.done ? "✓" : ""), element("span", "", step.words));
      steps.append(line);
    }
    box.append(steps);
  }

  for (const approval of turn.approvals) box.append(drawApproval(approval));

  if (turn.reply) box.append(drawReply(turn.reply));

  if (turn.state === "running" && !turn.steps.length && !turn.reply) box.append(element("p", "note busy-line", "Sending to your Mac…"));
  if (turn.state === "failed") box.append(element("p", "note failed", turn.error));
  if (turn.state === "lost") box.append(element("p", "note lost", "Lost touch with your Mac while this ran. Ask again to see where it got to."));
  return box;
}

/**
 * A little Markdown: ``` blocks, `code` and **bold**. Built from text nodes, never innerHTML,
 * so nothing in a reply can run as code on the phone.
 */
function drawReply(text) {
  const reply = element("div", "reply");
  text.split(/```[^\n]*\n?/).forEach((part, index) => {
    if (index % 2 === 1) {
      reply.append(element("pre", "", part.replace(/\n$/, "")));
      return;
    }
    if (!part.trim()) return;
    const paragraph = element("p");
    for (const piece of part.trim().split(/(`[^`\n]+`|\*\*[^*\n]+\*\*)/)) {
      if (/^`[^`]+`$/.test(piece)) paragraph.append(element("code", "", piece.slice(1, -1)));
      else if (/^\*\*[^*]+\*\*$/.test(piece)) paragraph.append(element("strong", "", piece.slice(2, -2)));
      else if (piece) paragraph.append(document.createTextNode(piece));
    }
    reply.append(paragraph);
  });
  return reply;
}

function drawApproval(approval) {
  const card = element("div", "approval");
  card.append(element("p", "approval-title", approval.title));
  if (approval.detail) card.append(element("pre", "approval-detail", approval.detail));
  const buttons = element("div", "approval-buttons");
  const no = element("button", "no", "Don't");
  const yes = element("button", "yes", "Allow");
  for (const [button, answer] of [
    [no, false],
    [yes, true],
  ]) {
    button.type = "button";
    button.disabled = state.status !== "connected" || approval.answered;
    button.addEventListener("click", async () => {
      // The card stays until the Mac says it's settled; the buttons just stop taking another tap.
      if (await send({ type: "decide", approval: approval.id, yes: answer })) {
        approval.answered = true;
        render();
      }
    });
  }
  buttons.append(no, yes);
  card.append(buttons);
  return card;
}

let flashTimer;
function flash(words) {
  let toast = document.querySelector(".toast");
  if (!toast) {
    toast = element("div", "toast");
    toast.setAttribute("role", "status");
    document.body.append(toast);
  }
  toast.textContent = words;
  toast.classList.add("show");
  clearTimeout(flashTimer);
  flashTimer = setTimeout(() => toast.classList.remove("show"), 3000);
}

function loadTurns() {
  try {
    return JSON.parse(localStorage.getItem(TURNS) ?? "[]");
  } catch {
    return [];
  }
}

function saveTurns() {
  localStorage.setItem(TURNS, JSON.stringify(state.conversation.turns.slice(-KEPT_TURNS)));
}

start();
