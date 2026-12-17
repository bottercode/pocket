import Brain
import CaseCore
import Connections
import Foundation
import Hands
import Meetings
import Notes
import Safety

public enum Toolbox {
    // outcome hears what came of a step that has something to say, like a WhatsApp message sent, for the chat to show.
    public static func tools(notes: NotesStore?, meetings: MeetingStore? = nil, whatsApp: (any WhatsAppAccess)? = nil,
                             outcome: @escaping ReportOutcome = { _ in }, confirm: @escaping Confirm) -> [Tool] {
        let tools = AppTools.all + FileTools.all + BrowserTools.all + ControlTools.all(confirm: confirm) + MessageTools.all(confirm: confirm)
            + (whatsApp.map { WhatsAppTools.all(whatsApp: $0, outcome: outcome) } ?? []) + PageTools.all + CaptureTools.all
        let memory = (notes.map { NoteTools.all(notes: $0) } ?? []) + ReminderTools.all
            + (meetings.map(MeetingTools.all) ?? [])
        return (tools + memory).map(recorded)
    }

    private static func recorded(_ tool: Tool) -> Tool {
        var recorded = tool
        recorded.run = { input in
            let result = await tool.run(input)
            ActivityLog.recordInCurrentTurn("tool", logged(tool.name, input: input, result: result))
            return result
        }
        return recorded
    }

    // What the activity log keeps of a tool call. WhatsApp's messages are never written down, so what those tools
    // read and send stays out.
    static func logged(_ name: String, input: JSON, result: Tool.Result) -> [String: JSON] {
        let isPrivate = WhatsAppTools.names.contains(name)
        var details: [String: JSON] = [
            "name": .string(name), "input": isPrivate ? withoutMessages(input) : hidingSecrets(in: input),
            "reply": .string(isPrivate && !result.isError ? "(WhatsApp, not kept)" : Redaction.hidingAll(in: result.text)),
            "failed": .bool(result.isError),
        ]
        if let image = result.image { details["picture"] = .string("\(image.type), \(image.data.count) bytes, not kept") }
        return details
    }

    static func withoutMessages(_ input: JSON) -> JSON {
        guard case .object(var fields) = input else { return hidingSecrets(in: input) }
        if fields["text"] != nil { fields["text"] = "(not kept)" }
        return hidingSecrets(in: .object(fields))
    }

    // A tool call's input as the chat keeps it, with passwords, codes and ID numbers hidden.
    public static func kept(_ input: JSON) -> JSON { hidingSecrets(in: input) }

    static func hidingSecrets(in value: JSON) -> JSON {
        switch value {
        case .string(let text): .string(Redaction.hidingAll(in: text))
        case .array(let items): .array(items.map(hidingSecrets))
        case .object(let object): .object(object.mapValues(hidingSecrets))
        default: value
        }
    }

    // Disconnecting WhatsApp forgets the chat names its tools learned.
    public static func forgetWhatsAppNames() { WhatsAppNames.forget() }

