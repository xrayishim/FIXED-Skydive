import AVFoundation
import Foundation
import UIKit
import CellUse
import CoreFoundation
@preconcurrency import WebRTC

private final class PCEvents: NSObject, RTCDataChannelDelegate {
    let stream: AsyncStream<Data>
    private let sink: AsyncStream<Data>.Continuation
    override init() {
        (stream,sink) = AsyncStream.makeStream(of:Data.self,bufferingPolicy:.bufferingOldest(64))
        super.init()
    }
    func dataChannelDidChangeState(_ dataChannel: RTCDataChannel) {
        if dataChannel.readyState == .closed { sink.finish() }
    }
    func dataChannel(_ dataChannel: RTCDataChannel, didReceiveMessageWith buffer: RTCDataBuffer) {
        guard buffer.data.count <= 128_000 else { sink.finish(); return }
        if case .dropped = sink.yield(buffer.data) { sink.finish() }
    }
    func finish() { sink.finish() }
}

// A separate, foreground-only desktop mode; no changes to Phone control.
@MainActor @Observable final class PCVoiceSession {
    private(set) var active = false
    private(set) var connected = false
    private(set) var status = "Pair a PC to begin."
    private(set) var preview: UIImage?
    private var client: PCTransport?
    private var run: Task<Void,Never>?
    private var pump: Task<Void,Never>?
    private var peer: RTCPeerConnection?
    private var channel: RTCDataChannel?
    private var listener: PCEvents?
    private var audio: SkydiveAudio?
    private var microphone: RTCAudioTrack?
    private var factory: RTCPeerConnectionFactory?
    private var source: RTCVideoSource?
    private var capturer: RTCVideoCapturer?
    private var renderer: SkydiveRenderer?
    private var width = 0
    private var height = 0
    private var frameID: String?
    private var frameTime = -Double.infinity
    private var origin = 0.0
    private static let ssl: Void = { RTCInitializeSSL() }()
    private var busy = false
    private var fetching = false
    private var checking = false
    private var cursor: CGPoint?
    private var dragFrom: CGPoint?
    private var receipts: [String:[String:Any]] = [:]
    private var generation = UUID()

    func start(_ pairing: PCPairing, account: GlideAccount) {
        guard !active, account.signedIn else { return }
        let id = UUID(); generation = id
        active = true; status = "Connecting to your PC…"
        origin = ProcessInfo.processInfo.systemUptime
        frameTime = -.infinity; cursor = nil; dragFrom = nil
        receipts.removeAll(); busy = false; fetching = false; checking = false
        let remote = PCTransport(pairing); client = remote
        run = Task {
            do {
                try Task.checkCancellation()
                try await remote.start()
                try Task.checkCancellation()
                var first: PCFrame?
                for _ in 0..<20 {
                    first = try await remote.frame()
                    if first != nil { break }
                    try await Task.sleep(for:.milliseconds(200))
                }
                guard let first else { throw GlideError("PC screen is not ready.") }
                guard await AVAudioApplication.requestRecordPermission() else { throw GlideError("Allow microphone access.") }
                try Task.checkCancellation()
                width = first.image.width; height = first.image.height
                try await connect(account,id:id)
            } catch {
                if generation == id { stop(error.localizedDescription) }
            }
        }
    }

    func stop(_ reason: String = "Session stopped.") {
        generation = UUID()
        active = false; connected = false; status = reason
        run?.cancel(); pump?.cancel(); run = nil; pump = nil
        microphone?.isEnabled = false; microphone = nil
        audio?.stopCapture(); audio = nil
        listener?.finish(); listener = nil
        channel?.delegate = nil; channel?.close(); channel = nil
        peer?.close(); peer = nil; factory = nil; source = nil; capturer = nil; renderer = nil
        frameID = nil; preview = nil; cursor = nil; dragFrom = nil
        let remote = client; client = nil
        Task { await remote?.stop() }
        try? AVAudioSession.sharedInstance().setActive(false,options:.notifyOthersOnDeactivation)
    }

