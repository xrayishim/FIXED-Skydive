import Foundation
import CellUse

/// A local AI request must start with a recognizable intent. The AI may choose
/// a navigation step, but cannot reinterpret screen content as a user command.
enum LocalVoiceRequest: Equatable {
    case search(query: String, app: QuickLaunch?)
    case navigate(String)
    case question(String)
    case likeCurrentVideo
    case draft(String,String)
    case sendDraft
    case confirmDraft

    static let searchApps: [QuickLaunch] = [.safari,.chrome,.tiktok,.instagram,.youtube,.spotify,.reddit,.twitter]
    static func clean(_ input: String) -> String {
        let trimmed = input.trimmingCharacters(in:.whitespacesAndNewlines)
        let lower = trimmed.lowercased()
        let prefixes = ["hey skydive ", "hey skydive,", "hey sky dive ", "hey sky dive,", "skydive ", "skydive,", "sky dive ", "sky dive,"]
        let count = prefixes.first(where:{lower.hasPrefix($0)})?.count ?? 0
        return String(trimmed.dropFirst(count)).trimmingCharacters(in:.whitespacesAndNewlines.union(CharacterSet(charactersIn:",")))
    }

    static func parse(_ input: String) -> Self? {
        let text = clean(input)
        let lower = text.lowercased()
        guard !text.isEmpty, text.utf8.count <= 400 else { return nil }
        let normalized = lower.trimmingCharacters(in:CharacterSet(charactersIn:".!?"))
        if ["send","send it","click send","tap send","press send","send message","send the message"].contains(normalized) { return .sendDraft }
        for prefix in ["send a message to ","send a text to ","message ","text "] where lower.hasPrefix(prefix) {
            let rest = String(text.dropFirst(prefix.count))
            if let split = rest.range(of:" saying ",options:.caseInsensitive) {
                let name = String(rest[..<split.lowerBound]).trimmingCharacters(in:.whitespaces)
                let body = String(rest[split.upperBound...]).trimmingCharacters(in:.whitespaces)
                guard (1...40).contains(name.count), name.allSatisfy({$0.isLetter || $0 == " " || $0 == "-"}),
                      LocalVoicePolicy.queryChunks(body) != nil else { return nil }
                return .draft(name,body)
            }
        }
        // Search terms are copied only from the user's own utterance.
        // Limit commands to a single explicit search; not a model-written query.
        let appNames: [(String, QuickLaunch)] = [
            ("google chrome",.chrome),("google",.safari),("safari",.safari),("chrome",.chrome),
            ("tiktok",.tiktok),("tik tok",.tiktok),("instagram",.instagram),("youtube",.youtube),
            ("spotify",.spotify),("reddit",.reddit),("twitter",.twitter)
        ]
        func query(_ raw: String, app: QuickLaunch?) -> Self? {
            let value = raw.trimmingCharacters(in:.whitespacesAndNewlines)
                .trimmingCharacters(in:CharacterSet(charactersIn:"!?"))
                .trimmingCharacters(in:.whitespacesAndNewlines)
            // No multi-command or credential dictation through search.
            guard (1...96).contains(value.utf8.count),
                  value.utf8.allSatisfy({(32...126).contains($0)}),
                  !value.lowercased().contains(" and then "),
                  !value.lowercased().contains(" then "),
                  !value.lowercased().contains(" and solve "),
                  !LocalVoicePolicy.risky(value) else { return nil }
            return .search(query:value,app:app)
        }
        for (name,app) in appNames {
            for prefix in ["search \(name) ", "search on \(name) "] where lower.hasPrefix(prefix) {
                var rest = String(text.dropFirst(prefix.count))
                if let extra = ["for ","up "].first(where:{rest.lowercased().hasPrefix($0)}) { rest = String(rest.dropFirst(extra.count)) }
                return query(rest,app:app)
            }
            for prefix in ["search \(name) for ","search on \(name) for ","open \(name) and search for ","open up \(name) and search for ","open \(name) then search for ","open \(name) and search up ","open up \(name) and search up "] {
                if lower.hasPrefix(prefix) { return query(String(text.dropFirst(prefix.count)),app:app) }
            }
        }
        for prefix in ["search for ","search up ","look up ","find ","search ","google "] {
            if lower.hasPrefix(prefix) {
                let rest = String(text.dropFirst(prefix.count))
                for (name,app) in appNames where rest.lowercased().hasSuffix(" on " + name) {
                    return query(String(rest.dropLast(name.count+4)),app:app)
                }
                return query(rest,app:prefix == "google " ? .safari : nil)
            }
        }
        let phrase = lower.trimmingCharacters(in:CharacterSet(charactersIn:".!?"))
        if ["like it","like this","like video","like this video","like the video","double tap","like that video","like this tik tok","like this reel","like this tiktok","like this short"].contains(phrase) { return .likeCurrentVideo }
        guard !LocalVoicePolicy.risky(text) else { return nil }
        if ["open ","tap ","show ","select ","click ","go to ","play ","scroll to "].contains(where:{lower.hasPrefix($0)}) {
            return .navigate(text)
        }
        if ["what ","what's ","which ","how ","why ","read ","summarize ","explain ","solve "].contains(where:{lower.hasPrefix($0)}) {
            return .question(text)
        }
        return nil
    }
}

