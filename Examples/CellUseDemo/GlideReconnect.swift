import Foundation
import DeviceHubCore
import DeviceHubMedia

enum GlideReconnectError: Error {
    case tunnel, handshake, discovery, unavailable, choose, pairing, network, portrait, busy
}

@MainActor extension ProbeModel {
    var readyToStream: Bool {
        guard phoneReady, let frame = latestFrame else { return false }
        return (0...1.5).contains(-frame.metadata.receivedAt.timeIntervalSinceNow)
    }

    // Called only following an explicit Start. Never start pairing here.
    func restorePhone() async throws {
        try Task.checkCancellation()
        if readyToStream { return }
        guard agentRun?.active != true, !pairing else { throw GlideReconnectError.busy }
        // Allow a returning foreground session to deliver its next frame.
        for _ in 0..<10 where closing || hasSession || connecting {
            try await Task.sleep(for:.milliseconds(150))
            if readyToStream { return }
        }
        guard !closing else { throw GlideReconnectError.busy }
        // Reuse the local relay instead of invalidating WireGuard's live
        // handshake whenever discovery or a previous session is still present.
        if hasSession || connecting { await stop(preserveRelay:true) }
        try Task.checkCancellation()
        guard startWireGuard() else { throw GlideReconnectError.tunnel }
        let wasInitialized = initialized
        try Task.checkCancellation()
        await prepare()
        try Task.checkCancellation()
        guard initialized else { throw GlideReconnectError.network }
        if wasInitialized { await restartPhoneDiscovery() }
        else { startDiscovery() }
        try Task.checkCancellation()
        let saved = UserDefaults.standard.string(forKey:"glide.lastPhone")
        for _ in 0..<60 where devices.isEmpty {
            try await Task.sleep(for:.milliseconds(40))
        }
        try Task.checkCancellation()
        guard !devices.isEmpty else { throw GlideReconnectError.pairing }
        let selected: DeviceSummary
        if let saved, let match = devices.first(where:{ $0.id.rawValue == saved }) {
            selected = match
        } else if saved == nil && devices.count == 1 {
            // Upgrade from builds that saved only the connected-once flag.
            selected = devices[0]
        } else {
            throw GlideReconnectError.choose
        }
        do {
            try await waitForPhone(selected)
        } catch {
            if !closing && (hasSession || connecting) { await stop(preserveRelay:!Task.isCancelled) }
            throw error
        }
    }

    func waitForPhone(_ selected: DeviceSummary,
                      discoveryRetryAfter: Duration = .seconds(5),
                      discoveryTimeout: Duration = .seconds(14),
                      timeout: Duration = .seconds(25)) async throws {
        let start = ContinuousClock.now
        let deadline = start.advanced(by:timeout)
        let discoveryRetry = start.advanced(by:discoveryRetryAfter)
        let discoveryDeadline = start.advanced(by:discoveryTimeout)
        var requested = false
        var retriedDiscovery = false
        while ContinuousClock.now < deadline {
            try Task.checkCancellation()
            if requested && readyToStream {
                UserDefaults.standard.set(selected.id.rawValue,forKey:"glide.lastPhone")
                UserDefaults.standard.set(true,forKey:"glide.connectedOnce")
                return
            }
            if !requested, !backgrounded, canStart, discoveryActive,
               let target = devices.first(where:{ $0.id == selected.id && $0.reachability == .reachable }) {
                connect(to:target)
                requested = true
            }
            if requested && !connecting && !hasSession { break }
            if !requested {
                if !retriedDiscovery && (!discoveryActive || ContinuousClock.now >= discoveryRetry) {
                    retriedDiscovery = true
                    await restartPhoneDiscovery()
                    try Task.checkCancellation()
                }
                if ContinuousClock.now >= discoveryDeadline { break }
            }
            if requested && readyToStream { continue }
            try await Task.sleep(for:.milliseconds(40))
        }
        if hasSession, let frame = latestFrame, frame.metadata.orientation != .portrait {
            throw GlideReconnectError.portrait
        }
        await refreshRouteDiagnostics()
        try Task.checkCancellation()
        if !requested {
            guard hasExternalRoute else { throw GlideReconnectError.tunnel }
            if attemptedPairVerification && !authenticatedTunnelTraffic {
                throw GlideReconnectError.handshake
            }
            throw GlideReconnectError.discovery
        }
        throw GlideReconnectError.unavailable
    }
}
