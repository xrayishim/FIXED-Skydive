import Foundation
import Observation
@preconcurrency import AVFoundation
@preconcurrency import Speech
import UIKit
import CellUse
import CellUseRuntime
import DeviceHubClient
import DeviceHubCore
import DeviceHubMedia

// The render thread only appends to the current on-device recognition
// request. No recording file, transcript history, network or cloud fallback.
private final class FreeAudioPipe: @unchecked Sendable {
    private let lock = NSLock()
    private var request: SFSpeechAudioBufferRecognitionRequest?
    private var loudAt: Double = 0
    private var bufferAt: Double = 0

    func replace(_ next: SFSpeechAudioBufferRecognitionRequest?) {
        lock.lock(); defer { lock.unlock() }
        request?.endAudio()
        request = next
        loudAt = ProcessInfo.processInfo.systemUptime
        bufferAt = loudAt
    }

    func push(_ buffer: AVAudioPCMBuffer) {
        let now = ProcessInfo.processInfo.systemUptime
        var peak: Float = 0
        if let samples = buffer.floatChannelData?[0] {
            for index in stride(from:0,to:Int(buffer.frameLength),by:8) {
                peak = max(peak,abs(samples[index]))
            }
        }
        lock.lock(); defer { lock.unlock() }
        bufferAt = now
        if peak > 0.018 { loudAt = now }
        request?.append(buffer)
    }

    func timing() -> (loud: Double, buffer: Double) {
        lock.lock(); defer { lock.unlock() }
        return (loudAt,bufferAt)
    }
}

@MainActor @Observable final class FreeVoiceSession {
    private(set) var active = false
    private(set) var closing = false
    private(set) var busy = false
    private(set) var message = ""
    private let pipe = FreeAudioPipe()
    private let launcher = PairedLauncher()
    private let planner = LocalVoicePlanner()
    @ObservationIgnored private var lastApp: QuickLaunch?
    @ObservationIgnored private var lastTask = ""
    private let activity = SessionActivity()
    private weak var model: ProbeModel?
    private var engine: AVAudioEngine?
    private var recognizer: SFSpeechRecognizer?
    private var recognition: SFSpeechRecognitionTask?
    private var timer: Task<Void,Never>?
    private var action: Task<Void,Never>?
    private var observers: [NSObjectProtocol] = []
    private var generation = UUID()
    private var utterance = UUID()
    private var partial = ""
    private var queuedUtterance: String?
    private var pendingSend: (name:String, body:String, until:Date)?
    private var confirmedSend: (name:String, body:String, until:Date)?
    private(set) var lastEvent = ""
    private var partialAt = 0.0
    private var beganAt = 0.0
    private var endingAt: Double?
    private var freshAfter = Date.distantPast
    private var recognitionFailures = 0
    private var audioActivated = false
    @ObservationIgnored private var frameStream: AsyncStream<Void>?

    static let hint = "Say “open TikTok”, “search for cool recipes”, or “stop session”."

    static func authorize() async throws {
        guard await AVAudioApplication.requestRecordPermission() else {
            throw GlideError("Allow microphone access in iPhone Settings.")
        }
        try Task.checkCancellation()
        let status = await withCheckedContinuation { continuation in
            SFSpeechRecognizer.requestAuthorization { @Sendable status in continuation.resume(returning:status) }
        }
        guard status == .authorized else { throw GlideError("Allow Speech Recognition in iPhone Settings.") }
        try Task.checkCancellation()
        guard let local = SFSpeechRecognizer(locale:Locale(identifier:"en-US")),
              local.supportsOnDeviceRecognition, local.isAvailable else {
            throw GlideError("On-device English speech recognition is unavailable on this iPhone.")
        }
    }

    func start(_ model: ProbeModel) throws {
        guard !active, !closing, let device = model.session, model.inputReady,
              UIApplication.shared.applicationState == .active,
              let local = SFSpeechRecognizer(locale:Locale(identifier:"en-US")),
              local.supportsOnDeviceRecognition, local.isAvailable else {
            throw GlideError("Local voice or paired phone control is not ready.")
        }
        self.model = model
        // Capture the session ID in the validity closure instead of assuming
        // its concrete type; use the current transport only for this session.
        generation = UUID()
        active = true; busy = false; recognitionFailures = 0
        freshAfter = .distantPast
        lastApp = nil; lastTask = ""; queuedUtterance = nil
        planner.reset(); planner.prepare()
        recognizer = local
        do {
            try beginCapture()
            message = LocalVoicePlanner.available ? Self.hint : "Apple Intelligence unavailable. Basic commands still work."
            // Use the same lightweight frame path as ChatGPT mode. Keep
            // the one-slot stream in memory, without encoding/uploading it.
            let (frames, signal) = AsyncStream<Void>.makeStream(bufferingPolicy:.bufferingNewest(1))
            frameStream = frames
            model.liveFrameSignal = signal
            activity.start(local:true)
            activity.update(.sharing)
            let id = generation
            let deviceID = device.id
            arm()
            timer = Task { [weak self,weak model] in
                while !Task.isCancelled, let self, self.generation == id, self.active {
                    try? await Task.sleep(for:.milliseconds(50))
                    guard !Task.isCancelled, self.generation == id else { return }
                    guard let model, model.session?.id == deviceID,
                          UIApplication.shared.isProtectedDataAvailable,
                          self.engine?.isRunning == true else {
                        self.stop("Phone or microphone disconnected. Start again when ready.")
                        return
                    }
                    self.tick()
                }
            }
            observeStopEvents()
        } catch {
            stop(error.localizedDescription)
            throw error
        }
    }