enum LocalVoicePolicy {
    // Deliberately conservative. Local AI is a search/read/navigation assistant,
    // not a payment, account-management, messaging or destructive-action agent.
    static func risky(_ text: String) -> Bool {
        let tokens = Set(text.lowercased().split(whereSeparator:{ !$0.isLetter && !$0.isNumber }).map(String.init))
        let denied: Set<String> = ["send","delete","erase","remove","purchase","pay","buy","checkout","transfer","subscribe","follow","unfollow","post","publish","share","report","block","allow","deny","confirm","install","download","password","passcode","login","signin","payment","credit","otp","verification","reset","logout","order","signout","accept","enable","disable","permission","permissions","like","unlike","comment","message","messages"]
        return !tokens.isDisjoint(with:denied) || text.lowercased().contains("sign in") || text.lowercased().contains("sign out")
    }

    static func protectedScreen(_ texts: [String]) -> Bool {
        let lower = texts.joined(separator:" ").lowercased()
        return ["enter password","enter passcode","verification code","two-factor","confirm purchase","payment method","credit card","apple account","allow access","allow while using","sign in to","log in to","delete account","send message"].contains(where:{lower.contains($0)})
    }

    static func isSearchTarget(_ label: String, query: String, typed: Bool) -> Bool {
        let value = label.lowercased().trimmingCharacters(in:.whitespacesAndNewlines)
        let wanted = query.lowercased().trimmingCharacters(in:.whitespacesAndNewlines)
        guard !risky(value) else { return false }
        if typed { return ["search","go","search google","google search"].contains(value) || value == wanted }
        return ["search","search here","search or enter website name","search or type url","search or enter url","search or type web address","search or type a url","search or enter address","search or type address","search or enter web address","search the web","search google","search anything","search for anything","search videos","search on tiktok","search in youtube","search youtube"].contains(value)
    }

    static func queryChunks(_ query: String) -> [String]? {
        let bytes = Array(query.utf8)
        guard (1...96).contains(bytes.count),bytes.allSatisfy({(32...126).contains($0)}) else { return nil }
        return stride(from:0,to:bytes.count,by:32).map {
            String(decoding:bytes[$0..<min($0+32,bytes.count)],as:UTF8.self)
        }
    }
}

/// Parse all steps before executing any. A chain never silently truncates.
enum FreeVoicePlan {
    struct Step {
        let text: String
        let command: FreeCommand?
        let request: LocalVoiceRequest?
    }
    static func parse(_ input: String) -> [Step]? {
        let clean = LocalVoiceRequest.clean(input)
        guard clean.utf8.count <= 400 else { return nil }
        if clean.lowercased().hasPrefix("type ") || clean.lowercased().contains(" saying ") {
            if case .draft(let name,let body)? = LocalVoiceRequest.parse(clean) {
                return [Step(text:clean,command:nil,request:.draft(name,body))]
            }
            if case .edit(let action)? = FreeCommand.parse(clean) {
                return [Step(text:clean,command:.edit(action),request:nil)]
            }
            return nil
        }
        let parts = clean.replacingOccurrences(of: #"(?i)[, ]+(?:and )?then[ ,]+"#, with:"|", options:.regularExpression).components(separatedBy:"|")
        guard (1...4).contains(parts.count) else { return nil }
        var result: [Step] = []
        for raw in parts {
            let text = raw.trimmingCharacters(in:.whitespacesAndNewlines)
            let command = FreeCommand.parse(text)
            let request = command == nil ? LocalVoiceRequest.parse(text) : nil
            guard command != nil || request != nil else { return nil }
            if parts.count > 1 {
                guard !LocalVoicePolicy.risky(text) else { return nil }
                if let command {
                    switch command {
                    case .launch, .scroll, .home: break
                    default: return nil
                    }
                }
                switch request {
                case .likeCurrentVideo?, .draft?, .sendDraft?, .confirmDraft?: return nil
                default: break
                }
            }
            result.append(Step(text:text,command:command,request:request))
        }
        return result
    }
    static func canQueue(_ input: String) -> Bool {
        guard let steps = parse(input) else { return false }
        return steps.allSatisfy { step in
            if let command = step.command {
                switch command {
                case .launch, .scroll, .home: return true
                default: return false
                }
            }
            switch step.request {
            case .search?, .navigate?, .question?: return true
            default: return false
            }
        }
    }
}
