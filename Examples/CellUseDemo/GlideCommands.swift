import Foundation
import CoreFoundation
import CellUse

// An exact local-only command; never turn this marker into keyboard input.
enum ScreenshotCommand {
    static let token = "[[skydive:screenshot]]"

    static func requested(_ command: [String:Any]) -> Bool {
        command["type"] as? String == "computer.text" &&
        command["text"] as? String == token &&
        Set(command.keys).isSubset(of:["type","text","modifiers"]) &&
        (command["modifiers"] == nil || (command["modifiers"] as? [Any])?.isEmpty == true)
    }
}

// Local-only device level requests. Exact tokens cannot be typed into apps.
struct PhoneLevelCommand: Equatable {
    enum Target: String, Hashable { case brightness, volume }
    enum Change: Equatable { case up, down, set(Int) }
    enum Direction: Equatable { case up, down }
    let target: Target
    let change: Change

    static func parse(_ body: [String:Any]) -> Self? {
        guard body["type"] as? String == "computer.text",
              Set(body.keys).isSubset(of:["type","text","modifiers"]),
              body["modifiers"] == nil || (body["modifiers"] as? [Any])?.isEmpty == true,
              let text = body["text"] as? String,
              text.hasPrefix("[[skydive:"), text.hasSuffix("]]"), text.utf8.count <= 35 else { return nil }
        let parts = text.dropFirst(10).dropLast(2).split(separator:":",omittingEmptySubsequences:false)
        guard parts.count == 2, let target = Target(rawValue:String(parts[0])) else { return nil }
        let argument = String(parts[1])
        let change: Change
        switch argument {
        case "up": change = .up
        case "down": change = .down
        default:
            guard let percentage = Int(argument), (0...100).contains(percentage),
                  String(percentage) == argument else { return nil }
            change = .set(percentage)
        }
        return Self(target:target,change:change)
    }

    func brightnessValue(current: Double) -> Double {
        switch change {
        case .up: min(1,current+0.1)
        case .down: max(0,current-0.1)
        case let .set(percentage): Double(percentage)/100
        }
    }

    // Hardware volume buttons have discrete steps. Avoid overshooting the
    // nearest usual 1/16 level; zero and maximum must actually be reached.
    func volumeDirection(current: Double) -> Direction? {
        switch change {
        case .up: return current < 0.999 ? Direction.up : nil
        case .down: return current > 0.001 ? Direction.down : nil
        case let .set(percentage):
            let requested = Double(percentage)/100
            let tolerance = percentage == 0 || percentage == 100 ? 0.001 : 0.032
            guard abs(requested-current) > tolerance else { return nil }
            return requested > current ? .up : .down
        }
    }
}

struct GlideCursor {
    let width: Int
    let height: Int
    var x: Double?
    var y: Double?
    private(set) var dragStart: CGPoint?

    var isVerticalDrag: Bool {
        guard let start = dragStart, let x, let y else { return false }
        return abs(y - start.y) > abs(x - start.x)
    }

    // The listening surface has no remote tap targets. Only a navigation
    // request may leave it. Screenshots and level changes never type or tap UI.
    static func permitsCommand(_ command: [String:Any], outsideApp: Bool) -> Bool {
        if outsideApp || requestsHome(command) || ScreenshotCommand.requested(command) || PhoneLevelCommand.parse(command) != nil { return true }
        switch command["type"] as? String {
        case "computer.inspect", "computer.wait", "computer.sleep": return true
        default: return false
        }
    }

    static func requestsHome(_ command: [String:Any]) -> Bool {
        guard command["modifiers"] == nil || (command["modifiers"] as? [Any])?.isEmpty == true else { return false }
        switch command["type"] as? String {
        case "computer.press": return (command["key"] as? String)?.lowercased() == "home"
        case "computer.hotkey":
            let keys = command["keys"] as? [String]
            guard keys == nil || keys?.count == 1 else { return false }
            let name = (command["name"] as? String ?? keys?.first ?? "").lowercased()
            return name == "home" || name == "show_desktop"
        default: return false
        }
    }