    private func beginCapture() throws {
        let audio = AVAudioSession.sharedInstance()
            try audio.setCategory(.playAndRecord,mode:.default,options:[.defaultToSpeaker,.allowBluetoothHFP,.mixWithOthers])
            try audio.setActive(true)
            audioActivated = true
            let capture = AVAudioEngine()
            let node = capture.inputNode
            let format = node.outputFormat(forBus:0)
            guard format.sampleRate > 0, format.channelCount > 0 else { throw GlideError("Microphone unavailable.") }
            node.installTap(onBus:0,bufferSize:1024,format:format,block:Self.tap(pipe))
            engine = capture
            try capture.start()
    }

    private(set) var preview: UIImage?
    private var remote: PCTransport?
    private var heartbeat: Task<Void,Never>?

    func startDesktop(_ pairing: PCPairing) {
        guard !active, !closing else { return }
        let client = PCTransport(pairing)
        remote = client
        let id = UUID()
        generation = id
        active = true
        recognitionFailures = 0
        message = "Connecting to your PC…"
        timer = Task {
            do {
                try await Self.authorize()
                try await client.start()
                try Task.checkCancellation()
                for _ in 0..<20 {
                    if let frame = try await client.frame() {
                        try Task.checkCancellation()
                        preview = UIImage(cgImage:frame.image)
                        break
                    }
                    try await Task.sleep(for:.milliseconds(200))
                }
                guard preview != nil, let local = SFSpeechRecognizer(locale:Locale(identifier:"en-US")),
                      local.supportsOnDeviceRecognition else { throw GlideError("PC screen or local speech unavailable.") }
                recognizer = local
                try beginCapture()
                observeStopEvents()
                message = "Listening • Try scroll down, search for cats, or read the screen."
                arm()
                heartbeat = Task {
                    while active && generation == id {
                        do {
                            try await Task.sleep(for:.seconds(5))
                            if !busy, let frame = try await client.frame(), generation == id {
                                preview = UIImage(cgImage:frame.image)
                            }
                        } catch {
                            if generation == id { stop("PC disconnected. Check the companion.") }
                            return
                        }
                    }
                }
                while active && generation == id {
                    try await Task.sleep(for:.milliseconds(50))
                    guard engine?.isRunning == true else { throw GlideError("Microphone interrupted.") }
                    tick()
                }
            } catch {
                if generation == id { stop(error.localizedDescription) }
            }
        }
    }

    private func desktopStep(_ step: FreeVoicePlan.Step, client: PCTransport) async throws -> String {
        try Task.checkCancellation()
        guard let frame = try await client.frame() else { throw GlideError("PC screen unavailable.") }
        try Task.checkCancellation()
        preview = UIImage(cgImage:frame.image)
        let screen = try await LocalScreen.inspect(frame.image, desktop:true)
        try Task.checkCancellation()
        guard !screen.lockedOrSensitive else { throw GlideError("Check the protected PC screen manually.") }
        var input: [String:Any]
        var frameID = frame.id
        switch (step.command, step.request) {
        case (.scroll(let dy)?, _):
            input = ["kind":"scroll","steps":dy < 0 ? -6 : 6,"x":0.5,"y":0.5]
        case (.launch(.chrome)?, _):
            input = ["kind":"browser","browser":"chrome"]
        case (.launch(.safari)?, _):
            input = ["kind":"browser","browser":"default"]
        case (_, .search(let query,let app)?):
            guard app == nil || app == .chrome || app == .safari else { throw GlideError("Use a web search on Windows.") }
            input = ["kind":"browser","browser":app == .chrome || (app == nil && lastApp == .chrome) ? "chrome" : "default","query":query]
        case (_, .question?):
            if !LocalVoicePlanner.available { return String(screen.labels.prefix(12).map(\.text).joined(separator:" ").prefix(450)) }
            let answer = try await planner.decide(request:step.text,history:lastTask,screen:screen,state:"Windows desktop. Answer only. No actions.")
            guard answer.operation.lowercased() == "answer" else { throw GlideError("Could not answer from the PC screen.") }
            return String(answer.reply.prefix(450))
        case (_, .navigate?):
            let lower = step.text.lowercased()
            guard let prefix = ["click ","tap ","select "].first(where:{lower.hasPrefix($0)}) else { throw GlideError("Say click followed by the visible label.") }
            let wanted = String(lower.dropFirst(prefix.count))
            let matches = screen.labels.filter { $0.text.lowercased() == wanted }
            guard matches.count == 1, let label = matches.first, !LocalVoicePolicy.risky(wanted),
                  let latest = try await client.frame(), screen.targetStillMatches(latest.image,x:label.x,y:label.y) else {
                throw GlideError("Name one unique, stable PC label.")
            }
            let checked = try await LocalScreen.inspect(latest.image,desktop:true)
            guard !checked.lockedOrSensitive, checked.labels.contains(where:{ $0.text.lowercased() == wanted && abs($0.x-label.x)<0.01 && abs($0.y-label.y)<0.01 }) else { throw GlideError("PC screen changed.") }
            frameID = latest.id
            input = ["kind":"click","x":label.x,"y":label.y]
        default: throw GlideError("Try scroll, click a label, open Chrome, search, or ask about the screen.")
        }
        try Task.checkCancellation()
        guard remote === client, active, UIApplication.shared.applicationState == .active else { throw CancellationError() }
        try await client.send(input,frame:frameID)
        try await Task.sleep(for:.milliseconds(280))
        if let updated = try await client.frame() {
            try Task.checkCancellation()
            preview = UIImage(cgImage:updated.image)
        }
        if case .launch(let app)? = step.command { lastApp = app }
        lastTask = step.text
        return "PC command delivered. Listening."
    }

