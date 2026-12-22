import Foundation

/// Transient input only. Never serialize these events into diagnostics.
public enum PhoneInputEvent: Sendable, Equatable {
    case tap(x: Double, y: Double)
    case touch(x: Double, y: Double, phase: Phase)
    case character(Character)
    case selectAllText
    case backspace
    case releaseAll
    public enum Phase: Sendable { case began, moved, ended }
}

/// Delivers one bounded action. Acceptance means the transport accepted the
/// commands, not that the target app produced the intended result.
@MainActor public enum PhoneInputDelivery {
    public enum Failure: Error { case invalidAction, contextChanged }
    public static func deliver(
        _ action: PhoneAction,
        settleVertical: Bool = false,
        videoPage: Bool = false,
        contextIsValid: @MainActor () -> Bool,
        send: @MainActor (PhoneInputEvent) async throws -> Void,
        sleep: @MainActor (Double) async throws -> Void = { try await Task.sleep(for: .seconds($0)) }
    ) async throws {
        // Validate the entire text/gesture before the first side effect.
        guard action.inputValidationError == nil else { throw Failure.invalidAction }
        if videoPage {
            // Only a bounded long, vertical swipe may use the fast-release mode.
            guard case let .swipe(x,y,endX,endY,duration) = action,
                  abs(endY-y) >= 0.60, abs(endX-x) <= 0.05, duration <= 0.35,
                  (0.055...0.95).contains(y), (0.055...0.95).contains(endY) else {
                throw Failure.invalidAction
            }
        }
        func check() throws {
            try Task.checkCancellation()
            guard contextIsValid() else { throw Failure.contextChanged }
        }
        do {
            try check()
            switch action {
            case let .tap(x, y): try await send(.tap(x: x, y: y))
            case let .swipe(x, y, endX, endY, duration):
                try await send(.touch(x: x, y: y, phase: .began))
                let settle = !videoPage && settleVertical && abs(endY - y) > abs(endX - x)
                // Long video-page flicks stay linear to the endpoint, then
                // lift promptly. A decelerated/held gesture can snap back.
                let steps = videoPage ? 10 : 12
                for index in 1...steps {
                    try await sleep(duration / Double(steps))
                    try check()
                    let t = Double(index) / Double(steps)
                    let fraction = settle ? t * (2 - t) : t
                    try await send(.touch(x: index == steps ? endX : x + (endX - x) * fraction,
                                          y: index == steps ? endY : y + (endY - y) * fraction,
                                          phase: index == steps && !settle && !videoPage ? .ended : .moved))
                }
                if settle || videoPage {
                    try await sleep(videoPage ? 0.012 : 0.12)
                    try check()
                    try await send(.touch(x: endX, y: endY, phase: .ended))
                }
            case let .typeText(text):
                for character in text {
                    try check()
                    try await send(.character(character))
                    try await sleep(0.045)
                }
            case .selectAllText:
                try await send(.selectAllText)
            case let .eraseText(count):
                for index in 0..<count {
                    try check()
                    try await send(.backspace)
                    if index + 1 < count { try await sleep(0.045) }
                }
            case .wait, .finish: throw Failure.invalidAction
            }
            try check()
        } catch {
            // Best effort even on cancellation; the session also releases input
            // on teardown. A partial gesture/string is never replayed here.
            try? await send(.releaseAll)
            throw error
        }
    }
}
