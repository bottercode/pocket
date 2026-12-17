// What the phone and the Mac say to each other, inside the sealed envelope.
//
// Phone to Mac:  hello {device} · ask {id, text} · decide {approval, yes} · stop {ask} · newChat {}
// Mac to phone:  welcome {mac, version} · started {ask, text} · step {ask, id, words, done}
//                reply {ask, text} · approval {ask, approval: {id, title, detail}}
//                approvalClosed {id} · finished {ask, error} · cleared {}

export const VERSION = 1;

/** How far apart the two clocks may be, and how long a message stays valid. */
export const FRESH_FOR_MS = 5 * 60 * 1000;

export function envelope(from, body) {
  return { v: VERSION, from, id: globalThis.crypto.randomUUID(), at: Date.now(), body };
}

/**
 * Refuses what a relay could fake without the key: a message bounced back to its sender,
 * an old message sent again, or a copy of one already handled. Sealing stops forgery; this stops replay.
 */
export class Guard {
  constructor(expectedFrom, now = () => Date.now()) {
    this.expectedFrom = expectedFrom;
    this.now = now;
    this.seen = new Map();
  }

  accept(message) {
    if (!message || message.v !== VERSION || message.from !== this.expectedFrom) return false;
    if (typeof message.id !== "string" || typeof message.at !== "number" || typeof message.body?.type !== "string") return false;
    const now = this.now();
    if (Math.abs(now - message.at) > FRESH_FOR_MS) return false;
    if (this.seen.has(message.id)) return false;
    this.seen.set(message.id, message.at);
    for (const [id, at] of this.seen) {
      if (now - at > FRESH_FOR_MS) this.seen.delete(id);
      else break;
    }
    return true;
  }
}

/**
 * The Mac's record of the question it's on, as the fewest messages that rebuild it.
 * A phone that connects or comes back is sent these and is up to date.
 */
export class Snapshot {
  constructor() {
    this.messages = [];
  }

  get current() {
    return this.messages[0]?.type === "started" ? this.messages[0].ask : null;
  }

  record(message) {
    switch (message.type) {
      case "started":
        this.messages = [message];
        return;
      case "cleared":
        this.messages = [];
        return;
      case "approvalClosed":
        this.messages = this.messages.filter((old) => !(old.type === "approval" && old.approval.id === message.id));
        return;
      case "step":
      case "reply":
      case "approval":
      case "finished": {
        if (message.ask !== this.current) return;
        const index = this.messages.findIndex((old) => replaces(old, message));
        if (index >= 0) this.messages[index] = message;
        else this.messages.push(message);
        return;
      }
      default:
    }
  }
}

function replaces(old, message) {
  if (message.type === "step") return old.type === "step" && old.id === message.id;
  if (message.type === "reply" || message.type === "finished") return old.type === message.type;
  return false;
}

/**
 * What the phone shows. Applying the same message twice changes nothing,
 * so the replay after reconnecting is safe.
 */
export class Conversation {
  constructor(turns = []) {
    this.turns = turns;
  }

  get running() {
    return [...this.turns].reverse().find((turn) => turn.state === "running") ?? null;
  }

  asked(id, text) {
    if (!this.find(id)) this.turns.push(newTurn(id, text));
  }

  apply(message) {
    switch (message.type) {
      case "welcome":
        // Running work is marked lost; the replay that follows brings back what the Mac still has.
        for (const turn of this.turns) if (turn.state === "running") turn.state = "lost";
        return;
      case "cleared":
        this.turns = [];
        return;
      case "started": {
        const turn = this.find(message.ask);
        if (!turn) this.turns.push(newTurn(message.ask, message.text));
        else if (turn.state === "lost") turn.state = "running";
        return;
      }
      case "step":
        return this.update(message.ask, (turn) => {
          const step = turn.steps.find((old) => old.id === message.id);
          if (step) Object.assign(step, { words: message.words, done: message.done });
          else turn.steps.push({ id: message.id, words: message.words, done: message.done });
        });
      case "reply":
        return this.update(message.ask, (turn) => {
          turn.reply = message.text;
        });
      case "approval":
        return this.update(message.ask, (turn) => {
          if (!turn.approvals.some((old) => old.id === message.approval.id)) turn.approvals.push(message.approval);
        });
      case "approvalClosed":
        for (const turn of this.turns) turn.approvals = turn.approvals.filter((old) => old.id !== message.id);
        return;
      case "finished":
        return this.update(message.ask, (turn) => {
          turn.approvals = [];
          turn.state = message.error ? "failed" : "done";
          turn.error = message.error ?? null;
          for (const step of turn.steps) step.done = true; // a step still open when the answer ends was cut short
        });
      default:
    }
  }

  find(id) {
    return this.turns.find((turn) => turn.id === id);
  }

  update(ask, change) {
    const turn = this.find(ask);
    if (!turn) return;
    if (turn.state === "lost") turn.state = "running";
    change(turn);
  }
}

function newTurn(id, question) {
  return { id, question, steps: [], reply: "", approvals: [], state: "running", error: null };
}

/** Waits 1, 2, 4, 8, 16, then 30 seconds between tries. */
export function retryDelay(attempt) {
  return Math.min(30_000, 1000 * 2 ** Math.max(0, attempt - 1));
}