    private nonisolated static func tap(_ pipe: FreeAudioPipe) -> AVAudioNodeTapBlock {
        { buffer,_ in pipe.push(buffer) }
    }

    private func observeStopEvents() {
        let center = NotificationCenter.default
        observers.append(center.addObserver(forName:UIApplication.protectedDataWillBecomeUnavailableNotification,object:nil,queue:.main) { [weak self] _ in
            Task { @MainActor in self?.stop("Session ended when your iPhone locked.") }
        })
        observers.append(center.addObserver(forName:AVAudioSession.interruptionNotification,object:nil,queue:.main) { [weak self] note in
            let began = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt == AVAudioSession.InterruptionType.began.rawValue
            if began { Task { @MainActor in self?.stop("Microphone interrupted. Start again when ready.") } }
        })
    }

    private func arm() {
        guard active, let recognizer, recognizer.isAvailable, recognizer.supportsOnDeviceRecognition else {
            stop("On-device recognition unavailable."); return
        }
        utterance = UUID()
        let id = utterance
        recognition?.cancel()
        partial = ""; endingAt = nil
        beganAt = ProcessInfo.processInfo.systemUptime
        partialAt = beganAt
        let request = SFSpeechAudioBufferRecognitionRequest()
        request.requiresOnDeviceRecognition = true
        request.shouldReportPartialResults = true
        request.taskHint = .dictation
        request.contextualStrings = ["like this video","click send","send it","search TikTok for","next video", "scroll down", "scroll up", "take a screenshot", "stop session", "cancel task", "go home", "search for", "search up", "open the second result"] + QuickLaunch.directApps.map { "open " + $0.displayName }
        pipe.replace(request)
        recognition = recognizer.recognitionTask(with:request) { @Sendable [weak self] result,error in
            let transcript = result?.bestTranscription.formattedString
            let final = result?.isFinal == true
            let failed = error != nil
            Task { @MainActor in self?.received(transcript,final:final,failed:failed,id:id) }
        }
    }

    private func tick() {
        let now = ProcessInfo.processInfo.systemUptime
        let timing = pipe.timing()
        if let pendingSend, pendingSend.until < Date() {
            self.pendingSend = nil
            message = "Confirmation expired. Nothing sent."
            showLocalReply(message,help:true)
        }
        if now - timing.buffer > 3 { stop("Microphone stopped receiving audio."); return }
        if let endingAt {
            if now - endingAt > 0.35, canRecoverUtterance() {
                finishUtterance(partial)
            } else if now - endingAt > 2 {
                if !busy {
                    message = "Didn't catch that. " + Self.hint
                    if remote == nil { showLocalReply(message,help:true) }
                }
                arm()
            }
            return
        }
        // Media playback can keep peak levels high even between commands.
        if !partial.isEmpty, now - partialAt >= 0.82, mediaEndpoint(partial) {
            endingAt = now
            pipe.replace(nil)
        } else if FreeCommandEndpoint.shouldFinish(partial,stableFor:now - partialAt,quietFor:now - timing.loud) {
            endingAt = now
            pipe.replace(nil)
        } else if now - beganAt > 25 {
            // Bound recognition requests without restarting the engine or
            // executing an utterance clipped by the recognizer's time limit.
            arm()
        }
    }

    private func mediaEndpoint(_ text:String) -> Bool {
        if pendingSend != nil || FreeVoicePlan.canQueue(text) { return true }
        switch LocalVoiceRequest.parse(text) {
        case .likeCurrentVideo?, .sendDraft?, .draft?: return true
        default: return false
        }
    }

    private func received(_ text: String?,final: Bool,failed: Bool,id: UUID) {
        guard active, utterance == id else { return }
        if let text, !text.isEmpty {
            if partial != text { partial = text; partialAt = ProcessInfo.processInfo.systemUptime; lastEvent = "Speech detected" }
        }
        if final, let text {
            finishUtterance(text)
        } else if failed {
            // Some on-device recognizers report an error instead of a final
            // result after endAudio in the background. Use only a stable,
            // supported, quiet command, never an arbitrary live partial.
            if canRecoverUtterance() {
                finishUtterance(partial)
                return
            }
            // Keep the ended request's transcript until the timer can apply
            // the quiet/stability check; don't throw it away on a fast error.
            if endingAt != nil, !partial.isEmpty { return }
            recognitionFailures += 1
            if recognitionFailures >= 3 {
                stop("On-device speech recognition stopped. Try again in a moment.")
            } else {
                if !busy {
                    message = "Speech recognition recovering…"
                    if let note = SessionNote(.progress,message) { activity.update(.feedback(note)) }
                }
                arm()
            }
        }
    }

    private func canRecoverUtterance() -> Bool {
        let now = ProcessInfo.processInfo.systemUptime
        guard endingAt != nil, now - partialAt >= 0.65,
              now - pipe.timing().loud >= 0.65 else { return false }
        return FreeCommandEndpoint.canRecover(partial)
    }

