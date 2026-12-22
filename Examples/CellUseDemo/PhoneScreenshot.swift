import Foundation
import Photos
import SwiftUI
import UIKit

// Reuse the image already captured by phone control. No additional screen
// capture service, input injection, or network upload is needed.
@MainActor enum PhoneScreenshot {
    enum SaveError: LocalizedError {
        case permission, encoding, write
        var errorDescription: String? {
            switch self {
            case .permission: "Allow screenshot saving in Skydive Settings."
            case .encoding, .write: "Couldn’t save the screenshot to Photos."
            }
        }
    }

    static func save(_ image: CGImage) async throws {
        guard PHPhotoLibrary.authorizationStatus(for:.addOnly) == .authorized else {
            throw SaveError.permission
        }
        try Task.checkCancellation()
        guard let png = UIImage(cgImage:image).pngData() else { throw SaveError.encoding }
        try Task.checkCancellation()
        do {
            try await PHPhotoLibrary.shared().performChanges {
                let request = PHAssetCreationRequest.forAsset()
                request.addResource(with:.photo,data:png,options:nil)
            }
        } catch {
            throw SaveError.write
        }
    }
}

struct ScreenshotPermissionSection: View {
    @Environment(\.scenePhase) private var scenePhase
    @State private var status = PHPhotoLibrary.authorizationStatus(for:.addOnly)

    var body: some View {
        Section {
            if status == .authorized {
                Label("Screenshot saving allowed",systemImage:"checkmark.circle")
            } else if status == .notDetermined {
                Button {
                    Task { status = await PHPhotoLibrary.requestAuthorization(for:.addOnly) }
                } label: {
                    Label("Allow screenshot saving",systemImage:"camera")
                }
            } else {
                Button {
                    if let url = URL(string:UIApplication.openSettingsURLString) {
                        UIApplication.shared.open(url)
                    }
                } label: {
                    Label("Allow screenshots in iPhone Settings",systemImage:"camera")
                }
            }
        } footer: {
            Text("Say “Take a screenshot” in phone control to save the current screen to Photos. Skydive requests permission to add photos only.")
        }
        .onChange(of:scenePhase) { _, phase in
            if phase == .active { status = PHPhotoLibrary.authorizationStatus(for:.addOnly) }
        }
    }
}