    private func connect(_ account: GlideAccount, id: UUID) async throws {
        try Task.checkCancellation()
        let session = AVAudioSession.sharedInstance()
        try session.setCategory(.playAndRecord,mode:.default,options:[.defaultToSpeaker,.allowBluetoothHFP,.mixWithOthers])
        try session.setActive(true)
        _ = Self.ssl
        let io = SkydiveAudio(); audio = io
        let f = RTCPeerConnectionFactory(encoderFactory:RTCDefaultVideoEncoderFactory(),
            decoderFactory:RTCDefaultVideoDecoderFactory(),audioDevice:io)
        factory = f
        let config = RTCConfiguration(); config.sdpSemantics = .unifiedPlan
        let constraints = RTCMediaConstraints(mandatoryConstraints:nil,optionalConstraints:nil)
        guard let pc = f.peerConnection(with:config,constraints:constraints,delegate:nil) else { throw GlideError("WebRTC unavailable.") }
        peer = pc
        let mic = f.audioTrack(withTrackId:"mic"); mic.isEnabled = false; microphone = mic
        let videoSource = f.videoSource(forScreenCast:true); source = videoSource
        capturer = RTCVideoCapturer(delegate:videoSource)
        renderer = SkydiveRenderer(width:width,height:height)
        let screen = f.videoTrack(with:videoSource,trackId:"screen")
        let send = RTCRtpTransceiverInit(); send.direction = .sendOnly
        guard pc.add(mic,streamIds:["glide"]) != nil, pc.addTransceiver(with:screen,init:send) != nil else { throw GlideError("Media tracks unavailable.") }
        let dc = RTCDataChannelConfiguration(); dc.isNegotiated = true; dc.channelId = 0; dc.isOrdered = true
        guard let data = pc.dataChannel(forLabel:"",configuration:dc) else { throw GlideError("Command channel unavailable.") }
        channel = data
        let events = PCEvents(); listener = events; data.delegate = events
        let offer = try await pc.offer(for:constraints)
        try Task.checkCancellation()
        try await pc.setLocalDescription(offer)
        for _ in 0..<150 where pc.iceGatheringState != .complete { try await Task.sleep(for:.milliseconds(20)) }
        let answer = try await account.answer(pc.localDescription?.sdp ?? offer.sdp,width:width,height:height,pairedLaunchAvailable:false,desktop:true)
        try Task.checkCancellation()
        try await pc.setRemoteDescription(RTCSessionDescription(type:.answer,sdp:answer))
        for _ in 0..<750 where data.readyState != .open { try await Task.sleep(for:.milliseconds(20)) }
        guard data.readyState == .open, generation == id else { throw GlideError("Could not connect to voice service.") }
        try await publish(id:id)
        try Task.checkCancellation()
        mic.isEnabled = true
        guard io.startCapture() else { throw GlideError("Microphone could not start.") }
        connected = true; status = "Listening • PC screen shared"
        pump = Task {
            while !Task.isCancelled && generation == id {
                do {
                    if !busy && !fetching {
                        fetching = true
                        defer { if generation == id { fetching = false } }
                        try await publish(id:id)
                    }
                    try await Task.sleep(for:.milliseconds(175))
                } catch {
                    if generation == id { stop(error.localizedDescription) }
                    return
                }
            }
        }
        for await bytes in events.stream {
            try Task.checkCancellation()
            try await receive(bytes,id:id)
        }
        if generation == id { stop("Voice channel closed.") }
    }

    private func publish(id: UUID) async throws {
        guard let client, let renderer, let source, let capturer else { throw GlideError("Screen connection ended.") }
        guard let frame = try await client.frame() else { throw GlideError("PC screen not ready.") }
        try Task.checkCancellation()
        guard generation == id, frame.image.width == width, frame.image.height == height else { throw GlideError("PC resolution changed. Restart session.") }
        guard let rendered = await renderer.prepare(frame.image,time:Date(),compareWith:nil) else { throw GlideError("PC image conversion failed.") }
        try Task.checkCancellation()
        guard generation == id, active else { throw CancellationError() }
        let rtc = RTCVideoFrame(buffer:RTCCVPixelBuffer(pixelBuffer:rendered.buffer),rotation:._0,timeStampNs:Int64(ProcessInfo.processInfo.systemUptime*1e9))
        source.capturer(capturer,didCapture:rtc)
        preview = UIImage(cgImage:frame.image)
        frameID = frame.id; frameTime = ProcessInfo.processInfo.systemUptime
    }

    private func point(_ body: [String:Any]) -> CGPoint? {
        func axis(_ value: Any?, old: CGFloat?, limit: Int) -> CGFloat? {
            if value == nil { return old }
            let obj = value as? [String:Any]
            var n = value as? Double ?? obj?["absolute"] as? Double
            if let delta = obj?["relative"] as? Double, let old { n = Double(old) + delta }
            guard let n, n.isFinite, n >= 0, n < Double(limit) else { return nil }
            return CGFloat(n)
        }
        guard let x = axis(body["x"],old:cursor?.x,limit:width), let y = axis(body["y"],old:cursor?.y,limit:height) else { return nil }
        return CGPoint(x:x,y:y)
    }

    private func position(_ point: CGPoint) -> [String:Any] {
        ["x":Double(point.x)/Double(width),"y":Double(point.y)/Double(height)]
    }