    // A desktop drag can span several server messages, including a long hold
    // without movement. Keep a physical contact down across those messages.
    mutating func contact(_ command: [String:Any]) throws -> [PhoneInputEvent]? {
        let kind = command["type"] as? String
        let invalid = GlideError("Invalid touch sequence.")
        func point(_ x: Double?, _ y: Double?) throws -> CGPoint {
            guard let x, let y, (0...1).contains(x/Double(width)),
                  (0.055...0.95).contains(y/Double(height)) else { throw invalid }
            return CGPoint(x:x/Double(width),y:y/Double(height))
        }
        if dragStart == nil {
            if kind == "computer.release" { throw invalid }
            guard kind == "computer.drag" || kind == "computer.hold",
                  command["to"] == nil, command["x"] == nil, command["y"] == nil else { return nil }
            _ = try decode(command)
            let p = try point(x,y)
            return [.touch(x:p.x,y:p.y,phase:.began)]
        }
        switch kind {
        case "computer.move":
            let a = try point(x,y)
            _ = try decode(command)
            let b = try point(x,y)
            let count = min(12,max(1,Int(ceil(hypot(b.x-a.x,b.y-a.y)*22))))
            let slowFinish = isVerticalDrag
            return (1...count).map { i in
                let t = Double(i)/Double(count)
                let f = slowFinish ? t * (2 - t) : t
                return .touch(x:a.x+(b.x-a.x)*f,y:a.y+(b.y-a.y)*f,phase:.moved)
            }
        case "computer.release":
            let p = try point(x,y)
            dragStart = nil
            return [.touch(x:p.x,y:p.y,phase:.ended)]
        case "computer.wait","computer.sleep","computer.inspect": return nil
        default: throw invalid
        }
    }

    private func swipe(_ from: CGPoint, _ to: CGPoint) throws -> PhoneAction {
        let action = PhoneAction.swipe(fromX:from.x/Double(width),fromY:from.y/Double(height),
            toX:to.x/Double(width),toY:to.y/Double(height),duration:0.35)
        guard action.inputValidationError == nil,
              min(from.y,to.y) >= Double(height)*0.055, max(from.y,to.y) <= Double(height)*0.95 else {
            throw GlideError("Swipe outside app area.")
        }
        return action
    }

    // The 24-unit vertical-only scroll is reserved for a single full-screen
    // video page. Ordinary list magnitudes 2/8/20 retain their original
    // controlled gestures. No app-state guess or automatic repeat is needed.
    static func isVideoPageScroll(_ command: [String:Any]) -> Bool {
        guard command["type"] as? String == "computer.scroll",
              command["modifiers"] == nil || (command["modifiers"] as? [String])?.isEmpty == true else { return false }
        let dx = (command["dx"] ?? command["delta_x"]) as? Double ?? 0
        let dy = (command["dy"] ?? command["delta_y"] ?? command["y"]) as? Double ?? 0
        return dx == 0 && abs(dy) == 24
    }

