import Foundation
import CellUse

/// An explicit, finite local command language. Speech/cloud responses aren't
/// interpreted as code, URLs, keyboard shortcuts or autonomous action plans.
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
        // Require the app's name each time so a conversation or a video is
        // less likely to trigger a command while the microphone is active.
        let cleaned = transcript.trimmingCharacters(in:.whitespacesAndNewlines)
        let lower = cleaned.lowercased()
        let prefixes = ["skydive ", "skydive,", "sky dive ", "sky dive,"]
        guard let prefix = prefixes.first(where: { lower.hasPrefix($0) }) else { return nil }
        let prefixCount = prefix.count
        let body = String(cleaned.dropFirst(prefixCount))
            .trimmingCharacters(in:CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn:",")))
        let phrase = normalized(body)
        switch phrase {
        case "stop", "stop session", "stop listening": return .stop
        case "help", "commands": return .help
        case "home", "go home", "home screen", "go to home screen": return .home
        case "screenshot", "take a screenshot", "take screenshot": return .screenshot
        case "scroll down", "swipe up": return .scroll(-20)
        case "scroll up", "swipe down": return .scroll(20)
        case "next video", "next reel", "next tiktok": return .scroll(-24)
        case "previous video", "previous reel", "previous tiktok": return .scroll(24)
        case "scroll left", "swipe right": return .edit(.swipe(fromX:0.2,fromY:0.5,toX:0.8,toY:0.5,duration:0.35))
        case "scroll right", "swipe left": return .edit(.swipe(fromX:0.8,fromY:0.5,toX:0.2,toY:0.5,duration:0.35))
        case "select all", "select all text": return .edit(.selectAllText)
        case "backspace", "delete character": return .edit(.eraseText(count:1))
        default: break
        }
        if phrase.hasPrefix("open ") || phrase.hasPrefix("launch ") {
            let name = String(phrase.dropFirst(phrase.hasPrefix("open ") ? 5 : 7))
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
            if ["\(name) up","turn up \(name)","increase \(name)"].contains(phrase) {
                return .level(.init(target:target,change:.up))
            }
            if ["\(name) down","turn down \(name)","decrease \(name)"].contains(phrase) {
                return .level(.init(target:target,change:.down))
            }
            let prefix = "set \(name) to "
            if phrase.hasPrefix(prefix) {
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
