import Contacts
import CoreLocation
import EventKit
import Foundation
import MessageUI
import PocketKit
import UIKit

/// Does what Case asks of the phone. iOS lets an app write a text or an email but not send it, so those open the
/// phone's own sheet and the person taps Send: the result says whether they did.
@MainActor
final class PhoneActions: NSObject {
    nonisolated struct Result: Sendable {
        let ok: Bool
        let text: String

        nonisolated static func done(_ text: String) -> Result { Result(ok: true, text: text) }
        nonisolated static func failed(_ text: String) -> Result { Result(ok: false, text: text) }
    }

    private var composing: CheckedContinuation<Result, Never>?
    private var shortcuts: [String: CheckedContinuation<Result, Never>] = [:]
    private let locations = CLLocationManager()

    func run(_ tool: String, input: Value) async -> Result {
        switch tool {
        case "phone_message": await message(to: input["to"]?.string ?? "", text: input["text"]?.string ?? "")
        case "phone_email": await email(to: input["to"]?.string ?? "", subject: input["subject"]?.string, body: input["body"]?.string ?? "")
        case "phone_call": await call(input["to"]?.string ?? "")
        case "phone_open": await open(input["url"]?.string ?? "")
        case "phone_shortcut": await shortcut(input["name"]?.string ?? "", input: input["input"]?.string)
        case "phone_location": await location()
        case "phone_contacts": await contacts(matching: input["query"]?.string ?? "")
        case "phone_calendar_add": await addEvent(input)
        case "phone_clipboard": clipboard(input["text"]?.string ?? "")
        default: .failed("This version of Pocket can't do \(tool). Update Pocket on the phone.")
        }
    }

    // MARK: Messages, mail and calls

    private func message(to: String, text: String) async -> Result {
        guard MFMessageComposeViewController.canSendText() else { return .failed("This phone can't send texts.") }
        guard let number = await number(for: to) else { return .failed("Couldn't find \(to) in the phone's contacts.") }
        let sheet = MFMessageComposeViewController()
        sheet.recipients = [number.value]
        sheet.body = text
        sheet.messageComposeDelegate = self
        return await present(sheet) { "The text to \(number.label) is open on the phone" }
    }

    private func email(to: String, subject: String?, body: String) async -> Result {
        let address = to.contains("@") ? to : await emailAddress(for: to)
        guard let address else { return .failed("Couldn't find an email address for \(to).") }
        guard MFMailComposeViewController.canSendMail() else {
            var parts = URLComponents(string: "mailto:\(address)")
            parts?.queryItems = [URLQueryItem(name: "subject", value: subject ?? ""), URLQueryItem(name: "body", value: body)]
            guard let url = parts?.url, await UIApplication.shared.open(url) else { return .failed("No mail app is set up on the phone.") }
            return .done("Opened the email to \(address) in the phone's mail app; the person sends it from there.")
        }
        let sheet = MFMailComposeViewController()
        sheet.setToRecipients([address])
        sheet.setSubject(subject ?? "")
        sheet.setMessageBody(body, isHTML: false)
        sheet.mailComposeDelegate = self
        return await present(sheet) { "The email to \(address) is open on the phone" }
    }

    private func call(_ who: String) async -> Result {
        guard let number = await number(for: who) else { return .failed("Couldn't find a number for \(who).") }
        let digits = number.value.filter { $0.isNumber || $0 == "+" }
        guard let url = URL(string: "tel://\(digits)"), await UIApplication.shared.open(url) else {
            return .failed("This phone can't make calls.")
        }
        return .done("Asked the phone to call \(number.label) (\(number.value)); iOS asks the person to confirm.")
    }

    private func present(_ sheet: UIViewController, opened: () -> String) async -> Result {
        guard composing == nil else { return .failed("Another message is already open on the phone.") }
        guard let top = Self.topController() else { return .failed("Pocket isn't on screen. Open it on the phone and try again.") }
        _ = opened()
        return await withCheckedContinuation { continuation in
            composing = continuation
            top.present(sheet, animated: true)
        }
    }

    private func finishComposing(_ controller: UIViewController, _ result: Result) {
        controller.dismiss(animated: true)
        composing?.resume(returning: result)
        composing = nil
    }

    // MARK: Links and Shortcuts