    private func finishUtterance(_ text: String) {
        guard active else { return }
        recognitionFailures = 0
        utterance = UUID()
        pipe.replace(nil)
        recognition?.cancel(); recognition = nil
        let command = FreeCommand.parse(text)
        if command == .stop { stop(); return }
        let clean = LocalVoiceRequest.clean(text).lowercased().trimmingCharacters(in:CharacterSet(charactersIn:".!?"))
        if let pending = pendingSend {
            pendingSend = nil
            if ["yes","yes send it"].contains(clean), !busy, pending.until > Date(), remote == nil {
                confirmedSend = pending
                runSteps([.init(text:"confirm",command:nil,request:.confirmDraft)])
                return
            }
            if ["no","cancel","yes","yes send it"].contains(clean) {
                message = "Draft left unsent."
                showLocalReply(message,help:false)
                arm(); return
            }
        }
        if ["cancel task","cancel that","stop task"].contains(clean) {
            queuedUtterance = nil
            if busy { action?.cancel(); launcher.cancelLaunch() }
            message = "Task cancelled. Still listening."
            arm(); return
        }
        if busy {
            if action?.isCancelled == false, queuedUtterance == nil, FreeVoicePlan.canQueue(text) {
                queuedUtterance = text
                message = "Follow-up queued."
                if let note = SessionNote(.progress,message) { activity.update(.feedback(note)) }
            } else {
                showLocalReply("Still working. Repeat that when ready.",help:true)
            }
            arm(); return
        }
        if command == .help {
            message = "Open apps, search for a topic, select a visible result, ask about the screen, scroll, or cancel task."
            arm(); return
        }
        guard let steps = FreeVoicePlan.parse(text) else {
            message = "Didn't recognize that command. Still listening."
            if remote == nil { showLocalReply(message,help:true) }
            arm(); return
        }
        runSteps(steps)
    }

    private func runSteps(_ steps: [FreeVoicePlan.Step]) {
        lastEvent = "Recognized command"
        let hasLocal = steps.contains { $0.request != nil }
        busy = true
        let generationID = generation
        message = hasLocal ? "Checking the screen…" : "Working…"
        if let note = SessionNote(.progress,message) { activity.update(.feedback(note)) }
        // Leave an in-progress utterance intact when draining the queue.
        if recognition == nil { arm() }
        guard active, generation == generationID else { return }
        action = Task(priority:.userInitiated) { [weak self] in
            guard let self else { return }
            do {
                var response = ""
                for step in steps {
                    try Task.checkCancellation()
                    if let client = self.remote {
                        response = try await self.desktopStep(step,client:client)
                    } else if let command = step.command {
                        response = try await self.execute(command,id:generationID)
                        if case .launch(let app) = command {
                            self.lastApp = app
                            self.lastTask = "Opened " + app.displayName
                        } else if command == .home {
                            self.lastApp = nil; self.lastTask = ""
                        }
                    } else if let task = step.request {
                        response = try await self.runLocal(task,spoken:step.text,id:generationID)
                        switch task {
                        case .draft, .sendDraft, .confirmDraft: self.lastTask = ""
                        default: self.lastTask = String(step.text.prefix(160)) + " — " + String(response.prefix(100))
                        }
                    }
                    self.freshAfter = Date()
                }
                try Task.checkCancellation()
                guard self.active, self.generation == generationID else { return }
                self.lastEvent = "Action finished"
                self.message = response
                self.activity.performedAction()
                if hasLocal { self.showLocalReply(response,help:false) }
                else if let note = SessionNote(.done,response) { self.activity.update(.feedback(note)) }
            } catch {
                guard self.active, self.generation == generationID else { return }
                self.message = Task.isCancelled ? "Task cancelled. Still listening." :
                    ((error as? GlideError)?.localizedDescription ?? "Local AI couldn't finish. Try a simpler request. Still listening.")
                self.lastEvent = "Action stopped"
                self.pendingSend = nil; self.confirmedSend = nil
                self.queuedUtterance = nil
                self.showLocalReply(self.message,help:true)
            }
            guard self.active, self.generation == generationID else { return }
            self.freshAfter = Date()
            self.busy = false
            self.action = nil
            // Don't interrupt a follow-up already being recognized.
            if self.pendingSend != nil { self.queuedUtterance = nil }
            if let next = self.queuedUtterance {
                self.queuedUtterance = nil
                if let plan = FreeVoicePlan.parse(next) { self.runSteps(plan) }
            } else if self.recognition == nil { self.arm() }
        }
    }

    private func showLocalReply(_ text: String,help: Bool) {
        guard remote == nil else { return }
        guard let note = SessionNote(help ? .help : .reply,String(text.prefix(450))) else { return }
        let hidden = UserDefaults.standard.bool(forKey:"replies.private")
        _ = activity.requestReply(note.islandPreview(hidden:hidden),hidden:hidden)
    }