    mutating func decode(_ command: [String:Any]) throws -> PhoneAction? {
        let invalid = GlideError("Unsupported control request")
        func axis(_ value: Any?, _ previous: Double?, _ limit: Int) throws -> Double? {
            guard let value else { return previous }
            let axis = value as? [String:Any]
            var n = value as? Double ?? axis?["absolute"] as? Double
            if let delta = axis?["relative"] as? Double, let previous { n = previous + delta }
            guard let n, n.isFinite, n >= 0, n < Double(limit) else { throw invalid }
            return n
        }
        // Only the two semantic focused-text edits are allowed. Do not expose
        // arbitrary shortcuts or newline/Return (which may submit a message).
        let kind = command["type"] as? String
        let mods: [String]
        if let raw = command["modifiers"] {
            guard let values = raw as? [String] else { throw invalid }
            mods = values.map { $0.lowercased() }
        } else { mods = [] }
        let commandAliases: Set<String> = ["cmd", "command", "meta"]
        let key = (command["key"] as? String)?.lowercased()
        let keys = (command["keys"] as? [String])?.map { $0.lowercased() }
        let name = (command["name"] as? String)?.lowercased()
        guard command["keys"] == nil || keys != nil, command["name"] == nil || name != nil else { throw invalid }
        if kind == "computer.hotkey", mods.isEmpty,
           (keys == nil && ["select_all", "cmd+a", "command+a"].contains(name ?? "") ||
            name == nil && keys?.count == 2 && commandAliases.contains(keys?[0] ?? "") && keys?[1] == "a") {
            guard command["count"] == nil, command["character"] == nil else { throw invalid }
            return .selectAllText
        }
        if kind == "computer.press", key == "a", mods.count == 1, commandAliases.contains(mods[0]) {
            guard command["count"] == nil, command["character"] == nil else { throw invalid }
            return .selectAllText
        }
        guard mods.isEmpty else { throw invalid }
        if kind == "computer.press", ["backspace","delete"].contains(key ?? "") {
            guard command["character"] == nil, command["keys"] == nil else { throw invalid }
            let count: Int
            if let raw = command["count"] {
                guard let n = raw as? Int, let number = raw as? NSNumber,
                      CFGetTypeID(number) != CFBooleanGetTypeID() else { throw invalid }
                count = n
            } else { count = 1 }
            let action = PhoneAction.eraseText(count:count)
            guard action.inputValidationError == nil else { throw invalid }
            return action
        }
        switch kind {
        case "computer.move","computer.click":
            let a = try axis(command["x"],x,width)
            let b = try axis(command["y"],y,height)
            x = a; y = b
            if command["type"] as? String == "computer.move" { return nil }
            guard let a, let b, (command["button"] as? String ?? "left") == "left",
                  ((command["count"] ?? command["clicks"]) as? Int ?? 1) == 1,
                  (0.055...0.95).contains(b/Double(height)) else { throw invalid }
            return .tap(x:a/Double(width),y:b/Double(height))
        case "computer.drag","computer.hold":
            let button = (command["button"] ?? command["key"]) as? String
            guard button == "left" || (button == nil && command["type"] as? String == "computer.drag") else { throw invalid }
            let from = command["from"] as? [String:Any]
            guard let a = try axis(from?["x"],x,width), let b = try axis(from?["y"],y,height) else { throw invalid }
            let start = CGPoint(x:a,y:b)
            let end = command["to"] as? [String:Any] ?? command
            if end["x"] == nil && end["y"] == nil {
                dragStart = start; x = a; y = b
                return nil
            }
            dragStart = nil
            guard let c = try axis(end["x"],a,width), let d = try axis(end["y"],b,height) else { throw invalid }
            let action = try swipe(start,CGPoint(x:c,y:d))
            x = c; y = d
            return action
        case "computer.scroll":
            let dx = (command["dx"] ?? command["delta_x"]) as? Double ?? 0
            let vertical = (command["dy"] ?? command["delta_y"] ?? command["y"]) as? Double ?? 0
            guard dx.isFinite, vertical.isFinite else { throw invalid }
            if abs(dx) > abs(vertical) {
                let start = dx < 0 ? 0.8 : 0.2
                return .swipe(fromX:start,fromY:0.5,toX:1-start,toY:0.5,duration:0.35)
            }
            let dy = vertical
            // One bounded gesture per fresh screen. The list's content
            // displacement can differ from finger travel on iOS.
            guard dy != 0 else { throw invalid }
            if Self.isVideoPageScroll(command) {
                // Keep away from the status area, home indicator and Reels'
                // right-hand action buttons. Travel 72% of the display.
                let start = dy < 0 ? 0.86 : 0.14
                let end = dy < 0 ? 0.14 : 0.86
                return .swipe(fromX:0.46,fromY:start,toX:0.46,toY:end,duration:0.24)
            }
            let distance: Double
            switch abs(dy) {
            case ...3: distance = 0.08
            case ...12: distance = 0.25
            default: distance = 0.64
            }
            let start = 0.5 + (dy < 0 ? distance : -distance) / 2
            return .swipe(fromX:0.5,fromY:start,toX:0.5,toY:1-start,duration:distance < 0.4 ? 0.23 : 0.30)
        case "computer.hotkey":
            guard command["name"] as? String == "spotlight" else { throw invalid }
            // Spotlight gesture on the Home Screen.
            return .swipe(fromX:0.5,fromY:0.3,toX:0.5,toY:0.77,duration:0.3)
        case "computer.press":
            guard let value = command["character"] as? String, value.count == 1,
                  PhoneAction.typeText(value).inputValidationError == nil else { throw invalid }
            return .typeText(value)
        case "computer.text":
            guard !QuickLaunch.reserved(command) else { throw invalid }
            let action = PhoneAction.typeText(command["text"] as? String ?? "")
            guard action.inputValidationError == nil else { throw invalid }
            return action
        case "computer.release":
            defer { dragStart = nil }
            guard let start = dragStart, let x, let y else { return nil }
            return try swipe(start,CGPoint(x:x,y:y))
        default: throw invalid
        }
    }
}