    private func open(_ text: String) async -> Result {
        guard let url = URL(string: text), let scheme = url.scheme?.lowercased(), !["javascript", "file", "data"].contains(scheme) else {
            return .failed("That isn't a link the phone can open.")
        }
        return await UIApplication.shared.open(url) ? .done("Opened \(text) on the phone.") : .failed("No app on the phone opens \(text).")
    }

    /// Runs it through Shortcuts' x-callback-url, which comes back to pocket:// with the Shortcut's output.
    private func shortcut(_ name: String, input: String?) async -> Result {
        let id = UUID().uuidString.lowercased()
        var parts = URLComponents(string: "shortcuts://x-callback-url/run-shortcut")!
        parts.queryItems = [URLQueryItem(name: "name", value: name)]
            + (input.map { [URLQueryItem(name: "input", value: "text"), URLQueryItem(name: "text", value: $0)] } ?? [])
            + ["success", "error", "cancel"].map { URLQueryItem(name: "x-\($0)", value: "pocket://shortcut/\($0)?id=\(id)") }
        guard let url = parts.url, await UIApplication.shared.open(url) else { return .failed("Couldn't open Shortcuts.") }
        let timeout = Task {
            try? await Task.sleep(for: .seconds(120))
            shortcuts.removeValue(forKey: id)?.resume(returning: .failed("The Shortcut didn't finish in two minutes."))
        }
        defer { timeout.cancel() }
        return await withCheckedContinuation { shortcuts[id] = $0 }
    }

    func opened(_ url: URL) {
        guard url.scheme == "pocket", url.host == "shortcut" else { return }
        let parts = URLComponents(url: url, resolvingAgainstBaseURL: false)
        let value = { (name: String) in parts?.queryItems?.first { $0.name == name }?.value }
        guard let id = value("id"), let waiting = shortcuts.removeValue(forKey: id) else { return }
        switch url.lastPathComponent {
        case "success": waiting.resume(returning: .done(value("result").map { "The Shortcut ran. It returned: \($0)" } ?? "The Shortcut ran."))
        case "cancel": waiting.resume(returning: .failed("The Shortcut was cancelled."))
        default: waiting.resume(returning: .failed("The Shortcut failed: \(value("errorMessage") ?? "no reason given")."))
        }
    }

    // MARK: Location

    private func location() async -> Result {
        if locations.authorizationStatus == .notDetermined {
            locations.requestWhenInUseAuthorization()
            for _ in 0..<300 where locations.authorizationStatus == .notDetermined { try? await Task.sleep(for: .milliseconds(100)) }
        }
        guard [.authorizedWhenInUse, .authorizedAlways].contains(locations.authorizationStatus) else {
            return .failed("Pocket isn't allowed to see where the phone is. The person can allow it in Settings › Pocket › Location.")
        }
        var found: CLLocation?
        do {
            for try await update in CLLocationUpdate.liveUpdates() {
                if let location = update.location, location.horizontalAccuracy <= 100 || found != nil {
                    found = location
                    break
                }
                found = update.location ?? found
            }
        } catch {
            return .failed("Couldn't get the phone's location.")
        }
        guard let found else { return .failed("Couldn't get the phone's location.") }
        let place = try? await CLGeocoder().reverseGeocodeLocation(found).first
        let address = [place?.name, place?.locality, place?.administrativeArea, place?.country].compactMap(\.self).joined(separator: ", ")
        return .done(String(format: "%.5f, %.5f (within %.0f m)", found.coordinate.latitude, found.coordinate.longitude, found.horizontalAccuracy)
            + (address.isEmpty ? "" : ". Near \(address)."))
    }

    // MARK: Contacts, calendar, clipboard

    private func contacts(matching query: String) async -> Result {
        guard !query.isEmpty else { return .failed("Say whose contact to look for.") }
        guard let people = await people(named: query) else {
            return .failed("Pocket isn't allowed to see contacts. The person can allow it in Settings › Pocket › Contacts.")
        }
        guard !people.isEmpty else { return .done("No contact matches \(query).") }
        return .done(people.prefix(10).map { person in
            let name = CNContactFormatter.string(from: person, style: .fullName) ?? person.organizationName
            let numbers = person.phoneNumbers.map { "\(CNLabeledValue<CNPhoneNumber>.localizedString(forLabel: $0.label ?? "")): \($0.value.stringValue)" }
            let emails = person.emailAddresses.map { $0.value as String }
            return ([name] + numbers + emails).joined(separator: " · ")
        }.joined(separator: "\n"))
    }

