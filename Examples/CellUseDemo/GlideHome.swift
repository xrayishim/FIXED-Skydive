import SwiftUI
import SafariServices
import UniformTypeIdentifiers

private struct ApprovalPage: Identifiable {
    let url: URL
    let id = UUID()
}

private struct ApprovalBrowser: UIViewControllerRepresentable {
    let url: URL
    func makeUIViewController(context: Context) -> SFSafariViewController {
        SFSafariViewController(url:url)
    }
    func updateUIViewController(_ controller:SFSafariViewController,context:Context) {}
}

struct GlideHome: View {
    @State private var model = ProbeModel()
    @State private var account = GlideAccount()
    @State private var live = GlideLive()
    @State private var free = FreeVoiceSession()
    @AppStorage("skydive.freeMode") private var freeMode = false
    @State private var freeConsent = false
    @AppStorage("skydive.freeConsent.localAI.v1") private var freeConsentGiven = false
    private var sessionActive: Bool { live.active || free.active }
    private var listening: Bool { live.streaming || free.active }
    @AppStorage("glide.connectedOnce") private var returning = false
    @State private var reconnect: Task<Void,Never>?
    private var canStart: Bool { returning || model.phoneReady }
    @State private var login: Task<Void,Never>?
    @State private var settings = false
    @State private var pcControl = false
    @State private var setup = false
    @State private var authorize = false
    @State private var page: ApprovalPage?
    @State private var usingCode = false
    @State private var copied = false
    @AppStorage("skydive.shareConsent.v2") private var shareConsent = false
    @State private var share = false
    @State private var problem = ""
    @State private var showReply = false
    @State private var inbox = ReplyInbox.shared
    @Environment(\.scenePhase) private var phase
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.dynamicTypeSize) private var textSize
    @ScaledMetric private var orbSize = 164.0
    private let ink = Color(red:0.09,green:0.16,blue:0.26)
    private let blue = Color(red:0.14,green:0.35,blue:0.88)
    private var title: String {
        if reconnect != nil || free.closing { return "Getting ready…" }
        if free.active { return free.busy ? "Working" : "Listening locally" }
        if freeMode { return canStart ? "Free voice control" : "Connect this iPhone" }
        if live.connected {
            if let issue = live.issue { return issue.title }
            if live.paused { return "Paused" }
            if live.reviewMessage != nil { return "Manual review" }
            if live.quietInput { return "No sound detected" }
            if let note = live.note {
                switch note.kind {
                case .reply: return "Reply"
                case .done: return "Done"
                case .help: return "Needs help"
                case .progress: return "Working"
                }
            }
            return live.audioReady ? "Listening" : "Connecting…"
        }
        if live.active { return "Connecting…" }
        if account.busy { return account.code.isEmpty ? "Connecting…" : "Approve on OpenAI" }
        if !account.signedIn { return "Talk to your iPhone" }
        return canStart ? "Ready to dive?" : "Connect this iPhone"
    }
    private var subtitle: String {
        if reconnect != nil || free.closing { return "Keep your iPhone upright while Skydive connects." }
        if free.active { return free.message }
        if freeMode { return "Search and navigate apps with Apple Intelligence, or use instant local commands. No ChatGPT account needed." }
        if let issue = live.issue { return issue.hint }
        if live.paused { return live.message }
        if let review = live.reviewMessage { return review }
        if live.active { return live.quietInput || live.paused ? live.message : live.note?.text ?? live.message }
        if account.busy {
            if account.code.isEmpty { return "Finish signing in with OpenAI." }
            return copied ? "Paste the code on OpenAI’s page and approve. Tap Done to return." : "Copy the code and open OpenAI in one tap."
        }
        if !account.signedIn { return "Use your voice to navigate apps." }
        return canStart ? "Starting a session shares your screen and microphone with OpenAI." : "Set up screen sharing and touch control."
    }
    private var actionTitle: String {
        if reconnect != nil { return "Cancel" }
        if sessionActive { return "Stop session" }
        if free.closing { return "Stopping…" }
        if freeMode { return canStart ? "Start free session" : "Set up phone control" }
        if account.busy { return "Cancel sign-in" }
        if !account.signedIn { return "Connect ChatGPT" }
        return canStart ? "Start session" : "Set up phone control"
    }

    private func handleShortcut() {
        guard phase == .active, SkydiveLaunch.shared.consume() else { return }
        guard !sessionActive, !free.closing, reconnect == nil, !account.busy, !setup, !authorize, !freeConsent,
              !share, !pcControl, !inbox.presented, page == nil else { return }
        if settings {
            settings = false
            problem = "Settings closed. Tap Start session when you’re ready."
            return
        }
        if !freeMode { account.restoreIfNeeded() }
        beginSharing()
    }

    private func beginSharing() {
        if freeMode {
            if !canStart { setup = true }
            else if freeConsentGiven { startFreeSession() }
            else { freeConsent = true }
            return
        }
        if !account.signedIn { usingCode = false; authorize = true }
        else if !canStart { setup = true }
        else if shareConsent { startSession() }
        else { share = true }
    }

    private func startFreeSession() {
        guard reconnect == nil, !pcControl, !sessionActive, !free.closing, freeMode else { return }
        problem = ""
        reconnect = Task { @MainActor in
            defer { reconnect = nil }
            do {
                try await FreeVoiceSession.authorize()
                try Task.checkCancellation()
                // Permission dialogs can briefly mark the app inactive.
                for _ in 0..<20 where phase != .active {
                    try await Task.sleep(for:.milliseconds(100))
                }
                guard phase == .active else { return }
                try await model.restorePhone()
                guard !Task.isCancelled, phase == .active, !model.backgrounded else {
                    if !model.closing { await model.stop() }
                    return
                }
                try free.start(model)
            } catch {
                if !free.closing, !model.closing, model.hasSession { await model.stop() }
                guard !Task.isCancelled else { return }
                switch error as? GlideReconnectError {
                case .pairing, .choose: setup = true
                case .tunnel: problem = "Enable SkyDive in WireGuard and close other local relays."
                case .portrait: problem = "Hold this iPhone upright and try again."
                case .network, .unavailable: problem = "Check Wi-Fi, phone pairing and Developer Mode, then try again."
                case .busy: problem = "Phone control is busy. Try again in a moment."
                default: problem = error.localizedDescription
                }
            }
        }
    }

    private func startSession() {
        guard reconnect == nil, !pcControl, !sessionActive, !free.closing, account.signedIn else { return }
        problem = ""
        let tap = ProcessInfo.processInfo.systemUptime
        reconnect = Task { @MainActor in
            defer { reconnect = nil }
            do {
                guard !Task.isCancelled else { return }
                let meter = Task { await account.usage() }
                do { try await model.restorePhone() }
                catch { meter.cancel(); throw error }
                guard !Task.isCancelled, phase == .active, !model.backgrounded, account.signedIn else {
                    meter.cancel()
                    if !model.closing { await model.stop() }
                    return
                }
                live.start(model,account,meter:meter,tappedAt:tap)
            } catch {
                guard !Task.isCancelled else { return }
                switch error as? GlideReconnectError {
                case .pairing, .choose: setup = true
                case .tunnel: problem = "Enable SkyDive in WireGuard and close other local relays using port 51820."
                case .network: problem = "Check Wi-Fi and Skydive’s Local Network permission, then try again."
                case .portrait: problem = "Hold your iPhone upright and tap Start again."
                case .busy: problem = "Phone control is busy. Try again in a moment."
                default:
                    switch model.lastFailure {
                    case .needsPairing, .corruptPairingRecord, .peerAuthenticationFailed:
                        problem = "Skydive couldn’t verify your pairing. Open Settings, then Phone control to pair again."
                    case .developerModeDisabled: problem = "Turn on Developer Mode in Settings under Privacy & Security."
                    case .deviceLocked: problem = "Unlock this iPhone and try again."
                    default: problem = "Skydive couldn’t reach this iPhone. Check Wi-Fi and tap Start to retry."
                    }
                }
            }
        }
    }

    var body: some View {
        GeometryReader { geo in
            let compact = geo.size.height < 690 || textSize >= .xxLarge
            let content = VStack(spacing:0) {
                HStack(spacing:7) { Image("SkydiveMark").resizable().frame(width:23,height:23); Text("Skydive") }.font(.title2.bold()).padding(.top,compact ? 16 : 26)
                    .frame(maxWidth:.infinity)
                    .overlay(alignment:.topLeading) {
                        if account.signedIn && !freeMode {
                            Button { inbox.open() } label: {
                                Image(systemName:"bubble.left.and.text.bubble.right").font(.title3).padding(12)
                            }.accessibilityLabel("Replies").padding(.top,14).disabled(reconnect != nil)
                        }
                    }
                    .overlay(alignment:.topTrailing) {
                        Button { settings = true } label: {
                            Image(systemName:"gearshape").font(.title3).padding(12)
                        }.accessibilityLabel("Settings")
                        .padding(.top,14).disabled(sessionActive || free.closing || account.busy || reconnect != nil)
                    }
                if !sessionActive && !free.closing && reconnect == nil && !account.busy {
                    Picker("Voice mode",selection:$freeMode) {
                        Text("ChatGPT").tag(false)
                        Text("Free · local AI").tag(true)
                    }.pickerStyle(.segmented).padding(.top,compact ? 12 : 20).frame(maxWidth:350)
                        .onChange(of:freeMode) { _,_ in problem = "" }
                }
                Spacer(minLength:compact ? 12 : 30)
                let d = min(orbSize,geo.size.width*0.46,geo.size.height*(compact ? 0.13 : (sessionActive ? 0.25 : 0.20)))
                SkydiveBloom(size:d,listening:listening,
                             visible:!setup && !settings && page == nil && !share && !authorize)
                    .scaleEffect(reduceMotion ? 1 : (listening ? 1.055 : (sessionActive || reconnect != nil ? 0.96 : 1)))
                    .animation(reduceMotion ? nil : .spring(duration:0.45,bounce:0.19),value:listening)
                    .animation(reduceMotion ? nil : .easeInOut(duration:0.22),value:sessionActive || reconnect != nil)
                Text(title).font(.system(size:30,weight:.bold)).tracking(-0.9).padding(.top,compact ? 16 : 40)
                    .contentTransition(.opacity)
                    .animation(reduceMotion ? nil : .easeInOut(duration:0.2),value:title)
                Text(verbatim:subtitle)
                    .lineLimit(live.note == nil ? nil : 3)
                    .privacySensitive(live.note != nil)
                    .contentTransition(.opacity)
                    .animation(reduceMotion ? nil : .easeInOut(duration:0.2),value:subtitle)
                    .font(.body).lineSpacing(3).foregroundStyle(ink.opacity(0.73))
                    .frame(maxWidth:320).fixedSize(horizontal:false,vertical:true).padding(.top,12)
                if !freeMode && live.note != nil && !live.quietInput {
                    Button("Read full message") {
                        if let saved = inbox.items.first, saved.note == live.note { inbox.open(saved.id) }
                        else { showReply = true }
                    }
                        .font(.subheadline.weight(.medium)).padding(.top,8)
                }
                if !account.code.isEmpty {
                    Text(account.code).font(.title2.monospaced().bold()).privacySensitive().padding(.vertical,14)
                    Button {
                        UIPasteboard.general.setItems([[UTType.utf8PlainText.identifier:account.code]],
                            options:[.localOnly:true,.expirationDate:Date().addingTimeInterval(120)])
                        copied = true
                        page = ApprovalPage(url:URL(string:"https://auth.openai.com/codex/device")!)
                    } label: {
                        Label("Copy code & open OpenAI",systemImage:"doc.on.doc")
                    }.buttonStyle(.borderedProminent)
                } else if account.busy {
                    ProgressView().padding(.top,16)
                }
                if live.connected {
                    Button {
                        if live.paused { live.resumeFromButton(model) }
                        else if live.reviewMessage != nil { live.resumeReview(model) }
                        else { live.pause() }
                    } label: {
                        Label(live.needsUnmute ? "Unmute and resume" : live.paused ? "Resume" : live.reviewMessage != nil ? "Resume control" : "Pause",systemImage:live.paused || live.reviewMessage != nil ? "play.fill" : "pause.fill")
                            .font(.subheadline.weight(.semibold)).padding(.horizontal,20).frame(minHeight:46)
                            .background(.white.opacity(0.85),in:Capsule())
                    }.buttonStyle(.plain).padding(.top,22)
                    if live.reviewMessage != nil && live.streaming {
                        Button("Pause sharing") { live.pause() }
                            .font(.subheadline).padding(.top,8)
                    }
                }
                if !sessionActive && !account.busy && reconnect == nil {
                    if !problem.isEmpty { Text(problem).foregroundStyle(.red).padding(.top,16) }
                    else if freeMode && !free.message.isEmpty {
                        Text(free.message).font(.subheadline).foregroundStyle(.secondary).padding(.top,14)
                    } else if !freeMode && !live.message.isEmpty && account.signedIn {
                        Text(live.message).font(.subheadline).foregroundStyle(.secondary).padding(.top,14)
                    }
                }
                Spacer(minLength:compact ? 16 : 40)
                Button {
                    if let reconnect { reconnect.cancel() }
                    else if free.active { free.stop() }
                    else if live.active { live.stop() }
                    else if account.busy { login?.cancel() }
                    else { beginSharing() }
                } label: {
                    HStack(spacing:10) {
                        if sessionActive { Image(systemName:"stop.fill") }
                        else if reconnect == nil && !account.busy && (freeMode || account.signedIn) && canStart {
                            Image(systemName:"waveform").font(.title3.weight(.semibold))
                        }
                        Text(actionTitle).font(.headline)
                    }
                    .foregroundStyle(.white)
                    .padding(.horizontal,20).padding(.vertical,15)
                    .frame(maxWidth:.infinity,minHeight:60)
                    .background {
                        Capsule().fill(LinearGradient(colors:sessionActive
                            ? [Color(red:0.85,green:0.17,blue:0.23),Color(red:0.72,green:0.08,blue:0.17)]
                            : [Color(red:0.07,green:0.42,blue:0.92),blue,Color(red:0.18,green:0.23,blue:0.78)],
                            startPoint:.topLeading,endPoint:.bottomTrailing))
                            .overlay(Capsule().strokeBorder(.white.opacity(0.24),lineWidth:1))
                            .shadow(color:(sessionActive ? Color.red : blue).opacity(0.20),radius:14,y:7)
                    }
                    .contentShape(Capsule())
                }.buttonStyle(.plain).frame(maxWidth:380).disabled(free.closing)
                    .animation(reduceMotion ? nil : .easeInOut(duration:0.24),value:sessionActive)
                if !freeMode && !account.busy && !account.signedIn {
                    Button("Sign in with a code instead") { usingCode = true; authorize = true }
                        .font(.subheadline).padding(.top,16)
                }
                if !account.busy && !sessionActive && !free.closing && reconnect == nil {
                    Button { pcControl = true } label: {
                        Label("Control Windows PC",systemImage:"desktopcomputer")
                            .font(.subheadline.weight(.semibold)).frame(minHeight:44)
                    }.buttonStyle(.bordered).padding(.top,10)
                }
                if free.active {
                    if !free.lastEvent.isEmpty { Text(free.lastEvent).font(.caption).foregroundStyle(.secondary) }
                    Label("Audio and AI processed on this iPhone",systemImage:"mic.fill")
                        .font(.footnote).foregroundStyle(ink.opacity(0.75)).padding(.top,18)
                } else if live.streaming {
                    Label("Sharing screen and microphone with OpenAI",systemImage:"dot.radiowaves.left.and.right")
                        .font(.footnote).foregroundStyle(ink.opacity(0.75)).padding(.top,18)
                } else if !freeMode && !sessionActive && account.signedIn && canStart && reconnect == nil {
                    Text("Pause or stop anytime").font(.footnote).foregroundStyle(ink.opacity(0.67))
                        .padding(.top,18)
                }
                Color.clear.frame(height:compact ? 12 : 30).accessibilityHidden(true)
            }.padding(.horizontal,24)
            if textSize.isAccessibilitySize {
                ScrollView { content.frame(minHeight:geo.size.height) }
                    .scrollBounceBehavior(.basedOnSize)
            } else {
                content.frame(maxWidth:.infinity,maxHeight:.infinity)
            }
        }
        .multilineTextAlignment(.center).foregroundStyle(ink).tint(blue)
        .background(LinearGradient(colors:[Color(red:0.88,green:0.94,blue:1),Color(red:0.98,green:0.99,blue:1)],startPoint:.top,endPoint:.bottom).ignoresSafeArea())
        .preferredColorScheme(.light)
        .sensoryFeedback(.impact(weight:.light,intensity:0.75),trigger:live.connected) { was, now in !was && now }
        .sensoryFeedback(.impact(weight:.medium,intensity:0.85),trigger:live.connected) { was, now in was && !now }
        .onChange(of:live.note) { _, note in if note == nil { showReply = false } }
        .onChange(of:account.signedIn) { _, signedIn in
            if !signedIn { inbox.presented = false; inbox.clear() }
        }
        .sheet(isPresented:$inbox.presented) { ReplyHistory(live:live,inbox:inbox) }
        .sheet(isPresented:$showReply) {
            NavigationStack {
                ScrollView {
                    Text(verbatim:live.note?.text ?? "").privacySensitive()
                        .frame(maxWidth:.infinity,alignment:.leading).padding()
                }.navigationTitle("Skydive").navigationBarTitleDisplayMode(.inline)
                    .toolbar { Button("Done") { showReply = false } }
                    .safeAreaInset(edge:.bottom) {
                        Button("Stop session",role:.destructive) { live.stop() }.padding()
                    }
            }.presentationDetents([.medium,.large])
        }
        .sheet(isPresented:$pcControl) { PCControlPanel(account:account) }
        .sheet(isPresented:$settings) {
            SkydiveSettings(model:model,account:account,diagnostics:live.diagnostics)
                .onDisappear { if !account.signedIn { problem = "" } }
        }
        .sheet(isPresented:$setup) {
            NavigationStack {
                PhoneSetup(model:model)
            }
        }
        .onChange(of:account.browserURL) { _, url in
            page = url.map { ApprovalPage(url:$0) }
        }
        .onChange(of:account.busy) { _, busy in
            if !busy { page = nil }
        }
        .sheet(item:$page,onDismiss:{
            if account.browserURL != nil { login?.cancel() }
        }) { browser in
            ApprovalBrowser(url:browser.url).ignoresSafeArea()
        }
        .alert("Connect ChatGPT?",isPresented:$authorize) {
            Button("Continue") {
                problem = ""
                login = Task {
                    copied = false
                    do {
                        if usingCode { try await account.login() }
                        else { try await account.browserLogin() }
                    }
                    catch { if !Task.isCancelled { problem = error.localizedDescription } }
                }
            }
            Button("Cancel",role:.cancel) {}
        } message: {
            Text("Sign in on OpenAI’s page. You may see Codex access. This client is unofficial and saves your sign-in in this iPhone’s Keychain until you sign out. Your screen and microphone stay off during sign-in.")
        }
        .alert("Start local voice control?",isPresented:$freeConsent) {
            Button("Start listening") { freeConsentGiven = true; startFreeSession() }
            Button("Cancel",role:.cancel) {}
        } message: {
            Text("Skydive uses on-device speech recognition and Apple Intelligence to inspect your screen and carry out supervised search and navigation requests. No wake word is required; nearby speech may trigger commands. Searches send your dictated query to the app or website you use. AI processing stays on this iPhone. Say “cancel task” to stop actions or “stop session” to end listening.")
        }
        .alert("Share screen and microphone?",isPresented:$share) {
            Button("Start listening") { shareConsent = true; startSession() }
            Button("Cancel",role:.cancel) {}
        } message: {
            Text("When you tap Start or run the Start Skydive shortcut, your screen and microphone, including visible notifications, will stream to OpenAI. Sharing continues when you return here until you tap Pause or Stop.")
        }
        .onChange(of:SkydiveLaunch.shared.pending,initial:true) { _,_ in handleShortcut() }
        .onChange(of:phase) { _, phase in
            if phase == .background { reconnect?.cancel(); live.background(true); free.background(true) }
            if phase == .active { if !freeMode { account.restoreIfNeeded() }; live.background(false); free.background(false) }
            model.sceneChanged(isBackground:phase == .background, streamingAudio:listening)
            if phase == .active { handleShortcut() }
        }
    }
}

