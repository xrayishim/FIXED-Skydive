import SwiftUI
import VisionKit
import AVFoundation
import UIKit

struct PCControlPanel: View {
    let account: GlideAccount
    @State private var session = PCVoiceSession()
    @State private var pairing: PCPairing?
    @State private var scanning = false
    @State private var code = ""
    @State private var problem = ""
    @State private var consent = false
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var phase

    private func pair(_ value: String) {
        do {
            pairing = try PCPairing.parse(value.trimmingCharacters(in:.whitespacesAndNewlines))
            code = ""; problem = ""; scanning = false
        } catch { problem = error.localizedDescription; scanning = false }
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment:.leading,spacing:20) {
                    if let screen = session.preview {
                        Image(uiImage:screen).resizable().scaledToFit()
                            .clipShape(RoundedRectangle(cornerRadius:12)).privacySensitive()
                            .accessibilityLabel("Live PC screen")
                    } else {
                        Image(systemName:"desktopcomputer").font(.system(size:62,weight:.light))
                            .foregroundStyle(.blue).frame(maxWidth:.infinity).padding(.vertical,14)
                    }
                    Text(session.active ? session.status : "Control your PC by voice")
                        .font(.title2.bold())
                    if session.active {
                        Label("Sharing PC screen and iPhone microphone with OpenAI",systemImage:"mic.fill")
                            .font(.subheadline).foregroundStyle(.secondary)
                        Button(role:.destructive) { session.stop(); pairing = nil } label: {
                            Label("Stop PC session",systemImage:"stop.fill").frame(maxWidth:.infinity)
                        }.buttonStyle(.borderedProminent).tint(.red).controlSize(.large)
                    } else {
                        if session.status != "Pair a PC to begin." {
                            Text(session.status).font(.subheadline).foregroundStyle(.secondary)
                        }
                        Text("1. Open Skydive PC Companion on your Windows PC.\n2. Connect both devices to the same Wi-Fi and arm local control.\n3. Scan the pairing QR code below.")
                            .font(.body).foregroundStyle(.secondary)
                        if let pairing {
                            Label("PC paired • \\(pairing.host)",systemImage:"checkmark.circle.fill")
                                .foregroundStyle(.green)
                            Button { consent = true } label: {
                                Label("Start PC voice session",systemImage:"waveform").frame(maxWidth:.infinity)
                            }.buttonStyle(.borderedProminent).controlSize(.large)
                            Button("Scan a different PC") { self.pairing = nil }
                        } else {
                            Button {
                                Task { @MainActor in
                                    guard DataScannerViewController.isSupported else {
                                        problem = "Camera scanner unavailable. Paste the pairing code below."; return
                                    }
                                    let allowed = await AVCaptureDevice.requestAccess(for:.video)
                                    guard allowed && DataScannerViewController.isAvailable else {
                                        problem = "Allow camera access in Settings, or paste the pairing code below."; return
                                    }
                                    scanning = true
                                }
                            } label: {
                                Label("Scan PC pairing QR",systemImage:"qrcode.viewfinder").frame(maxWidth:.infinity)
                            }.buttonStyle(.borderedProminent).controlSize(.large)
                            SecureField("Or paste pairing code",text:$code)
                                .textContentType(nil).textInputAutocapitalization(.never).autocorrectionDisabled()
                                .padding(12).background(.quaternary,in:RoundedRectangle(cornerRadius:10))
                            Button("Pair from code") { pair(code) }.disabled(code.isEmpty)
                        }
                        if !problem.isEmpty { Text(problem).font(.footnote).foregroundStyle(.red) }
                    }
                    Text("Keep the companion open and this screen in the foreground. Stop control on either device. No PC access is available over the public internet.")
                        .font(.footnote).foregroundStyle(.secondary)
                }.padding(22)
            }
            .navigationTitle("Windows PC").navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement:.cancellationAction) {
                Button("Done") { session.stop(); pairing = nil; dismiss() }
            }}
            .interactiveDismissDisabled(session.active)
            .sheet(isPresented:$scanning) {
                NavigationStack {
                    PCQRScanner(onCode:pair,onError:{ message in problem = message; scanning = false })
                        .ignoresSafeArea(edges:.bottom)
                        .navigationTitle("Scan PC QR").navigationBarTitleDisplayMode(.inline)
                        .toolbar { Button("Cancel") { scanning = false } }
                }
            }
            .alert("Share PC screen and microphone?",isPresented:$consent) {
                Button("Start listening") { if let pairing { session.start(pairing,account:account) } }
                Button("Cancel",role:.cancel) {}
            } message: {
                Text("Your PC screen and iPhone microphone will stream to OpenAI until you stop. Close private documents and sensitive apps first. The companion lets this session control your unlocked PC.")
            }
            .onChange(of:phase) { _, value in
                if value == .background && session.active { session.stop("Stopped when Skydive left the foreground."); pairing = nil }
            }
            .onChange(of:session.active) { was, now in if was && !now { pairing = nil } }
            .onDisappear { session.stop(); pairing = nil; code = "" }
        }
    }
}

private struct PCQRScanner: UIViewControllerRepresentable {
    let onCode: (String) -> Void
    let onError: (String) -> Void
    func makeCoordinator() -> Coordinator { Coordinator(onCode:onCode,onError:onError) }
    func makeUIViewController(context: Context) -> DataScannerViewController {
        let scanner = DataScannerViewController(recognizedDataTypes:[.barcode(symbologies:[.qr])],
            qualityLevel:.balanced,recognizesMultipleItems:false,isHighFrameRateTrackingEnabled:false,
            isHighlightingEnabled:true)
        scanner.delegate = context.coordinator
        let coordinator = context.coordinator
        Task { @MainActor in
            do { try scanner.startScanning() }
            catch { coordinator.onError("Could not start the QR scanner. Check camera permission.") }
        }
        return scanner
    }
    func updateUIViewController(_ controller: DataScannerViewController, context: Context) {}
    static func dismantleUIViewController(_ controller: DataScannerViewController, coordinator: Coordinator) {
        controller.stopScanning()
    }
    @MainActor final class Coordinator: NSObject, DataScannerViewControllerDelegate {
        let onCode: (String) -> Void
        let onError: (String) -> Void
        var scanned = false
        init(onCode: @escaping (String) -> Void, onError: @escaping (String) -> Void) {
            self.onCode = onCode; self.onError = onError
        }
        func dataScanner(_ dataScanner: DataScannerViewController,didAdd addedItems: [RecognizedItem],allItems: [RecognizedItem]) {
            guard !scanned else { return }
            for item in addedItems {
                if case let .barcode(barcode) = item, let value = barcode.payloadStringValue, value.hasPrefix("skydivepc:") {
                    scanned = true; dataScanner.stopScanning(); onCode(value); return
                }
            }
        }
        func dataScanner(_ dataScanner: DataScannerViewController,becameUnavailableWithError error: DataScannerViewController.ScanningUnavailable) {
            onError("QR scanner unavailable. Paste the pairing code instead.")
        }
    }
}