    private func addEvent(_ input: Value) async -> Result {
        let format = DateFormatter()
        format.locale = Locale(identifier: "en_US_POSIX")
        format.dateFormat = "yyyy-MM-dd HH:mm"
        guard let title = input["title"]?.string, let start = input["start"]?.string.flatMap(format.date(from:)) else {
            return .failed("Give a title and a start like 2026-12-18 15:00.")
        }
        let store = EKEventStore()
        guard (try? await store.requestWriteOnlyAccessToEvents()) == true else {
            return .failed("Pocket isn't allowed to add to the calendar. The person can allow it in Settings › Pocket › Calendars.")
        }
        let event = EKEvent(eventStore: store)
        event.title = title
        event.startDate = start
        event.endDate = input["end"]?.string.flatMap(format.date(from:)) ?? start.addingTimeInterval(3600)
        event.location = input["location"]?.string
        event.notes = input["notes"]?.string
        event.calendar = store.defaultCalendarForNewEvents
        do {
            try store.save(event, span: .thisEvent)
            return .done("Added \u{201C}\(title)\u{201D} on \(start.formatted(date: .abbreviated, time: .shortened)).")
        } catch {
            return .failed("Couldn't add the event: \(error.localizedDescription)")
        }
    }

    private func clipboard(_ text: String) -> Result {
        UIPasteboard.general.string = text
        return .done("Copied to the phone's clipboard.")
    }

    // MARK: Finding people

    private func people(named query: String) async -> [CNContact]? {
        let store = CNContactStore()
        guard (try? await store.requestAccess(for: .contacts)) == true else { return nil }
        let keys = [CNContactFormatter.descriptorForRequiredKeys(for: .fullName), CNContactPhoneNumbersKey as CNKeyDescriptor,
                    CNContactEmailAddressesKey as CNKeyDescriptor, CNContactOrganizationNameKey as CNKeyDescriptor]
        return try? store.unifiedContacts(matching: CNContact.predicateForContacts(matchingName: query), keysToFetch: keys)
    }

    /// A number as given, or the first mobile (else any) number of the contact with that name.
    private func number(for who: String) async -> (value: String, label: String)? {
        let trimmed = who.trimmingCharacters(in: .whitespaces)
        if trimmed.filter(\.isNumber).count >= 5, trimmed.allSatisfy({ $0.isNumber || "+-() ".contains($0) }) {
            return (trimmed, trimmed)
        }
        guard let person = await people(named: trimmed)?.first(where: { !$0.phoneNumbers.isEmpty }) else { return nil }
        let mobile = person.phoneNumbers.first { $0.label == CNLabelPhoneNumberMobile || $0.label == CNLabelPhoneNumberiPhone }
        let number = (mobile ?? person.phoneNumbers[0]).value.stringValue
        return (number, CNContactFormatter.string(from: person, style: .fullName) ?? trimmed)
    }

    private func emailAddress(for who: String) async -> String? {
        await people(named: who)?.lazy.compactMap { $0.emailAddresses.first?.value as String? }.first
    }

    private static func topController() -> UIViewController? {
        let scene = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
            .first { $0.activationState == .foregroundActive }
        var top = scene?.keyWindow?.rootViewController
        while let shown = top?.presentedViewController { top = shown }
        return top
    }
}

extension PhoneActions: MFMessageComposeViewControllerDelegate, MFMailComposeViewControllerDelegate {
    nonisolated func messageComposeViewController(_ controller: MFMessageComposeViewController, didFinishWith result: MessageComposeResult) {
        let outcome: Result = switch result {
        case .sent: .done("The person sent the text.")
        case .cancelled: .failed("The person closed the text without sending it.")
        default: .failed("The text didn't send.")
        }
        MainActor.assumeIsolated { finishComposing(controller, outcome) }
    }

    nonisolated func mailComposeController(_ controller: MFMailComposeViewController, didFinishWith result: MFMailComposeResult, error: Error?) {
        let outcome: Result = switch result {
        case .sent: .done("The person sent the email.")
        case .saved: .done("The person saved the email as a draft without sending it.")
        case .cancelled: .failed("The person closed the email without sending it.")
        default: .failed("The email didn't send: \(error?.localizedDescription ?? "no reason given").")
        }
        MainActor.assumeIsolated { finishComposing(controller, outcome) }
    }
}