// Keep the session alive while the target app changes orientation, the
// input service reattaches, or the display waits for a fresh frame.
enum GlideControlState: Equatable {
    case disconnected, paused, ready

    static func evaluate(sameDevice: Bool, channelOpen: Bool, background: Bool,
                         inputReady: Bool, freshFrame: Bool) -> Self {
        guard sameDevice, channelOpen else { return .disconnected }
        return background && inputReady && freshFrame ? .ready : .paused
    }
}

// A screenshot can still be in flight when a swipe ends. Require the prior
// capture to have arrived after lift, and allow the page animation to settle.
// Reject commands already queued against the old view, even in the same batch.
struct NavigationFeedback {
    private(set) var pending: Date?
    private var publishedAt = -Double.infinity

    private(set) var vertical = false

    private(set) var tap = false
    private(set) var target: CGPoint?

    mutating func began(at lift: Date, vertical: Bool = false, tap: Bool = false, target: CGPoint? = nil, videoPage: Bool = false) {
        self.target = target
        self.tap = tap
        pending = lift
        self.vertical = vertical && !videoPage
    }

    func canSample(previous: Date, frame: Date) -> Bool {
        guard let pending else { return true }
        if vertical || (tap && target != nil) {
            return frame > previous && frame.timeIntervalSince(pending) >= 0.12
        }
        return ready(previous:previous,frame:frame)
    }

    func ready(previous: Date, frame: Date, switchChanged: Bool = false) -> Bool {
        guard let pending else { return true }
        if tap, target != nil, switchChanged, frame > previous, frame.timeIntervalSince(pending) >= 0.12 { return true }
        let minimum = tap ? 0.12 : (vertical ? 0.24 : 0.35)
        return previous > pending && frame > previous && frame.timeIntervalSince(pending) >= minimum
    }

    mutating func published(at time: Double) {
        guard pending != nil else { return }
        pending = nil
        vertical = false
        tap = false
        target = nil
        publishedAt = time
    }

    func accepts(arrival: Double, kind: String?) -> Bool {
        switch kind {
        case "computer.inspect", "computer.sleep", "computer.wait": return true
        default: return pending == nil && arrival >= publishedAt
        }
    }
}