private struct SkydiveSettings: View {
    let model: ProbeModel
    let account: GlideAccount
    let diagnostics: GlideDiagnostics
    @Environment(\.dismiss) private var dismiss
    @AppStorage("skydive.shareConsent.v2") private var consent = false
    @AppStorage("launch.disabled") private var launchDisabled = false
    @AppStorage("messages.confirm") private var confirmMessages = true
    @AppStorage("launch.alarmRoutine") private var alarmRoutine = false
    @State private var checkingPhone = false
    @State private var screenCheck = ""
    @State private var confirmSignOut = false

    private func runPhoneCheck() async {
        defer { checkingPhone = false }
        screenCheck = "Checking screen capture…"
        do {
            try await model.restorePhone()
            try Task.checkCancellation()
            screenCheck = "Screen capture is working."
        } catch {
            screenCheck = "Couldn’t connect. Check Phone control and try again."
        }
        if !model.closing && (model.hasSession || model.connecting) { await model.stop() }
    }
    @State private var logoutError = false
    @State private var destination: Destination?
    private enum Destination: String, Identifiable {
        case phone, usage
        var id: String { rawValue }
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Button { destination = .phone } label: {
                        Label("Phone control",systemImage:"iphone")
                    }
                    NavigationLink {
                        Form {
                            Section("Set up the Action Button") {
                                Text("1. Open iPhone Settings and choose Action Button.")
                                Text("2. Swipe to Shortcut, then tap Choose a Shortcut.")
                                Text("3. Search for Start Skydive and select it.")
                            }
                            Section {
                                Text("Press and hold the Action Button to open Skydive. Unlock your iPhone if asked.")
                                Text("Once set up, this starts sharing your screen and microphone with OpenAI. Your sharing confirmation setting still applies.")
                            }
                        }.navigationTitle("Action Button")
                    } label: {
                        Label("Action Button",systemImage:"button.vertical.left.press")
                    }
                    NavigationLink { MicrophoneCheck() } label: {
                        Label("Test microphone",systemImage:"mic")
                    }
                    Button { destination = .usage } label: {
                        Label("Usage & history",systemImage:"chart.bar")
                    }
                }
                Section {
                    Toggle("Open apps directly",isOn:Binding(get:{ !launchDisabled },set:{ launchDisabled = !$0 }))
                    if !launchDisabled {
                        NavigationLink {
                            List(QuickLaunch.directApps, id: \.self) { app in
                                Text(app.displayName)
                            }
                            .navigationTitle("Direct launch apps")
                        } label: {
                            Label("Supported apps (\(QuickLaunch.directApps.count))",systemImage:"square.grid.2x2")
                        }
                        Toggle("Use my alarm shortcut",isOn:$alarmRoutine)
                    }
                } footer: {
                    if alarmRoutine && !launchDisabled {
                        Text("Say “Run my alarm shortcut” to run your saved Skydive Alarms shortcut once per session. Only enable this if you trust its actions.")
                    } else if !launchDisabled {
                        Text("Supported apps can open without Search. If direct opening is unavailable, Skydive uses visual navigation.")
                    }
                }
                Section {
                    Toggle("Confirm message actions",isOn:$confirmMessages)
                } footer: {
                    Text("When on, Skydive asks for a spoken yes or no before sending or deleting a requested message. This does not pause the session. Turning it off skips only Skydive’s optional prompt; service and iOS confirmations still apply.")
                }
                ScreenshotPermissionSection()
                ReplyPreferences()
                Section {
                    Button { checkingPhone = true } label: {
                        HStack {
                            Label("Test phone control",systemImage:"checkmark.circle")
                            Spacer()
                            if checkingPhone { ProgressView() }
                        }
                    }
                    if !screenCheck.isEmpty {
                        Label(screenCheck,systemImage:"iphone").font(.subheadline)
                    }
                } footer: {
                    Text("Tests screen capture on this iPhone using the local VPN. No ChatGPT session starts.")
                }
                if account.signedIn {
                    if consent {
                        Section {
                            Button("Ask before sharing next time") { consent = false }
                        } footer: {
                            Text("Start session shares your screen and microphone with OpenAI until you pause or stop.")
                        }
                    }
                    Section {
                        Button("Sign out",role:.destructive) { confirmSignOut = true }
                    }
                }
                Section {
                    let version = Bundle.main.object(forInfoDictionaryKey:"CFBundleShortVersionString") as? String ?? "—"
                    let build = Bundle.main.object(forInfoDictionaryKey:"CFBundleVersion") as? String ?? "—"
                    LabeledContent("Skydive",value:"\(version) (build \(build))")
                } footer: {
                    Text("An unofficial client for personal use.")
                }
            }
            .disabled(checkingPhone)
            .interactiveDismissDisabled(checkingPhone)
            .task(id:checkingPhone) { if checkingPhone { await runPhoneCheck() } }
            .navigationTitle("Settings")
            .toolbar { Button("Done") { dismiss() }.disabled(checkingPhone) }
            .sheet(item:$destination) { item in
                switch item {
                case .phone: NavigationStack { PhoneSetup(model:model) }
                case .usage: RunDetails(diagnostics:diagnostics,account:account)
                }
            }
            .confirmationDialog("Sign out of Skydive?",isPresented:$confirmSignOut,titleVisibility:.visible) {
                Button("Sign out",role:.destructive) {
                    do { try account.logout(); consent = false; dismiss() }
                    catch { logoutError = true }
                }
            }
            .alert("Couldn’t sign out",isPresented:$logoutError) {
                Button("OK",role:.cancel) {}
            } message: { Text("Unlock your iPhone and try again.") }
        }
        .multilineTextAlignment(.leading)
    }
}