    private func action(_ body: [String:Any]) throws -> [String:Any]? {
        let invalid = GlideError("Unsupported PC command.")
        if let mods = body["modifiers"] as? [String], !mods.isEmpty { throw invalid }
        switch body["type"] as? String {
        case "computer.move":
            guard let p = point(body) else { throw invalid }
            cursor = p; return nil
        case "computer.inspect","computer.sleep","computer.wait": return nil
        case "computer.click":
            guard let p = point(body), dragFrom == nil else { throw invalid }
            cursor = p
            var a = position(p); a["kind"] = "click"
            a["button"] = body["button"] as? String ?? "left"
            a["count"] = (body["count"] ?? body["clicks"]) as? Int ?? 1
            return a
        case "computer.hold","computer.drag":
            let from = body["from"] as? [String:Any]
            guard let a = point(from ?? [:]) else { throw invalid }
            let end = body["to"] as? [String:Any] ?? body
            cursor = a
            if end["x"] == nil && end["y"] == nil { dragFrom = a; return nil }
            guard let b = point(end) else { throw invalid }
            cursor = b; dragFrom = nil
            var cmd = position(a); cmd["kind"] = "drag"; cmd["toX"] = Double(b.x)/Double(width); cmd["toY"] = Double(b.y)/Double(height)
            return cmd
        case "computer.release":
            guard let a = dragFrom, let b = cursor else { throw invalid }
            dragFrom = nil
            var cmd = position(a);cmd["kind"] = "drag";cmd["toX"] = Double(b.x)/Double(width);cmd["toY"] = Double(b.y)/Double(height)
            return cmd
        case "computer.scroll":
            guard let dy = (body["dy"] ?? body["delta_y"] ?? body["y"]) as? Double, dy.isFinite, dy != 0 else { throw invalid }
            let p = cursor ?? CGPoint(x:CGFloat(width)/2,y:CGFloat(height)/2)
            var a = position(p); a["kind"] = "scroll"; a["steps"] = (dy < 0 ? -1 : 1)*Int(min(12,max(1,abs(dy))))
            return a
        case "computer.text":
            guard let value = body["text"] as? String, !value.hasPrefix("[[skydive:") else { throw invalid }
            return ["kind":"text","text":value]
        case "computer.press":
            if let c = body["character"] as? String, c.count == 1 { return ["kind":"text","text":c] }
            guard let key = body["key"] as? String else { throw invalid }
            let k = key.lowercased()
            if k.count == 1 { return ["kind":"text","text":k] }
            return ["kind":"key","key":["super":"win","meta":"win","windows":"win","arrowup":"up","arrowdown":"down","arrowleft":"left","arrowright":"right"][k] ?? k]
        case "computer.hotkey":
            guard let keys = body["keys"] as? [String] else { throw invalid }
            return ["kind":"hotkey","keys":keys.map { $0.lowercased() == "cmd" ? "ctrl" : $0.lowercased() }]
        default: throw invalid
        }
    }

    private func receive(_ bytes: Data,id: UUID) async throws {
        guard let event = try JSONSerialization.jsonObject(with:bytes) as? [String:Any] else { return }
        if let progress = SessionNote.label(event) { if !checking { status = progress.text }; return }
        switch event["type"] as? String {
        case "computer.safety.started": checking = true; dragFrom = nil; return
        case "computer.safety.finished":
            guard event["outcome"] as? String != "blocked" else { throw GlideError("Voice service blocked the action.") }
            checking = false; return
        case "error","session.closed": throw GlideError("Voice service ended the session.")
        case "computer.commands": break
        default: return
        }
        busy = true
        defer { if generation == id { busy = false } }
        while fetching { try await Task.sleep(for:.milliseconds(15)) }
        let updates = (event["updates"] as? [[String:Any]] ?? []).filter { $0["op"] as? String == "ready" }
        // Prioritize provider confirmation over every action in its batch.
        if updates.contains(where: { ($0["command"] as? [String:Any])?["type"] as? String == "computer.confirm" }) {
            throw GlideError("Service confirmation required. No action was approved; finish manually on the PC.")
        }
        if updates.contains(where: { ($0["command"] as? [String:Any])?["type"] as? String == "computer.hangup" }) {
            stop(); return
        }
        var results = [[String:Any]]()
        var acted = false
        for item in updates {
            try Task.checkCancellation()
            guard generation == id, active, let commandID = item["command_id"] as? String,
                  let body = item["command"] as? [String:Any] else { continue }
            if let old = receipts[commandID] { results.append(old); continue }
            let kind = body["type"] as? String
            var result: [String:Any] = ["command_id":commandID,"status":"succeeded"]
            do {
                if let note = SessionNote.ink(body) { status = note.text }
                else if kind == "computer.annotations.clear" { status = "Listening • PC screen shared" }
                else {
                    guard !checking, !acted, let client, let frameID, ProcessInfo.processInfo.systemUptime-frameTime < 2.5 else { throw GlideError("Wait for a fresh PC screen.") }
                    if let input = try action(body) {
                        acted = true
                        try await client.send(input,frame:frameID)
                        try await Task.sleep(for:.milliseconds(250))
                        try await publish(id:id)
                    }
                }
            } catch {
                try Task.checkCancellation()
                result["status"] = "failed"; result["code"] = "execution_failed"
                dragFrom = nil; status = "PC action unavailable. Verify the screen."
                if acted { try await publish(id:id) }
            }
            result["timestamp"] = Int((ProcessInfo.processInfo.systemUptime-origin)*1e6)
            receipts[commandID] = result; results.append(result)
            if receipts.count > 2048 { throw GlideError("Session command limit reached. Start a new session.") }
        }
        if !results.isEmpty {
            let reply: [String:Any] = ["type":"computer.command.results","event_id":UUID().uuidString,"results":results,"held_modifiers":[String]()]
            guard channel?.sendData(RTCDataBuffer(data:try JSONSerialization.data(withJSONObject:reply),isBinary:false)) == true else { throw GlideError("Command channel closed.") }
        }
    }
}