// Local routing never forwards a supplied URL, shortcut name or arguments.
// Exact reserved tokens select only the app catalog; keep IDs aligned with Rust.
enum QuickLaunch: String, CaseIterable {
    // BEGIN GENERATED APP CATALOG
    case clock = "f1", spotify = "f2", maps = "f3", routine = "f4"
    case instagram = "instagram"
    case snapchat = "snapchat"
    case tiktok = "tiktok"
    case youtube = "youtube"
    case discord = "discord"
    case messages = "messages"
    case photos = "photos"
    case camera = "camera"
    case safari = "safari"
    case chrome = "chrome"
    case settings = "settings"
    case calculator = "calculator"
    case calendar = "calendar"
    case notes = "notes"
    case reminders = "reminders"
    case weather = "weather"
    case files = "files"
    case appstore = "appstore"
    case music = "music"
    case mail = "mail"
    case gmail = "gmail"
    case googlemaps = "googlemaps"
    case whatsapp = "whatsapp"
    case reddit = "reddit"
    case twitter = "twitter"
    case facebook = "facebook"
    case messenger = "messenger"
    case roblox = "roblox"
    case netflix = "netflix"
    case twitch = "twitch"
    case phone = "phone"
    case facetime = "facetime"
    case voicememos = "voicememos"
    case podcasts = "podcasts"
    case contacts = "contacts"
    case translate = "translate"
    case youtubemusic = "youtubemusic"

    var pairedTarget: UInt32? {
        switch self {
        case .clock: 1
        case .spotify: 2
        case .maps: 3
        case .instagram: 4
        case .snapchat: 5
        case .tiktok: 6
        case .youtube: 7
        case .discord: 8
        case .messages: 9
        case .photos: 10
        case .camera: 11
        case .safari: 12
        case .chrome: 13
        case .settings: 14
        case .calculator: 15
        case .calendar: 16
        case .notes: 17
        case .reminders: 18
        case .weather: 19
        case .files: 20
        case .appstore: 21
        case .music: 22
        case .mail: 23
        case .gmail: 24
        case .googlemaps: 25
        case .whatsapp: 26
        case .reddit: 27
        case .twitter: 28
        case .facebook: 29
        case .messenger: 30
        case .roblox: 31
        case .netflix: 32
        case .twitch: 33
        case .phone: 34
        case .facetime: 35
        case .voicememos: 36
        case .podcasts: 37
        case .contacts: 38
        case .translate: 39
        case .youtubemusic: 40
        case .routine: nil
        }
    }

    var launchToken: String? {
        switch self {
        case .clock: "[[skydive:clock]]"
        case .spotify: "[[skydive:spotify]]"
        case .maps: "[[skydive:maps]]"
        case .instagram: "[[skydive:instagram]]"
        case .snapchat: "[[skydive:snapchat]]"
        case .tiktok: "[[skydive:tiktok]]"
        case .youtube: "[[skydive:youtube]]"
        case .discord: "[[skydive:discord]]"
        case .messages: "[[skydive:messages]]"
        case .photos: "[[skydive:photos]]"
        case .camera: "[[skydive:camera]]"
        case .safari: "[[skydive:safari]]"
        case .chrome: "[[skydive:chrome]]"
        case .settings: "[[skydive:settings]]"
        case .calculator: "[[skydive:calculator]]"
        case .calendar: "[[skydive:calendar]]"
        case .notes: "[[skydive:notes]]"
        case .reminders: "[[skydive:reminders]]"
        case .weather: "[[skydive:weather]]"
        case .files: "[[skydive:files]]"
        case .appstore: "[[skydive:appstore]]"
        case .music: "[[skydive:music]]"
        case .mail: "[[skydive:mail]]"
        case .gmail: "[[skydive:gmail]]"
        case .googlemaps: "[[skydive:googlemaps]]"
        case .whatsapp: "[[skydive:whatsapp]]"
        case .reddit: "[[skydive:reddit]]"
        case .twitter: "[[skydive:twitter]]"
        case .facebook: "[[skydive:facebook]]"
        case .messenger: "[[skydive:messenger]]"
        case .roblox: "[[skydive:roblox]]"
        case .netflix: "[[skydive:netflix]]"
        case .twitch: "[[skydive:twitch]]"
        case .phone: "[[skydive:phone]]"
        case .facetime: "[[skydive:facetime]]"
        case .voicememos: "[[skydive:voicememos]]"
        case .podcasts: "[[skydive:podcasts]]"
        case .contacts: "[[skydive:contacts]]"
        case .translate: "[[skydive:translate]]"
        case .youtubemusic: "[[skydive:youtubemusic]]"
        case .routine: nil
        }
    }