    public static func label(for name: String, input: JSON) -> String {
        let app = input["name"]?.string ?? "the app"
        let file = input["path"]?.string.map { URL(filePath: $0).lastPathComponent } ?? "the file"
        return switch name {
        case "WebSearch": input["query"]?.string.map { "Searching \u{201C}\($0)\u{201D}" } ?? "Searching the web"
        case "WebFetch": "Reading " + (sites(for: name, input: input)?.first ?? "a page")
        case "Agent": input["description"]?.string ?? "Working on it"
        case "mac_info": "Checking your Mac"
        case "apps_open": "Opening \(app)"
        case "apps_quit": "Quitting \(app)"
        case "browser_open": "Opening \(input["url"]?.string.flatMap { URL(string: $0)?.host() } ?? "the link")"
        case "files_find": searchLabel(input)
        case "files_open": "Opening \(file)"
        case "files_read": "Reading \(file)"
        case "screen_read": input["app"]?.string.map { "Reading \($0)" } ?? "Reading your screen"
        case "browser_tabs": tabsLabel(input)
        case "messages_read": input["person"]?.string.map { "Reading messages with \($0)" } ?? "Reading your messages"
        case "messages_send": "Sending to \(input["to"]?.string ?? "them")"
        case "whatsapp_read":
            input["person"]?.string.map { "Reading WhatsApp with \(WhatsAppNames.shown($0))" } ?? "Reading your WhatsApp"
        case "whatsapp_send": "Sending on WhatsApp to \(input["to"]?.string.map(WhatsAppNames.shown) ?? "them")"
        case "screen_controls": input["app"]?.string.map { "Looking at \($0)" } ?? "Looking at your screen"
        case "screen_look": input["app"]?.string.map { "Seeing \($0)" } ?? "Seeing your screen"
        case "capture_screenshot": "Taking a screenshot of " + CaptureTools.label(input)
        case "capture_recording": "Recording " + CaptureTools.label(input)
        case "screen_click": controlLabel(input).map { "Clicking \($0)" } ?? "Clicking"
        case "screen_fill": fillLabel(input)
        case "screen_keys":
            input["text"] != nil && input["keys"] == nil ? "Typing" : "Pressing " + KeysLabel.spoken(input["keys"]?.string ?? "keys")
        case "screen_menu": menuLabel(input)
        case "screen_scroll": scrollLabel(input)
        case "notes_add": "Saving a note"
        case "notes_remove": "Removing a note"
        case "projects_create": input["name"]?.string.map { "Making the project \($0)" } ?? "Making a project"
        case "projects_rename": input["to"]?.string.map { "Renaming the project to \($0)" } ?? "Renaming a project"
        case "projects_delete": input["name"]?.string.map { "Deleting the project \($0)" } ?? "Deleting a project"
        case "notes_move": "Moving notes"
        case "notes_search": "Searching your notes"
        case "notes_day": "Reading your notes"
        case "reminders_add": "Setting a reminder"
        case "reminders_list": "Checking your reminders"
        case "reminders_finish": "Updating a reminder"
        case "phone_message": "Writing a text to \(input["to"]?.string ?? "them") on your phone"
        case "phone_email": "Writing an email on your phone"
        case "phone_call": "Calling \(input["to"]?.string ?? "them") from your phone"
        case "phone_open": "Opening it on your phone"
        case "phone_shortcut": "Running \u{201C}\(input["name"]?.string ?? "a Shortcut")\u{201D} on your phone"
        case "phone_location": "Checking where your phone is"
        case "phone_contacts": "Looking in your phone's contacts"
        case "phone_calendar_add": "Adding \(input["title"]?.string.map { "\u{201C}\($0)\u{201D}" } ?? "an event") to your calendar"
        case "phone_clipboard": "Copying it to your phone"
        case "meetings_find": "Looking through your meetings"
        case "meetings_read": "Reading a meeting's notes"
        default: "Working"
        }
    }

    static func searchLabel(_ input: JSON) -> String {
        if let words = input["words"]?.string?.trimmingCharacters(in: .whitespaces), !words.isEmpty {
            return "Searching for \u{201C}\(words)\u{201D}"
        }
        if let folder = input["folder"]?.string { return "Looking in \(URL(filePath: folder).lastPathComponent)" }
        return "Searching your files"
    }

    static func controlLabel(_ input: JSON) -> String? {
        let label = input["number"]?.int.flatMap(Control.label(of:)) ?? input["name"]?.string
        return label.flatMap { $0.isEmpty ? nil : $0 }
    }

    static func menuLabel(_ input: JSON) -> String {
        let path = ControlTools.menuPath(input["path"]?.string ?? "")
        return path.isEmpty ? "Looking at the menus" : "Using " + Control.written(path)
    }

    static func scrollLabel(_ input: JSON) -> String {
        switch input["direction"]?.string.flatMap(Control.ScrollDirection.init) {
        case .top: "Scrolling to the top"
        case .bottom: "Scrolling to the bottom"
        case .up: "Scrolling up"
        case .down, nil: "Scrolling down"
        }
    }

    static func fillLabel(_ input: JSON) -> String {
        let label = controlLabel(input)
        return switch input["number"]?.int.flatMap(Control.kind(of:)) {
        case .dropdown: "Choosing " + (input["value"]?.string ?? label ?? "an option")
        case .date: "Setting " + (label ?? "the date")
        default: label.map { "Typing in \($0)" } ?? "Typing"
        }
    }

    static func tabsLabel(_ input: JSON) -> String {
        let count = input["tabs"]?.array?.count ?? 0
        return switch input["action"]?.string {
        case "show": "Switching tabs"
        case "close": count > 1 ? "Closing \(count) tabs" : "Closing a tab"
        default: "Looking at your tabs"
        }
    }

    static func schema(_ properties: [String: JSON], optional: Set<String> = []) -> JSON {
        let required = properties.keys.filter { !optional.contains($0) }.sorted()
        return ["type": "object", "properties": .object(properties), "required": .array(required.map(JSON.string))]
    }
}

enum KeysLabel {
    private static let symbols = ["ctrl": "⌃", "option": "⌥", "shift": "⇧", "cmd": "⌘"]

    static func spoken(_ keys: String) -> String {
        keys.split(separator: " ").map { word in
            guard let combo = KeyCombo(String(word)) else { return String(word) }
            let key = combo.key.count == 1 ? combo.key.uppercased() : combo.key.capitalized
            return combo.modifiers.compactMap { symbols[$0] }.joined() + key
        }.joined(separator: " ")
    }
}
