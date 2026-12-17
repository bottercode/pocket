import Brain
import CaseCore
import Foundation
import PocketKit

/// Tools that run on the person's iPhone through Pocket. Case decides here on the Mac; the phone does the work
/// and says what happened. Messages, mail and calls open the phone's own sheet, so nothing goes out without a tap there.
public enum PhoneTools {
    public static let names = ["phone_message", "phone_email", "phone_call", "phone_open", "phone_shortcut",
                               "phone_location", "phone_contacts", "phone_calendar_add", "phone_clipboard"]

    public static func all(link: PhoneLink, confirm: @escaping Confirm) -> [Tool] {
        func forward(_ name: String) -> @Sendable (JSON) async -> Tool.Result {
            { input in await link.call(name, Value(input)) }
        }
        return [
            Tool(
                name: "phone_message",
                description: "Writes a text (iMessage or SMS) on the person's iPhone, ready to send: the phone shows it and they "
                    + "tap Send there, so it's never sent without them. Use for texting from the phone; for WhatsApp use the "
                    + "whatsapp tools. `to` is a phone number, or a name the phone looks up in its contacts.",
                schema: schema(["to": ["type": "string"], "text": ["type": "string"]])
            ) { input in
                guard input["to"]?.string?.isEmpty == false, input["text"]?.string?.isEmpty == false else {
                    return .error("Say who to text and what to say.")
                }
                return await link.call("phone_message", Value(input))
            },
            Tool(
                name: "phone_email",
                description: "Writes an email in the iPhone's Mail, ready to send: the person taps Send there.",
                schema: schema(["to": ["type": "string"], "subject": ["type": "string"], "body": ["type": "string"]], optional: ["subject"]),
                run: forward("phone_email")
            ),
            Tool(
                name: "phone_call",
                description: "Starts a phone call from the iPhone. The phone asks the person to confirm before it dials.",
                schema: schema(["to": ["type": "string", "description": "A phone number, or a contact's name."]]),
                run: forward("phone_call")
            ),
            Tool(
                name: "phone_open",
                description: "Opens a link on the iPhone: a web page, a map search (https://maps.apple.com/?q=…), directions "
                    + "(https://maps.apple.com/?daddr=…), or an app's own link such as spotify:, music:, youtube:. "
                    + "Use it to show the person something on the phone or to start something in an app.",
                schema: schema(["url": ["type": "string"]]),
                run: forward("phone_open")
            ),
            Tool(
                name: "phone_shortcut",
                description: "Runs one of the person's Shortcuts on the iPhone by its exact name, with optional text input, "
                    + "and returns what it outputs. Shortcuts reach most of the phone: Focus and Do Not Disturb, settings, "
                    + "smart home, Health, apps' own actions. If you don't know the name, ask the person. The person "
                    + "approves each run.",
                schema: schema(["name": ["type": "string"], "input": ["type": "string"]], optional: ["input"])
            ) { input in
                guard let name = input["name"]?.string, !name.isEmpty else { return .error("Give the Shortcut's name.") }
                let detail = input["input"]?.string.map { "With: \($0)" }
                guard await confirm(Confirmation(title: "Run the Shortcut \u{201C}\(name)\u{201D} on your phone?", detail: detail)) else {
                    return .error("The person said no.")
                }
                return await link.call("phone_shortcut", Value(input))
            },
            Tool(
                name: "phone_location",
                description: "Where the iPhone is now: coordinates, the address, and how exact it is.",
                schema: schema([:]),
                run: forward("phone_location")
            ),
            Tool(
                name: "phone_contacts",
                description: "Finds people in the iPhone's contacts by name, with their numbers and email addresses.",
                schema: schema(["query": ["type": "string"]]),
                run: forward("phone_contacts")
            ),
            Tool(
                name: "phone_calendar_add",
                description: "Adds an event to the iPhone's default calendar. Times are local, like 2026-12-18 15:00.",
                schema: schema([
                    "title": ["type": "string"], "start": ["type": "string"], "end": ["type": "string"],
                    "location": ["type": "string"], "notes": ["type": "string"],
                ], optional: ["end", "location", "notes"]),
                run: forward("phone_calendar_add")
            ),
            Tool(
                name: "phone_clipboard",
                description: "Copies text to the iPhone's clipboard, so the person can paste it anywhere on the phone.",
                schema: schema(["text": ["type": "string"]]),
                run: forward("phone_clipboard")
            ),
        ]
    }

    static func schema(_ properties: [String: JSON], optional: Set<String> = []) -> JSON {
        [
            "type": "object",
            "properties": .object(properties),
            "required": .array(properties.keys.filter { !optional.contains($0) }.sorted().map(JSON.string)),
            "additionalProperties": false,
        ]
    }

    /// What Case's instructions say about the phone, added only while a phone is paired.
    public static let instructions = """
        # The person's phone

        The person may ask from Pocket, the app on their iPhone; such a question starts with [From the phone]. They're \
        probably away from the Mac then: keep replies short, and approvals reach them on the phone.

        Tools whose names start with phone_ act on the iPhone itself, and the rest act on this Mac. Pick by what they \
        mean: "text Sam", "call mom", "where am I", "open this on my phone", "turn on Do Not Disturb" (a Shortcut) are \
        the phone's; files, apps and the screen here are the Mac's. Reminders and notes sync to the phone already, so the \
        Mac's tools serve both. Phone tools only work while Pocket is open on the phone; if one says the phone isn't \
        connected, tell the person to open Pocket.
        """
}
