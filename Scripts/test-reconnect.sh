#!/bin/bash
set -eu
# Starting a display stream has coincided with system-wide mic silence.
# Require explicit screenshots at every app-side client construction site.
calls=$(grep -h 'NativeSessionClient.deviceHubLive(' Examples/CellUseDemo/*.swift)
test -n "$calls"
if echo "$calls" | grep -vF 'NativeSessionClient.deviceHubLive(probeScreenshots: true)'; then
    echo "Unexpected screen transport" >&2
    exit 1
fi
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
# Compile the production coordinator against a deterministic phone and tunnel.
sed -e '/^import DeviceHub/d' -e '/^import NetworkExtension/d' -e 's/UserDefaults.standard/MockDefaults.shared/g' Examples/CellUseDemo/GlideReconnect.swift > "$tmp/reconnect.swift"
cat > "$tmp/test.swift" <<'SWIFT'
import Foundation
@MainActor final class MockDefaults {
    static let shared = MockDefaults()
    var values = [String:Any]()
    func string(forKey key:String) -> String? { values[key] as? String }
    func set(_ value:Any,forKey key:String) { values[key] = value }
}
struct DeviceSummary {
    struct ID: Equatable { let rawValue:String }
    enum State { case reachable, unavailable }
    let id:ID
    var reachability:State = .reachable
}
struct Frame {
    struct Metadata {
        enum Orientation { case portrait, landscape }
        var receivedAt = Date()
        var orientation = Orientation.portrait
    }
    var metadata = Metadata()
}
@MainActor final class ProbeModel {
    struct Agent { var active = false }
    var agentRun:Agent?
    var latestFrame:Frame?
    var hasSession = false, pairing = false, connecting = false, closing = false
    var initialized = false, backgrounded = false, canStart = true, discoveryActive = false
    var phoneReady:Bool { hasSession && latestFrame?.metadata.orientation == .portrait }
    var routeAvailable = true
    var hasExternalRoute:Bool { routeAvailable }
    var attemptedPairVerification = false
    var authenticatedTunnelTraffic = false
    var checks = 0
    var discoveryRestarts = 0
    var relayStops = 0
    var makeReachableOnRestart = false
    func refreshRouteDiagnostics() async {}
    func startWireGuard() -> Bool { checks += 1; return routeAvailable }
    var devices = [DeviceSummary(id:.init(rawValue:"one"))]
    var opened:String?
    var fail = false
    var stops = 0
    func stop(preserveRelay:Bool = false) async {
        stops += 1; if !preserveRelay { relayStops += 1 }; discoveryActive = false; hasSession = false; latestFrame = nil
    }
    func prepare() async { initialized = true }
    func startDiscovery() { discoveryActive = true }
    func restartPhoneDiscovery() async {
        discoveryRestarts += 1; discoveryActive = true
        if makeReachableOnRestart { devices[0].reachability = .reachable }
    }
    func connect(to device:DeviceSummary) {
        opened = device.id.rawValue
        if !fail { hasSession = true; latestFrame = Frame() }
    }
}
@main struct Test {
    @MainActor static func main() async throws {
        let offline = ProbeModel()
        offline.routeAvailable = false
        do { try await offline.restorePhone(); fatalError() } catch GlideReconnectError.tunnel {}
        precondition(offline.opened == nil && offline.checks == 1)
        let model = ProbeModel()
        try await model.restorePhone()
        precondition(model.opened == "one" && model.readyToStream)
        try await model.restorePhone()
        precondition(model.checks == 1)
        model.latestFrame = nil
        Task { @MainActor in model.latestFrame = Frame() }
        try await model.restorePhone()
        precondition(model.checks == 1)
        model.latestFrame?.metadata.receivedAt = .distantPast
        model.devices.insert(.init(id:.init(rawValue:"two")),at:0)
        try await model.restorePhone()
        precondition(model.checks == 2 && model.opened == "one")
        precondition(model.relayStops == 0) // reconnect only the phone, not WireGuard
        await model.stop()
        precondition(model.relayStops == 1)
        model.opened = nil
        model.devices.removeLast()
        do { try await model.restorePhone(); fatalError() } catch GlideReconnectError.choose {}
        precondition(model.opened == nil)
        MockDefaults.shared.values = [:]
        model.devices.append(.init(id:.init(rawValue:"three")))
        do { try await model.restorePhone(); fatalError() } catch GlideReconnectError.choose {}
        model.devices.removeLast()
        model.devices[0].reachability = .unavailable
        let task = Task { try await model.restorePhone() }
        try await Task.sleep(for:.milliseconds(70))
        task.cancel()
        do { try await task.value; fatalError() } catch is CancellationError {}
        precondition(model.opened == nil)
        model.devices[0].reachability = .reachable
        model.fail = true
        do { try await model.restorePhone(); fatalError() } catch GlideReconnectError.unavailable {}
        model.devices = []
        do { try await model.restorePhone(); fatalError() } catch GlideReconnectError.pairing {}
        let idle = ProbeModel()
        idle.initialized = true
        idle.discoveryActive = false
        try await idle.restorePhone()
        precondition(idle.stops == 0 && idle.readyToStream)
        await idle.stop()
        try await idle.restorePhone()
        precondition(idle.readyToStream && idle.opened == "one")
        let discovered = ProbeModel()
        discovered.initialized = true
        discovered.discoveryActive = true
        try await discovered.restorePhone()
        precondition(discovered.relayStops == 0 && discovered.stops == 0 && discovered.discoveryRestarts == 1)
        let retry = ProbeModel()
        retry.initialized = true
        retry.discoveryActive = true
        retry.devices[0].reachability = .unavailable
        retry.makeReachableOnRestart = true
        try await retry.waitForPhone(retry.devices[0],discoveryRetryAfter:.milliseconds(30),discoveryTimeout:.milliseconds(300),timeout:.seconds(1))
        precondition(retry.discoveryRestarts == 1 && retry.readyToStream && retry.relayStops == 0)
        let handshake = ProbeModel()
        handshake.discoveryActive = true
        handshake.attemptedPairVerification = true
        handshake.devices[0].reachability = .unavailable
        do {
            try await handshake.waitForPhone(handshake.devices[0],discoveryRetryAfter:.milliseconds(25),discoveryTimeout:.milliseconds(100),timeout:.seconds(1))
            fatalError("Expected missing tunnel traffic")
        } catch GlideReconnectError.handshake {}
        precondition(handshake.discoveryRestarts == 1 && handshake.opened == nil)
        handshake.attemptedPairVerification = false
        do {
            try await handshake.waitForPhone(handshake.devices[0],discoveryRetryAfter:.milliseconds(25),discoveryTimeout:.milliseconds(100),timeout:.seconds(1))
            fatalError("Expected missing discovery")
        } catch GlideReconnectError.discovery {}
        print("Reconnect, cancellation, relay reuse, discovery retry and failure diagnosis passed")
    }
}
SWIFT
swiftc -swift-version 6 "$tmp/reconnect.swift" "$tmp/test.swift" -o "$tmp/test"
"$tmp/test"