    /// Observe → plan one action → validate current screen → execute → observe.
    /// No model output can create a raw URL, key command, send, or delete event.
    private func runLocal(_ request: LocalVoiceRequest,spoken: String,id: UUID) async throws -> String {
        // Deterministic search steps can run even if the model is unavailable.
        guard let model, let device = model.session else { throw GlideError("Phone screen unavailable.") }
        let deadline = ContinuousClock.now.advanced(by:.seconds(40))
        var after = freshAfter
        var searchQuery: String?
        var readOnly = false
        var likeOnly = false
        switch request {
        case .draft, .sendDraft, .confirmDraft:
            return try await messages(request,id:id)
        case .search(let query,let app):
            searchQuery = query
            let target = app ?? lastApp ?? .safari
            guard LocalVoiceRequest.searchApps.contains(target) else {
                throw GlideError("Open a browser, TikTok, Instagram or YouTube first.")
            }
            if lastApp != target || !model.backgrounded {
                _ = try await freshLocalFrame(model,after:after,id:id,deviceOK:{ model.session?.id == device.id },outside:false)
                _ = try await execute(.launch(target),id:id)
                lastApp = target
                after = Date()
            }
        case .navigate:
            guard let app = lastApp, LocalVoiceRequest.searchApps.contains(app), model.backgrounded else {
                throw GlideError("Open a supported app first, then ask to select a visible result.")
            }
        case .question:
            readOnly = true
        case .likeCurrentVideo:
            guard let app = lastApp, [.tiktok,.instagram,.youtube].contains(app), model.backgrounded else {
                throw GlideError("Open a video in TikTok, Instagram or YouTube first.")
            }
            likeOnly = true
        }

        var focused = false
        var typed = false
        var submitted = false
        var history: [String] = []
        var lastTap: (Double,Double)?
        for _ in 0..<8 {
            try Task.checkCancellation()
            guard ContinuousClock.now < deadline else { throw GlideError("Task took too long. Still listening; try again.") }
            let frame = try await freshLocalFrame(model,after:after,id:id,deviceOK:{model.session?.id == device.id},outside:true)
            let screen = try await LocalScreen.inspect(frame.image)
            try Task.checkCancellation()
            guard !screen.lockedOrSensitive else { throw GlideError("This screen needs your manual attention.") }
            let progress = "App previously opened: " + (lastApp?.displayName ?? "unknown") +
                ". Search query: " + (searchQuery ?? "none") +
                ". Search target previously tapped: \(focused). Query typed: \(typed). Search submitted: \(submitted). " +
                "Question only: \(readOnly). Executed steps: " + history.joined(separator:", ")
            // A unique, clearly labeled search field or keyboard action can
            // skip model inference. The same fresh-screen guards apply.
            let decision: LocalVoiceDecision
            let tik = lastApp == .tiktok
            if tik, searchQuery != nil, !focused, !typed,
               screen.labels.contains(where:{$0.y < 0.19 && $0.x > 0.76 && $0.text.lowercased() == "search"}),
               screen.labels.contains(where:{$0.y > 0.68 && ["space","return","search","123"].contains($0.text.lowercased())}) {
                focused = true
            }
            let controls = tik && !focused ? LocalControls(frame.image) : nil
            if tik, let query = searchQuery, typed, !submitted,
               !screen.labels.contains(where:{$0.y < 0.25 && $0.text.lowercased().contains(query.lowercased())}), history.count < 5 {
                history.append("waiting for query")
                after = Date()
                try await Task.sleep(for:.milliseconds(95))
                continue
            }
            if likeOnly, let heart = controls?.find(.heart) {
                decision = LocalVoiceDecision(operation:"likeIcon",target:-1,x:heart.x,y:heart.y,reply:"")
            } else if searchQuery != nil, !focused, let lens = controls?.find(.lens) {
                decision = LocalVoiceDecision(operation:"searchIcon",target:-1,x:lens.x,y:lens.y,reply:"")
            } else if let query = searchQuery, !submitted,
               let quick = screen.fastSearchStep(query:query,focused:focused,typed:typed) {
                decision = quick
            } else {
                lastEvent = "Waiting for on-device AI"
                decision = try await planner.decide(request:spoken,history:lastTask,screen:screen,state:progress)
            }
            try Task.checkCancellation()
            guard ContinuousClock.now < deadline, active, generation == id, model.session?.id == device.id,
                  model.backgrounded, model.inputReady else { throw GlideError("Screen or session changed.") }
            let operation = decision.operation.trimmingCharacters(in:.whitespacesAndNewlines).lowercased()
            if likeOnly, operation != "likeicon" {
                throw GlideError("Couldn't identify an unliked heart on this video.")
            }
            if operation == "help" { throw GlideError("Couldn't identify the next safe step. Try naming the visible button.") }
            if operation == "answer" && readOnly {
                let answer = String(decision.reply.prefix(450)).trimmingCharacters(in:.whitespacesAndNewlines)
                guard !answer.isEmpty else { throw GlideError("Couldn't read the screen clearly.") }
                return answer
            }
            if operation == "done" {
                if searchQuery != nil && !submitted { throw GlideError("Search isn't complete. Try again.") }
                guard !readOnly, !history.isEmpty else { throw GlideError("No action was completed.") }
                return searchQuery == nil ? "Navigation finished. Check the screen." : "Search submitted. Check the results."
            }
            guard !readOnly else { throw GlideError("I can answer questions here, not perform that action.") }

            let width = frame.image.width, height = frame.image.height
            @MainActor func valid() -> Bool {
                guard self.active, self.generation == id, !Task.isCancelled, model.inputReady,
                      model.session?.id == device.id, model.backgrounded,
                      UIApplication.shared.isProtectedDataAvailable,
                      let current = model.latestFrame, current.metadata.orientation == .portrait,
                      current.image.width == width, current.image.height == height,
                      (0...1.5).contains(-current.metadata.receivedAt.timeIntervalSinceNow) else { return false }
                return true
            }
            guard valid(), let latest = model.latestFrame else { throw GlideError("Screen unavailable.") }
            // The model may have taken seconds. Recheck text and target against
            // the newest available screen instead of blindly tapping an old view.
            let current = try await LocalScreen.inspect(latest.image)
            guard valid(), !current.lockedOrSensitive, let latest = model.latestFrame else {
                throw GlideError("Screen changed. Try again.")
            }
            func matchingIcon(_ icon: LocalControls.Icon) -> Bool {
                guard tik, let first = controls?.find(icon), let fresh = LocalControls(latest.image)?.find(icon) else { return false }
                return abs(first.x-fresh.x)<0.015 && abs(first.y-fresh.y)<0.012 &&
                       abs(first.x-decision.x)<0.015 && abs(first.y-decision.y)<0.012
            }
            var inputs: [PhoneAction] = []
            switch operation {
            case "likeicon":
                guard likeOnly, decision.x.isFinite, decision.y.isFinite,
                      (0.76...0.975).contains(decision.x), (0.22...0.84).contains(decision.y),
                      matchingIcon(.heart) || screen.targetStillMatches(latest.image,x:decision.x,y:decision.y),
                      !current.labels.contains(where:{abs($0.x-decision.x)<0.055 && abs($0.y-decision.y)<0.026 && LocalVoicePolicy.risky($0.text)}) else {
                    throw GlideError("The heart changed or wasn't clearly visible.")
                }
                inputs = [.tap(x:decision.x,y:decision.y)]
            case "taplabel":
                guard screen.labels.indices.contains(decision.target) else { throw GlideError("No visible target.") }
                let label = screen.labels[decision.target]
                guard !LocalVoicePolicy.risky(label.text),
                      current.labels.contains(where:{
                          $0.text.caseInsensitiveCompare(label.text) == .orderedSame &&
                          abs($0.x-label.x) < 0.025 && abs($0.y-label.y) < 0.018
                      }),
                      screen.targetStillMatches(latest.image,x:label.x,y:label.y),
                      lastTap.map({ abs($0.0-label.x) > 0.025 || abs($0.1-label.y) > 0.025 }) ?? true else {
                    throw GlideError("Target changed or repeated. Try again.")
                }
                if let query = searchQuery {
                    guard !submitted, LocalVoicePolicy.isSearchTarget(label.text,query:query,typed:typed) else {
                        throw GlideError("Couldn't identify a search control.")
                    }
                    if typed { submitted = true } else { focused = true }
                }
                inputs = [.tap(x:label.x,y:label.y)]
                lastTap = (label.x,label.y)
                history.append(typed ? "selected search submit" : "tapped visible target")
            case "searchicon":
                guard searchQuery != nil, !typed, !submitted,
                      decision.x.isFinite,decision.y.isFinite,
                      (0.06...0.98).contains(decision.x),
                      ((0.055...0.24).contains(decision.y) || (0.84...0.93).contains(decision.y)),
                      matchingIcon(.lens) || screen.targetStillMatches(latest.image,x:decision.x,y:decision.y),
                      lastTap.map({abs($0.0-decision.x)>0.025 || abs($0.1-decision.y)>0.025}) ?? true else {
                    throw GlideError("Search icon unavailable.")
                }
                // Never use an icon point over a recognized unrelated label.
                guard !current.labels.contains(where:{abs($0.x-decision.x)<0.08 && abs($0.y-decision.y)<0.035 &&
                    LocalVoicePolicy.risky($0.text)}) else { throw GlideError("Search icon is ambiguous.") }
                inputs = [.tap(x:decision.x,y:decision.y)]
                focused = true; lastTap = (decision.x,decision.y); history.append("opened visible search icon")
            case "typequery":
                guard let query = searchQuery, focused, !typed, !submitted,
                      let chunks = LocalVoicePolicy.queryChunks(query) else {
                    throw GlideError("Open and focus the search field first.")
                }
                // Require stable evidence near a search field or visible keyboard.
                guard current.labels.contains(where:{LocalVoicePolicy.isSearchTarget($0.text,query:query,typed:false)}) ||
                      current.labels.filter({$0.y > 0.65 && $0.text.count == 1}).count >= 5 else {
                    throw GlideError("Search field isn't clearly visible.")
                }
                inputs = chunks.map(PhoneAction.typeText)
                typed = true; lastTap = nil; history.append("typed requested query")
            case "scrolldown","scrollup":
                guard searchQuery == nil else { throw GlideError("Search control isn't visible.") }
                let dy = operation == "scrolldown" ? -20.0 : 20.0
                var cursor = GlideCursor(width:width,height:height)
                guard let input = try cursor.decode(["type":"computer.scroll","dy":dy]) else { throw GlideError("Scroll unavailable.") }
                inputs = [input]; lastTap = nil; history.append("scrolled")
            default: throw GlideError("Local AI returned an unsupported action.")
            }
            guard inputs.allSatisfy({$0.inputValidationError == nil}), valid() else { throw GlideError("Action unavailable.") }
            for input in inputs {
                try await PhoneInputDelivery.deliver(input,settleVertical:true,contextIsValid:valid,send:{ event in
                    try await device.command(CellUseRuntime.nativeCommand(event,width:width,height:height))
                })
            }
            after = Date()
            activity.performedAction()
            if likeOnly { return "Tapped the visible Like button. Check the video." }
            if submitted { return "Search submitted. Check the results." }
            planner.prepare()
            // Wait for post-input frames, not a guessed fixed app-load time.
            try await Task.sleep(for:.milliseconds(140))
        }
        throw GlideError("Reached the task step limit. Still listening.")
    }