    var displayName: String {
        switch self {
        case .clock: "Clock"
        case .spotify: "Spotify"
        case .maps: "Apple Maps / Maps"
        case .instagram: "Instagram"
        case .snapchat: "Snapchat"
        case .tiktok: "TikTok"
        case .youtube: "YouTube"
        case .discord: "Discord"
        case .messages: "Messages / iMessage"
        case .photos: "Photos"
        case .camera: "Camera"
        case .safari: "Safari"
        case .chrome: "Google Chrome"
        case .settings: "Settings"
        case .calculator: "Calculator"
        case .calendar: "Apple Calendar"
        case .notes: "Apple Notes"
        case .reminders: "Reminders"
        case .weather: "Apple Weather"
        case .files: "Files"
        case .appstore: "App Store"
        case .music: "Apple Music"
        case .mail: "Apple Mail"
        case .gmail: "Gmail"
        case .googlemaps: "Google Maps"
        case .whatsapp: "WhatsApp"
        case .reddit: "Reddit"
        case .twitter: "X / Twitter"
        case .facebook: "Facebook"
        case .messenger: "Facebook Messenger"
        case .roblox: "Roblox"
        case .netflix: "Netflix"
        case .twitch: "Twitch"
        case .phone: "Phone"
        case .facetime: "FaceTime"
        case .voicememos: "Voice Memos"
        case .podcasts: "Apple Podcasts"
        case .contacts: "Contacts"
        case .translate: "Apple Translate"
        case .youtubemusic: "YouTube Music"
        case .routine: "Alarm shortcut"
        }
    }
    // END GENERATED APP CATALOG

    static var directApps: [Self] { allCases.filter { $0.pairedTarget != nil } }
    static var promptCatalog: String {
        directApps.compactMap { app in
            app.launchToken.map { "\(app.displayName): \($0)" }
        }.joined(separator: "; ")
    }
    static let routineURL = URL(string:"shortcuts://run-shortcut?name=Skydive%20Alarms")!

    static func reserved(_ command: [String:Any]) -> Bool {
        command["type"] as? String == "computer.text" &&
            (command["text"] as? String)?.lowercased().hasPrefix("[[skydive:") == true
    }

    static func parse(_ command: [String:Any]) -> Self? {
        if reserved(command) {
            guard command["modifiers"] == nil || (command["modifiers"] as? [Any])?.isEmpty == true else { return nil }
            guard command["key"] == nil, command["keys"] == nil,
                  command["character"] == nil, command["count"] == nil,
                  let token = command["text"] as? String, token.utf8.count <= 64 else { return nil }
            return directApps.first { $0.launchToken == token }
        }
        guard command["type"] as? String == "computer.press",
              command["modifiers"] == nil || (command["modifiers"] as? [Any])?.isEmpty == true,
              command["character"] == nil, command["keys"] == nil,
              (command["count"] as? Int ?? 1) == 1,
              let key = command["key"] as? String else { return nil }
        // Preserve the original four function keys. Other apps require exact tokens.
        switch key.lowercased() {
        case "f1": return .clock
        case "f2": return .spotify
        case "f3": return .maps
        case "f4": return .routine
        default: return nil
        }
    }

    func permitted(disabled: Bool, routineEnabled: Bool, outside: Bool, attempted: Set<Self>) -> Bool {
        guard !disabled, !attempted.contains(self) else { return false }
        return self != .routine || (routineEnabled && !outside)
    }
}
