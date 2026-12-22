import Foundation
import CellUse

/// Fast path for exact local commands. Complex requests use a separate bounded planner.
enum FreeCommand: Equatable {
    case launch(QuickLaunch)
    case home, screenshot, stop, help
    case scroll(Double)
    case level(PhoneLevelCommand)
    case edit(PhoneAction)

    private static func normalized(_ value: String) -> String {
        value.lowercased().trimmingCharacters(in:.whitespacesAndNewlines)
            .trimmingCharacters(in:CharacterSet(charactersIn:".!?"))
            .split(whereSeparator: \.isWhitespace).joined(separator:" ")
    }

    static func parse(_ transcript: String) -> Self? {
        // Accept standalone commands during an explicitly started session.
        // The old wake phrase remains optional; never match substrings.
        let cleaned = transcript.trimmingCharacters(in:.whitespacesAndNewlines)
        let lower = cleaned.lowercased()
        let prefixes = ["hey skydive ", "hey skydive,", "hey sky dive ", "hey sky dive,",
                        "skydive ", "skydive,", "sky dive ", "sky dive,"]
        let prefixCount = prefixes.first(where: { lower.hasPrefix($0) })?.count ?? 0
        let body = String(cleaned.dropFirst(prefixCount))
            .trimmingCharacters(in:CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn:",")))
        let phrase = normalized(body)
        switch phrase {
        case "stop", "stop session", "stop listening": return .stop
        case "help", "commands": return .help
        case "home", "go home", "home screen", "go to home screen", "go to the home screen": return .home
        case "screenshot", "take a screenshot", "take screenshot": return .screenshot
        case "scroll down", "scroll", "swipe up", "scroll a little": return .scroll(-20)
        case "scroll up", "swipe down": return .scroll(20)
        case "next video", "next reel", "next tiktok", "scroll to the next video", "scroll to next video", "scroll to the next tiktok", "scroll to next tiktok", "go to the next video": return .scroll(-24)
        case "previous video", "previous reel", "previous tiktok": return .scroll(24)
        case "scroll left", "swipe right": return .edit(.swipe(fromX:0.2,fromY:0.5,toX:0.8,toY:0.5,duration:0.35))
        case "scroll right", "swipe left": return .edit(.swipe(fromX:0.8,fromY:0.5,toX:0.2,toY:0.5,duration:0.35))
        case "select all", "select all text": return .edit(.selectAllText)
        case "backspace", "delete character": return .edit(.eraseText(count:1))
        default: break
        }
        if let prefix = ["open up ", "open ", "launch "].first(where: { phrase.hasPrefix($0) }) {
            let name = String(phrase.dropFirst(prefix.count))
            if name == "google" { return .launch(.safari) }
            for app in QuickLaunch.directApps {
                var aliases = app.displayName.lowercased().components(separatedBy:" / ")
                aliases += aliases.compactMap { alias in
                    alias.hasPrefix("apple ") ? String(alias.dropFirst(6)) : nil
                }
                if app == .chrome { aliases.append("chrome") }
                if app == .messenger { aliases.append("messenger") }
                if app == .tiktok { aliases.append("tik tok") }
                if app == .youtube { aliases.append("you tube") }
                if app == .whatsapp { aliases.append("whats app") }
                if aliases.contains(name) { return .launch(app) }
            }
            return nil
        }
        for target in [PhoneLevelCommand.Target.brightness,.volume] {
            let name = target.rawValue
            if ["\(name) up","turn up \(name)","turn \(name) up","increase \(name)"].contains(phrase) {
                return .level(.init(target:target,change:.up))
            }
            if ["\(name) down","turn down \(name)","turn \(name) down","decrease \(name)"].contains(phrase) {
                return .level(.init(target:target,change:.down))
            }
            let prefixes = ["set \(name) to ", "set \(name) ", "\(name) to "]
            if let prefix = prefixes.first(where: { phrase.hasPrefix($0) }) {
                var argument = String(phrase.dropFirst(prefix.count))
                if argument.hasSuffix(" percent") { argument = String(argument.dropLast(8)) }
                else if argument.hasSuffix("%") { argument = String(argument.dropLast()) }
                argument = argument.trimmingCharacters(in:.whitespaces)
                if let number = Int(argument), (0...100).contains(number) {
                    return .level(.init(target:target,change:.set(number)))
                }
                let numbers = ["zero":0,"ten":10,"twenty":20,"thirty":30,"forty":40,"fifty":50,
                               "sixty":60,"seventy":70,"eighty":80,"ninety":90,"one hundred":100]
                if let number = numbers[argument] { return .level(.init(target:target,change:.set(number))) }
            }
        }
        if phrase.hasPrefix("type ") {
            let action = PhoneAction.typeText(String(body.dropFirst(5)))
            if action.inputValidationError == nil { return .edit(action) }
        }
        if phrase.hasPrefix("backspace "), let count = Int(phrase.dropFirst(10)),
           (1...32).contains(count) { return .edit(.eraseText(count:count)) }
        return nil
    }
}


/// Close a complete command sooner than dictated text. Do not execute interim
/// recognition; this only ends audio input so the local recognizer can finalize.
enum FreeCommandEndpoint {
    static func canRecover(_ partial: String) -> Bool {
        if let command = FreeCommand.parse(partial) {
            // Never recover arbitrary dictated edits from a nonfinal result.
            if case .edit = command { return false }
            return true
        }
        if case .search? = LocalVoiceRequest.parse(partial) { return true }
        return false
    }
    static func shouldFinish(_ partial: String, stableFor: Double, quietFor: Double) -> Bool {
        guard !partial.isEmpty else { return false }
        guard let command = FreeCommand.parse(partial) else {
            // Still reset an unsupported utterance after silence.
            return stableFor >= 0.45 && quietFor >= 0.45
        }
        switch command {
        case .edit:
            // Never cut a draft text command or focused edit prematurely.
            return stableFor >= 0.48 && quietFor >= 0.48
        default:
            // Fixed navigation commands can use a shorter silence threshold.
            // A stable phrase amid speaker noise also gets finalized, never
            // dispatched as a partial result.
            return stableFor >= 0.24 && quietFor >= 0.24 ||
                   stableFor >= 0.65 && quietFor >= 0.08
        }
    }
}