    // Sending is a separate, single-use voice flow. Never accept a model
    // decision, a partial transcript, or a queued action as confirmation.
    private func messages(_ request: LocalVoiceRequest,id:UUID) async throws -> String {
        guard let model, let device = model.session else { throw GlideError("Phone disconnected.") }
        let approval = confirmedSend
        confirmedSend = nil
        var name: String?
        var body: String?
        if case .draft(let person,let text) = request {
            name = person; body = text
            if lastApp != .messages || !model.backgrounded {
                _ = try await execute(.launch(.messages),id:id)
                lastApp = .messages
                freshAfter = Date()
                try await Task.sleep(for:.milliseconds(420))
            }
        }
        guard lastApp == .messages else { throw GlideError("Say open Messages and choose a conversation first.") }
        @MainActor func valid() -> Bool {
            self.active && self.generation == id && !Task.isCancelled && model.backgrounded &&
            model.session?.id == device.id && model.inputReady && UIApplication.shared.isProtectedDataAvailable
        }
        var selected = false, typed = false
        for _ in 0..<5 {
            let frame = try await freshLocalFrame(model,after:freshAfter,id:id,deviceOK:{model.session?.id == device.id},outside:true)
            let screen = try await LocalScreen.inspect(frame.image,desktop:true)
            guard valid(), !screen.lockedOrSensitive, let latest = model.latestFrame,
                  -latest.metadata.receivedAt.timeIntervalSinceNow < 1 else { throw GlideError("Check the conversation before continuing.") }
            let labels = screen.labels
            func normal(_ text:String) -> String {
                text.lowercased().trimmingCharacters(in:CharacterSet(charactersIn:" ›>"))
            }
            let headers = labels.filter { $0.y > 0.065 && $0.y < 0.205 && abs($0.x-0.5)<0.14 && !["messages","imessage","today","edit"].contains(normal($0.text)) && $0.text.contains(where:{$0.isLetter}) }
            var inputs: [PhoneAction] = []
            if let name, !selected, labels.contains(where:{ normal($0.text) == "messages" && $0.y < 0.24 }) {
                let matches = labels.filter { normal($0.text) == normal(name) && $0.y > 0.15 && $0.x < 0.7 }
                guard matches.count == 1, let row = matches.first, screen.targetStillMatches(latest.image,x:row.x,y:row.y) else {
                    throw GlideError("Open the intended conversation. I need one exact visible name.")
                }
                selected = true
                inputs = [.tap(x:row.x,y:row.y)]
            } else {
                guard headers.count == 1, let header = headers.first, name.map({normal($0) == normal(header.text)}) ?? true,
                      screen.targetStillMatches(latest.image,x:header.x,y:header.y) else {
                    throw GlideError("Couldn't verify the name at the top of Messages. Open that chat first.")
                }
                if let body, !typed {
                    let fields = labels.filter { $0.y > 0.36 && $0.x < 0.65 && ["imessage","text message","text message • sms","text message • rcs"].contains(normal($0.text)) }
                    guard fields.count == 1, let field = fields.first, let chunks = LocalVoicePolicy.queryChunks(body),
                          screen.targetStillMatches(latest.image,x:field.x,y:field.y) else { throw GlideError("I need an empty Messages field.") }
                    try await device.command(CellUseRuntime.nativeCommand(.tap(x:field.x,y:field.y),width:frame.image.width,height:frame.image.height))
                    try await Task.sleep(for:.milliseconds(350))
                    let focused = try await freshLocalFrame(model,after:frame.metadata.receivedAt,id:id,deviceOK:{model.session?.id == device.id},outside:true)
                    let check = try await LocalScreen.inspect(focused.image,desktop:true)
                    guard valid(), !check.lockedOrSensitive, check.labels.contains(where:{normal($0.text) == normal(header.text) && $0.y < 0.205}),
                          check.labels.contains(where:{normal($0.text) == normal(field.text) && $0.y > 0.35}) else { throw GlideError("Conversation changed. Draft stopped.") }
                    inputs = chunks.map(PhoneAction.typeText)
                    typed = true
                } else {
                    guard let arrow = LocalControls(frame.image)?.find(.send),
                          let now = LocalControls(latest.image)?.find(.send),
                          abs(arrow.x-now.x)<0.01, abs(arrow.y-now.y)<0.01 else { throw GlideError("I can't verify the Messages send arrow. Draft left unsent.") }
                    let lines = labels.filter { abs($0.y-arrow.y)<0.022 && $0.x > 0.14 && $0.x < arrow.x-0.055 }
                    guard lines.count == 1, let line = lines.first, body.map({normal($0) == normal(line.text)}) ?? true,
                          screen.targetStillMatches(latest.image,x:line.x,y:line.y) else { throw GlideError("I need a clear, single-line draft. Nothing sent.") }
                    if request == .confirmDraft {
                        guard let approval, approval.until > Date(), approval.name == header.text, approval.body == line.text, valid() else {
                            throw GlideError("Draft or recipient changed. Nothing sent.")
                        }
                        try await device.command(CellUseRuntime.nativeCommand(.tap(x:now.x,y:now.y),width:frame.image.width,height:frame.image.height))
                        return "Tapped Send once. Check delivery in Messages."
                    }
                    pendingSend = (header.text,line.text,Date().addingTimeInterval(12))
                    return "Send to " + header.text + "? Say yes or no."
                }
            }
            for input in inputs {
                guard valid(), input.inputValidationError == nil else { throw GlideError("Draft stopped.") }
                try await PhoneInputDelivery.deliver(input,settleVertical:true,contextIsValid:valid,send:{ event in
                    try await device.command(CellUseRuntime.nativeCommand(event,width:frame.image.width,height:frame.image.height))
                })
            }
            freshAfter = Date()
            try await Task.sleep(for:.milliseconds(375))
        }
        throw GlideError("Check Messages. Nothing sent.")
    }

