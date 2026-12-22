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
    private var partialAt = 0.0
    private var beganAt = 0.0
    private var endingAt: Double?
    private var freshAfter = Date.distantPast
    private var recognitionFailures = 0
    private var audioActivated = false
    @ObservationIgnored private var frameStream: AsyncStream<Void>?

    static let hint = "Say “open Spotify”, “next video”, or “stop session”."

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
        recognizer = local
        let audio = AVAudioSession.sharedInstance()
        do {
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
            message = Self.hint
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
        request.contextualStrings = ["next video", "scroll down", "scroll up", "take a screenshot", "stop session", "go home"] + QuickLaunch.directApps.map { "open " + $0.displayName }
        pipe.replace(request)
        recognition = recognizer.recognitionTask(with:request) { @Sendable [weak self] result,error in
            let transcript = result?.bestTranscription.formattedString
            let final = result?.isFinal == true
            let failed = error != nil
            Task { @MainActor in self?.received(transcript,final:final,failed:failed,id:id) }
        }
    }

    private func tick() {
        guard !busy else { return }
        let now = ProcessInfo.processInfo.systemUptime
        let timing = pipe.timing()
        if now - timing.buffer > 3 { stop("Microphone stopped receiving audio."); return }
        if let endingAt {
            if now - endingAt > 2 {
                // Never execute a speculative partial transcript.
                message = "Didn't catch that. " + Self.hint
                arm()
            }
            return
        }
        if FreeCommandEndpoint.shouldFinish(partial,stableFor:now - partialAt,quietFor:now - timing.loud) {
            endingAt = now
            pipe.replace(nil)
        } else if now - beganAt > 25 {
            // Bound recognition requests without restarting the engine or
            // executing an utterance clipped by the recognizer's time limit.
            arm()
        }
    }

    private func received(_ text: String?,final: Bool,failed: Bool,id: UUID) {
        guard active, !busy, utterance == id else { return }
        if let text, !text.isEmpty {
            if partial != text { partial = text; partialAt = ProcessInfo.processInfo.systemUptime }
        }
        if final, let text {
            recognitionFailures = 0
            utterance = UUID()
            pipe.replace(nil)
            recognition?.cancel(); recognition = nil
            guard let command = FreeCommand.parse(text) else { arm(); return }
            if command == .stop { stop(); return }
            if command == .help {
                message = "Open apps, home, screenshot, scroll, next video, volume, brightness, type short text, select all, backspace, or stop session."
                arm(); return
            }
            busy = true
            let id = generation
            action = Task { [weak self] in
                guard let self else { return }
                do {
                    let response = try await self.execute(command,id:id)
                    guard self.active, self.generation == id else { return }
                    self.message = response
                    self.activity.performedAction()
                } catch {
                    guard self.active, self.generation == id else { return }
                    self.message = error.localizedDescription
                }
                self.freshAfter = Date()
                self.busy = false
                self.arm()
            }
        } else if failed {
            recognitionFailures += 1
            if recognitionFailures >= 3 {
                stop("On-device speech recognition stopped. Try again in a moment.")
            } else { arm() }
        }
    }

    private func execute(_ command: FreeCommand,id: UUID) async throws -> String {
        guard let model, let device = model.session, let frame = model.latestFrame else {
            throw GlideError("Phone screen unavailable.")
        }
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
                var cursor = GlideCursor(width:width,height:height)
                guard let decoded = try cursor.decode(["type":"computer.scroll","dy":dy]) else { throw GlideError("Scroll unavailable.") }
                input = decoded; page = abs(dy) == 24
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
        active = false; busy = false; closing = true; message = reason
        generation = UUID(); utterance = UUID()
        timer?.cancel(); timer = nil
        let pending = action; pending?.cancel(); action = nil
        launcher.cancelLaunch()
        pipe.replace(nil); recognition?.cancel(); recognition = nil; recognizer = nil
        if let engine { engine.stop(); engine.inputNode.removeTap(onBus:0) }
        engine = nil
        for observer in observers { NotificationCenter.default.removeObserver(observer) }
        observers.removeAll()
        activity.end()
        if audioActivated {
            try? AVAudioSession.sharedInstance().setActive(false,options:.notifyOthersOnDeactivation)
            audioActivated = false
        }
        let model = self.model
        if frameStream != nil { model?.liveFrameSignal?.finish(); model?.liveFrameSignal = nil }
        frameStream = nil
        self.model = nil
        Task {
            await pending?.value
            if let model, !model.closing { await model.stop(preserveRelay:true) }
            closing = false
        }
    }
}
