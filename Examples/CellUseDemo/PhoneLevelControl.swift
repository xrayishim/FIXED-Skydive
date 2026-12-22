import AVFoundation
import Foundation
import UIKit

// This is a local adjustment on the already paired iPhone. No extra
// permissions, private volume setters, network calls, or app switches.
@MainActor enum PhoneLevelControl {
    enum LevelError: LocalizedError {
        case unavailable, unverifiedVolume
        var errorDescription: String? {
            switch self {
            case .unavailable: "Phone control is unavailable right now."
            case .unverifiedVolume: "Couldn’t verify the volume change."
            }
        }
    }

    static func apply(_ command: PhoneLevelCommand,
                      allowed: @MainActor () -> Bool,
                      tapVolume: @MainActor (PhoneLevelCommand.Direction) async throws -> Void) async throws -> String {
        try Task.checkCancellation()
        guard allowed() else { throw LevelError.unavailable }
        if command.target == .brightness {
            let screen = UIScreen.main
            screen.brightness = CGFloat(command.brightnessValue(current:Double(screen.brightness)))
            let actual = Int((screen.brightness*100).rounded())
            return "Brightness: \(actual)%."
        }

        let audio = AVAudioSession.sharedInstance()
        let route = audio.currentRoute.outputs.map(\.uid)
        guard !route.isEmpty else { throw LevelError.unverifiedVolume }
        var value = Double(audio.outputVolume)
        guard value.isFinite, (0...1).contains(value) else { throw LevelError.unverifiedVolume }
        let deadline = ContinuousClock.now.advanced(by:.seconds(7))
        for _ in 0..<16 {
            try Task.checkCancellation()
            guard allowed(), audio.currentRoute.outputs.map(\.uid) == route,
                  ContinuousClock.now < deadline else { throw LevelError.unavailable }
            // Stop rather than fight a simultaneous manual volume change.
            let observed = Double(audio.outputVolume)
            guard observed.isFinite, (0...1).contains(observed),
                  abs(observed-value) <= 0.001 else { throw LevelError.unverifiedVolume }
            value = observed
            guard let direction = command.volumeDirection(current:value) else { break }
            let previous = value
            try await tapVolume(direction)
            var verified = false
            // An accepted button tap is not proof that iOS changed the output.
            // Wait briefly for readback and stop if the route or result changes.
            for _ in 0..<8 {
                try await Task.sleep(for:.milliseconds(70))
                guard allowed(), audio.currentRoute.outputs.map(\.uid) == route else {
                    throw LevelError.unavailable
                }
                value = Double(audio.outputVolume)
                guard value.isFinite, (0...1).contains(value) else { throw LevelError.unverifiedVolume }
                if abs(value-previous) > 0.001 {
                    guard (direction == .up ? value > previous : value < previous) else {
                        throw LevelError.unverifiedVolume
                    }
                    verified = true
                    break
                }
            }
            guard verified else { throw LevelError.unverifiedVolume }
            if case let .set(percent) = command.change {
                let target = Double(percent)/100
                // Stop at a crossing, even on devices with different step
                // sizes. Never oscillate between adjacent volume levels.
                if (direction == .up && value >= target) || (direction == .down && value <= target) { break }
            } else { break }
        }
        let actual = Int((value*100).rounded())
        return "Volume: \(actual)%."
    }
}