private struct RunDetails: View {
    let diagnostics: GlideDiagnostics
    let account: GlideAccount
    @State private var usage: AccountUsage?
    @State private var loading = true
    @State private var measuring = true
    @State private var history: [GlideReport] = []
    @State private var selected = 0
    @State private var confirmDelete = false

    private func label(_ index: Int) -> String {
        let stamp = history[index].startedAt?.formatted(date:.abbreviated,time:.standard) ?? "Earlier run"
        return index == 0 ? "Latest · " + stamp : stamp
    }
    @Environment(\.dismiss) private var dismiss
    @State private var failed = false

    var body: some View {
        NavigationStack {
            List {
                if account.signedIn {
                    Section("Account usage") {
                        if let usage {
                            ForEach(usage.windows.indices,id:\.self) { i in
                                let window = usage.windows[i]
                                VStack(alignment:.leading,spacing:5) {
                                    LabeledContent(window.label,value:window.remaining + " left")
                                    ProgressView(value:100-window.used_percent,total:100)
                                    Text("Resets " + Date(timeIntervalSince1970:Double(window.reset_at)).formatted(date:.abbreviated,time:.shortened))
                                        .font(.caption).foregroundStyle(.secondary)
                                }
                            }
                        } else if loading { ProgressView() }
                        else { Text("Account limits unavailable. Pull down to retry.") }
                    }
                }
                if history.indices.contains(selected) {
                    let run = history[selected]
                    Section("Session history") {
                        Picker("Run",selection:$selected) {
                            ForEach(history.indices,id:\.self) { i in Text(label(i)).tag(i) }
                        }.pickerStyle(.navigationLink)
                        if let build = run.build { LabeledContent("Build",value:build) }
                        LabeledContent("Actions delivered",value:String(run.accepted))
                        LabeledContent("Commands declined",value:String(run.declined))
                        let helps = run.actions.filter { $0.notice == .help }
                        if let last = helps.last {
                            let resumed = run.actions.contains { $0.atMs > last.atMs && $0.result == .accepted }
                            LabeledContent("Help shown",value:String(helps.count))
                            LabeledContent("Input after last Help",value:resumed ? "Yes" : "None")
                        }
                        if let last = run.performance?.lastInputMs {
                            LabeledContent("Time after last input",value:String(format:"%.1f s",Double(max(0,run.durationMs-last))/1000))
                        }
                        if let timeouts = run.performance?.navigationTimeouts {
                            LabeledContent("Screen update timeouts",value:String(timeouts))
                        }
                    }

                    Section {
                        LabeledContent("Time sharing",value:"\(run.sharingMs/1000) s")
                        if let changes = run.usageChange, !changes.isEmpty {
                            ForEach(changes.indices,id:\.self) { i in
                                let change = changes[i]
                                let label = change.seconds == 604800 ? "Weekly" : "\(change.seconds/3600) hour"
                                LabeledContent(label,value:change.points == 0 ? "No visible change" : String(format:"%.2f%% used",change.points))
                            }
                        } else if measuring && selected == 0 { Text("Checking account change…").foregroundStyle(.secondary) }
                        else { Text("No comparable usage readings yet.").foregroundStyle(.secondary) }
                    } header: { Text("Estimated usage") }
                    footer: { Text("Based on account changes during the run. Other sessions, rounding and delayed updates can affect this estimate.") }

                    if let perf = run.performance {
                        Section {
                            if let span = perf.inputSpanMs {
                                LabeledContent("First to last input",value:String(format:"%.2f s",Double(span)/1000))
                            }
                            if let frames = perf.navigationFrames, frames > 0 {
                                LabeledContent("Screen update after navigation",value:"\((perf.navigationDelayMs ?? 0)/frames) ms avg")
                            }
                            if let packets = perf.audioPackets {
                                LabeledContent("Audio packets sent",value:String(packets))
                                LabeledContent("Video packets sent",value:String(perf.videoPackets ?? 0))
                                if let signal = perf.signalDetected {
                                    LabeledContent("WebRTC signal",value:signal ? "Detected" : "Silent")
                                }
                                if let signal = perf.microphoneSignal {
                                    LabeledContent("Microphone signal",value:signal ? "Detected" : "Silent")
                                }
                                if let count = perf.audioRestarts {
                                    LabeledContent("Microphone retries",value:String(count))
                                }
                            }
                            if let taps = perf.tapFrames, taps > 0 {
                                LabeledContent("Screen update after tap",value:"\((perf.tapDelayMs ?? 0)/taps) ms avg")
                            }
                            if let moving = perf.movingFrames {
                                LabeledContent("Moving frames held back",value:String(moving))
                            }
                            if let hits = perf.settleLimitHits {
                                LabeledContent("Scroll waits reaching 2 seconds",value:String(hits))
                            }
                            LabeledContent("Stale commands blocked",value:String(run.actions.filter { $0.result == .oldView }.count))
                            LabeledContent("Command batches",value:String(perf.batches))
                            LabeledContent("Waiting for frames",value:"\(perf.frameWaitMs) ms")
                            LabeledContent("Wait commands",value:String(format:"%.2f s",Double(perf.sleepMs)/1000))
                            LabeledContent("Average frame processing",value:"\(perf.renderMs/max(1,perf.rendered)) ms")
                            LabeledContent("Duplicate frames skipped",value:String(perf.skipped))
                        } header: { Text("Performance") }
                        footer: { Text("Frame processing includes resizing and duplicate checks. Input timing excludes startup and the final voice reply.") }
                    }
                    Section("Session") {
                        LabeledContent("End reason",value:run.end?.rawValue ?? "Incomplete report")
                        if let code = run.serviceCode {
                            LabeledContent("Service error",value:code)
                            if let matched = run.errorReferencesLastReply {
                                LabeledContent("Error references last reply",value:matched ? "Yes" : "No")
                            }
                            if let ms = run.errorAfterReplyMs {
                                LabeledContent(ms < 0 ? "Error before reply" : "Error after reply",value:"\(abs(ms)) ms")
                            }
                            if let ms = run.errorQueueMs { LabeledContent("Error queued",value:"\(ms) ms") }
                        }
                        LabeledContent("Duration",value:"\(run.durationMs/1000) s")
                        if let ms = run.phoneSetupMs { LabeledContent("Phone setup",value:"\(ms) ms") }
                        if let ms = run.firstSoundMs { LabeledContent("Start to first sound",value:"\(ms) ms") }
                        if let ms = run.connectionMs { LabeledContent("Live connection",value:"\(ms) ms") }
                        LabeledContent("Audio interruptions",value:String(run.interruptions))
                        LabeledContent("Screen frames per second",value:String(format:"%.1f",run.fps))
                        LabeledContent("Average frame age",value:"\(run.meanFrameAgeMs) ms")
                        LabeledContent("Control stalls",value:String(run.stalls))
                    }
                    Section("Timeline · newest first") {
                        if run.omitted > 0 { Text("\(run.omitted) earlier events omitted") }
                        ForEach(run.actions.indices.reversed(),id:\.self) { i in
                            let action = run.actions[i]
                            RunEventRow(action:action)
                        }
                    }
                    Section {
                        Button("Delete history",role:.destructive) { confirmDelete = true }
                            .confirmationDialog("Delete all local session reports?",isPresented:$confirmDelete,titleVisibility:.visible) {
                                Button("Delete all reports",role:.destructive) {
                                    do { try diagnostics.delete(); dismiss() } catch { failed = true }
                                }
                            }
                        if failed { Text("Couldn’t delete the report.") }
                    } footer: {
                        Text("The last 20 runs stay on this iPhone. Reports contain timing and action categories, never screenshots, audio, typed text or replies.")
                    }
                } else {
                    Text("No report yet. Your next live session will save a report here.")
                }
            }
            .navigationTitle("Usage & history")
            .task {
                history = diagnostics.history()
                usage = await account.usage()
                loading = false
                await diagnostics.waitForUsage()
                history = diagnostics.history()
                measuring = false
            }
            .refreshable { usage = await account.usage() }
            .toolbar { Button("Done") { dismiss() } }
        }
    }
}

private struct RunEventRow: View {
    let action: GlideReport.Action
    var body: some View {
        VStack(alignment:.leading,spacing:4) {
            HStack {
                Text(action.notice?.rawValue.capitalized ?? action.kind.rawValue.capitalized)
                    .font(.subheadline.weight(.medium))
                if let scroll = action.scroll { Text(scroll.rawValue).font(.caption) }
                Spacer()
                Text(String(format:"%.2f s",Double(action.atMs)/1000)).monospacedDigit()
            }
            if action.notice == nil {
                Text("\(action.result.rawValue) · \(action.durationMs) ms")
                if let link = action.link { Text(link.label) }
                if let pickup = action.pickupMs, let service = action.serviceMs {
                    Text("Pickup \(pickup) ms · App service \(service) ms")
                }
                if let ms = action.screenMs { Text("Screen updated in \(ms) ms") }
                if action.timedOut == true { Text("Screen update timed out").foregroundStyle(.orange) }
                if let delay = action.queueMs, delay > 0 { Text("Queued for \(delay) ms") }
            }
        }.font(.caption).foregroundStyle(.secondary)
    }
}