    private func freshLocalFrame(_ model: ProbeModel,after: Date,id: UUID,deviceOK: () -> Bool,outside: Bool) async throws -> RemoteDisplayFrame {
        let until = ContinuousClock.now.advanced(by:.seconds(3))
        repeat {
            try Task.checkCancellation()
            guard active, generation == id, deviceOK(), UIApplication.shared.isProtectedDataAvailable else {
                throw GlideError("Phone session changed.")
            }
            if (!outside || model.backgrounded), model.inputReady,
               let frame = model.latestFrame, frame.metadata.orientation == .portrait,
               frame.metadata.receivedAt > after, (0...1.5).contains(-frame.metadata.receivedAt.timeIntervalSinceNow) {
                return frame
            }
            try await Task.sleep(for:.milliseconds(35))
        } while ContinuousClock.now < until
        throw GlideError("Wait for a fresh upright screen, then repeat your command.")
    }

    private func execute(_ command: FreeCommand,id: UUID) async throws -> String {
        guard let model, let device = model.session else {
            throw GlideError("Phone screen unavailable.")
        }
        let frame = try await freshLocalFrame(model,after:freshAfter,id:id,deviceOK:{ model.session?.id == device.id },outside:false)
        let width = frame.image.width, height = frame.image.height
        let outside = model.backgrounded
        @MainActor func valid() -> Bool {
            guard active, generation == id, !Task.isCancelled, model.inputReady,
                  model.session?.id == device.id,
                  UIApplication.shared.isProtectedDataAvailable,
                  let current = model.latestFrame, current.metadata.orientation == .portrait,
                  current.image.width == width, current.image.height == height,
                  (0...1.5).contains(-current.metadata.receivedAt.timeIntervalSinceNow) else { return false }
            if case .launch = command { return true }
            return model.backgrounded == outside
        }
        try Task.checkCancellation()
        guard valid(), frame.metadata.receivedAt > freshAfter else {
            throw GlideError("Wait for a fresh upright screen and repeat the command.")
        }
        switch command {
        case .launch(let app):
            guard app.permitted(disabled:UserDefaults.standard.bool(forKey:"launch.disabled"),
                                routineEnabled:false,outside:outside,attempted:[]) else { throw GlideError("Direct launches are disabled in Settings.") }
            let (ok,_) = try await launcher.openApp(app,valid:valid)
            guard ok else { throw GlideError("Couldn't launch that app. Check it's installed and phone control is ready.") }
            return "Launch requested: \(app.displayName)."
        case .home:
            try await device.command(.buttonTap(.home))
            return "Home requested."
        case .screenshot:
            try await PhoneScreenshot.save(frame.image)
            return "Screenshot saved to Photos."
        case .level(let level):
            return try await PhoneLevelControl.apply(level,allowed:valid,tapVolume:{ direction in
                try await device.command(.buttonTap(direction == .up ? .volumeUp : .volumeDown))
            })
        case .scroll, .edit:
            guard outside else { throw GlideError("Open the target app first.") }
            let input: PhoneAction
            let page: Bool
            if case .scroll(let dy) = command {
                let videoApp = lastApp == .tiktok || lastApp == .instagram
                let amount = videoApp ? (dy < 0 ? -24.0 : 24.0) : dy
                var cursor = GlideCursor(width:width,height:height)
                guard let decoded = try cursor.decode(["type":"computer.scroll","dy":amount]) else { throw GlideError("Scroll unavailable.") }
                input = decoded; page = abs(amount) == 24
            } else if case .edit(let edit) = command { input = edit; page = false }
            else { throw GlideError("Unsupported command.") }
            try await PhoneInputDelivery.deliver(input,settleVertical:true,videoPage:page,contextIsValid:valid,send:{ event in
                try await device.command(CellUseRuntime.nativeCommand(event,width:width,height:height))
            })
            return "Command delivered."
        case .stop, .help: return ""
        }
    }

