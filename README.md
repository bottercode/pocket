# Pocket

**Case on your Mac, plus your iPhone as its hands.**

Pocket is Case with a phone. Everything Case does on the Mac still works the same. Pocket adds an iPhone app:
you ask from the phone, Case thinks on your Mac with the Claude subscription it already uses, and things get done
on either device. "Text Sam I'm 10 minutes late." "Where am I, and how far is the airport?" "Turn on Do Not
Disturb." "Find the deck I made yesterday and summarise it." Each step shows on the phone, and anything risky waits
for your OK there.

## How it fits together

```
 iPhone (Pocket app)  ⇄  relay (Node, passes sealed messages)  ⇄  Mac (Case + Claude Code)
   phone tools             can't read anything                     thinks, and runs Mac tools
```

- **One secret, shown once as a QR code.** From it come the relay room's name and an AES-GCM key, through HKDF.
  Every message is sealed end to end. The relay only sees which room a message belongs to, and it refuses old or
  repeated messages.
- **Phone tools** (`phone_message`, `phone_email`, `phone_call`, `phone_open`, `phone_shortcut`, `phone_location`,
  `phone_contacts`, `phone_calendar_add`, `phone_clipboard`) sit in Case's toolbox like any other tool. When Claude
  calls one, Case sends it to the phone and waits for the result. iOS doesn't let apps send a text or email by
  themselves, so the phone opens its own sheet and you tap Send. Shortcuts cover the rest of the phone: Focus,
  settings, smart home.
- Phone tools work while Pocket is open on the phone. A browser can also open the pairing link and chat, but it
  can't run phone tools.

| Folder | What it is |
| --- | --- |
| `Packages/PocketKit` | Swift: pairing, sealing, the relay connection, the conversation (shared by Mac and phone) |
| `Packages/CaseKit/Sources/PhoneLink` | Case's end: questions from the phone, approvals on the phone, the phone tools |
| `Phone/` | The iPhone app |
| `cloudflare/` | The relay as a Cloudflare Worker (the hosted one) |
| `relay/` | The same relay in Node, for running it yourself; it also serves `web/` |
| `web/` | Browser version of the phone app, same protocol in JavaScript |

## Try it

1. The relay runs free on Cloudflare at `https://pocket-relay.gigsift.workers.dev` (`cloudflare/worker.js`: one
   Durable Object per pairing; `npm run deploy` to update it). To keep everything on your Wi-Fi instead, run
   `npm install && npm start` (port 8787). `RELAY_URL=<address> npm test` checks any relay.
2. Build and run Case (`xcodegen`, then the **Case** scheme). In its menu, choose **Pair your phone…**. Under
   **Relay**, you can switch to a relay on your Wi-Fi or your own deployment.
3. Build the **Pocket** scheme to your iPhone and scan the code. Or scan it with the Camera to use the browser
   version.

Tests: `npm test`, `swift test` in `Packages/PocketKit`, and `swift test --filter PhoneLinkTests` in `Packages/CaseKit`.

---

# Case

**The assistant that lives in your Mac's notch, and actually gets things done.**

Hold ⌥⌘ and talk, or tap it and type. Case answers right under the notch, without opening a window or pulling
you out of what you're doing. It reads what's on your screen, works your apps for you, and remembers what
matters. It runs on the Claude Code you already have.

## What it does

**Does the work, not just the talking.** "Fill this form." "Open my resume." "Text Devansh I'm running late."
Case clicks, types and scrolls in your apps, with its own amber cursor, while yours stays where you left it.
Anything that sends, pays or deletes waits for your yes.

**Knows what you're looking at.** "Summarise this page." "What does this error mean?" Case reads the window in
front of you, including pages you're signed in to, and can look at it when the text isn't enough.

**Remembers, so you don't have to.** Tell it something once and it's noted: plans, people, ideas. Ask
later in your own words, even in Hinglish, and it finds it by meaning, not just keywords. Every day gets its own
note and an evening summary.

**Reminds you.** "Remind me at 6" goes to Apple Reminders, so it reaches your iPhone and Watch. A note with a
to-do links to its reminder.

**Gets to know you in two minutes.** The first time, Case asks a few quick questions: your name, your work, the
people you talk to most, your apps. From then on it knows who "Devansh" is, even when your voice gets the name wrong.
It keeps learning after each chat, and the Memory page shows everything it remembers, for you to change or forget.

## Private by design

- Your notes, files and history are kept on your Mac, not in someone's cloud. Claude sees only what a question
  needs, and search by meaning runs on the Mac itself.
- Passwords, card numbers and keys are hidden before Claude ever sees them.
- Secrets like SSH keys and `.env` files are off limits, always.
- Every question, action and answer is logged on your Mac, so you can always see what Case did.

## Built properly

Native Swift and SwiftUI, not a web app in a wrapper. On-device speech, an on-device embedding model, and over
500 tests, including live runs against real Claude.

## Get it running

Case needs macOS 26 and [Claude Code](https://code.claude.com/docs/en/setup), signed in.

1. `brew install xcodegen`, then `xcodegen` in this folder
2. `xcodebuild -downloadComponent MetalToolchain`, once
3. Open `Case.xcodeproj` and press ⌘R

Setup walks you through each permission in the notch, one at a time.

How it's built, tested and kept safe: [docs/how-it-works.md](docs/how-it-works.md).
