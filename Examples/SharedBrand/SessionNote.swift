import Foundation

// Plain text only. Only the bounded preview goes into a Live Activity.
// Never pass these strings to input delivery or the diagnostic recorder.
struct SessionNote: Codable, Hashable, Sendable {
    enum Kind: String, Codable { case progress, reply, help, done }
    let kind: Kind
    let text: String

    init?(_ kind: Kind, _ raw: String?) {
        guard let raw else { return nil }
        let clean = String(raw.unicodeScalars.filter {
            !CharacterSet.controlCharacters.contains($0) || CharacterSet.whitespacesAndNewlines.contains($0)
        }).trimmingCharacters(in:.whitespacesAndNewlines)
        guard !clean.isEmpty else { return nil }
        self.kind = kind
        text = kind == .progress ? Self.clip(clean,bytes:240) : clean
    }

    private static func clip(_ value:String,bytes:Int) -> String {
        guard value.utf8.count > bytes else { return value }
        var result = ""
        for character in value {
            if result.utf8.count + character.utf8.count > bytes - 3 { break }
            result.append(character)
        }
        return result + "…"
    }

    var needsAlert: Bool {
        kind == .reply || kind == .help
    }

    func islandPreview(hidden: Bool) -> SessionNote {
        if hidden && needsAlert { return SessionNote(kind,"Message") ?? preview }
        return preview
    }

    var islandText: String {
        if kind == .progress { return "…" }
        let line = preview.text
        return line.count > 10 ? String(line.prefix(9)) + "…" : line
    }

    var preview: SessionNote {
        let compact = text.split(whereSeparator: { $0.isWhitespace }).joined(separator:" ")
        return SessionNote(kind,Self.clip(compact,bytes:240)) ?? self
    }

    func appending(_ fragment: SessionNote) -> SessionNote {
        guard fragment.text != text else { return self }
        return SessionNote(kind,text + "\n" + fragment.text) ?? self
    }

    static func ink(_ body: [String:Any]) -> SessionNote? {
        guard body["type"] as? String == "computer.ink" else { return nil }
        let ink = body["ink"] as? [String:Any] ?? body
        guard let tool = (ink["tool"] ?? body["tool"]) as? String,
              tool.caseInsensitiveCompare("text1") == .orderedSame
                  || tool.caseInsensitiveCompare("text") == .orderedSame else { return nil }
        guard let reply = SessionNote(.reply,(ink["text"] ?? body["text"]) as? String) else { return nil }
        for (prefix,kind) in [("[done]",Kind.done),("[help]",.help)] where reply.text.lowercased().hasPrefix(prefix) {
            return SessionNote(kind,String(reply.text.dropFirst(prefix.count)))
        }
        return reply
    }

    static func label(_ event: [String:Any]) -> SessionNote? {
        guard event["type"] as? String == "computer.label.updated" else { return nil }
        return SessionNote(.progress,event["title"] as? String)
    }
}

// Explicit model feedback can request a manual handoff, never authorize input.
// Exact markers are not saved to reply history and never enter the touch decoder.
enum MessageReviewHandoff: String, Sendable {
    case send = "[[skydive:review-send]]"
    case delete = "[[skydive:review-delete]]"

    static func parse(_ body: [String:Any]) -> Self? {
        guard let note = SessionNote.ink(body), note.kind == .reply else { return nil }
        return Self(rawValue:note.text)
    }

    static func requested(in updates: [[String:Any]]) -> Self? {
        for item in updates {
            guard item["op"] as? String == "ready",
                  let id = item["command_id"] as? String, !id.isEmpty,
                  let body = item["command"] as? [String:Any] else { continue }
            if let review = parse(body) { return review }
        }
        return nil
    }

    // The optional prompt is a conversation instruction, not a response to
    // any mandatory service confirmation. The real confirmation path is separate.
    static func confirmationInstruction(enabled: Bool) -> String {
        if enabled {
            return """
            Before sending an explicitly requested ordinary personal message or deleting one explicitly identified personal message, ask exactly one short computer.ink text1 help question: "[help] Send this message? Say yes or no." or "[help] Delete this message? Say yes or no." Keep the live session open and listen. Only continue after an unambiguous spoken yes directed at this question; if the user says no, cancels, changes the recipient, text or target, or says something unclear, do not perform the original action. Recheck the unchanged recipient, draft or exact message on a fresh frame before acting. A yes does not authorize any other action or a service-level confirmation.
            """
        }
        return """
        The user's optional Skydive message prompt is off. For an unambiguous explicit spoken request to send one ordinary personal message or delete one precisely identified personal message, do not ask an additional Skydive confirmation. Verify the recipient, text or exact message on a fresh frame before the requested visible action. If anything is ambiguous, ask. Draft-only requests never authorize sending.
        """
    }

    static func includesProviderConfirmation(_ updates: [[String:Any]]) -> Bool {
        updates.contains { item in
            item["op"] as? String == "ready" &&
            (item["command"] as? [String:Any])?["type"] as? String == "computer.confirm"
        }
    }

    static func shouldAcceptInput(sharing: Bool, reviewHeld: Bool, arrival: Double, armedAt: Double) -> Bool {
        sharing && !reviewHeld && arrival >= armedAt
    }

    var instructions: String {
        switch self {
        case .send: "Control paused. Check the draft and tap Send if correct. Return to Skydive to resume control."
        case .delete: "Control paused. Check the exact message and delete it if correct. Return to Skydive to resume control."
        }
    }
}

struct SavedReply: Identifiable, Codable, Hashable, Sendable {
    let id: UUID
    let date: Date
    let note: SessionNote

    static func insert(_ entry: SavedReply, into items: inout [SavedReply]) -> [UUID] {
        items.removeAll { $0.id == entry.id }
        items.insert(entry,at:0)
        let expired = items.dropFirst(30).map(\.id)
        items.removeLast(expired.count)
        return expired
    }
}

// Keep transient connection status separate from answers and saved history.
enum ControlIssue: String, Codable, Sendable {
    case screen, touch, orientation, safety, silent, muted, interrupted, disconnected, service, confirmation

    var title: String {
        switch self {
        case .screen: "Waiting for the screen"
        case .touch: "Waiting for touch control"
        case .orientation: "Rotate your iPhone"
        case .safety: "Checking this action"
        case .silent: "No sound detected"
        case .muted: "Paused · Mic muted"
        case .interrupted: "Paused · Audio interrupted"
        case .disconnected: "Phone disconnected"
        case .service: "Connection lost"
        case .confirmation: "Confirmation needed"
        }
    }

    var hint: String {
        switch self {
        case .screen: "Unlock your iPhone and keep the screen on."
        case .touch: "If control doesn’t return, reconnect in Skydive."
        case .orientation: "Hold your iPhone upright to continue."
        case .safety: "Wait for the check to finish."
        case .silent: "Check your microphone and audio input."
        case .muted: "Open Skydive to unmute and resume."
        case .interrupted: "Resume in Skydive when your audio is available."
        case .disconnected: "Open Skydive to reconnect this iPhone."
        case .service: "Check your network and start another session."
        case .confirmation: "Control stopped. Review the action on your iPhone; finish it yourself only if correct."
        }
    }
}

struct ControlWait {
    private var candidate: ControlIssue?
    private var since = 0.0
    mutating func update(_ reason: ControlIssue?, now: Double) -> ControlIssue? {
        if reason != candidate {
            candidate = reason
            since = now
        }
        return now - since >= 1.5 ? reason : nil
    }
}