    func background(_ value: Bool) { activity.setBackgrounded(value) }

    func stop(_ reason: String = "Free session ended.") {
        guard active else { return }
        pendingSend = nil; confirmedSend = nil
        active = false; busy = false; closing = true; message = reason
        generation = UUID(); utterance = UUID()
        timer?.cancel(); timer = nil
        heartbeat?.cancel(); heartbeat = nil
        let desktop = remote
        remote = nil; preview = nil
        let pending = action; pending?.cancel(); action = nil
        launcher.cancelLaunch()
        planner.reset(); lastTask = ""; lastApp = nil; queuedUtterance = nil
        pipe.replace(nil); recognition?.cancel(); recognition = nil; recognizer = nil
        if let engine { engine.stop(); engine.inputNode.removeTap(onBus:0) }
        engine = nil
        for observer in observers { NotificationCenter.default.removeObserver(observer) }
        observers.removeAll()
        if desktop == nil { activity.end() }
        if audioActivated {
            try? AVAudioSession.sharedInstance().setActive(false,options:.notifyOthersOnDeactivation)
            audioActivated = false
        }
        let model = self.model
        if frameStream != nil { model?.liveFrameSignal?.finish(); model?.liveFrameSignal = nil }
        frameStream = nil
        self.model = nil
        Task {
            await desktop?.stop()
            await pending?.value
            if let model, !model.closing { await model.stop() }
            closing = false
        }
    }
}
