import SwiftUI
import VisionKit
import AVFoundation
import UIKit

struct PCControlPanel: View {
    let account: GlideAccount
    @State private var session = PCVoiceSession()
    @State private var pairing: PCPairing?
    @State private var scanning = false
    @State private var remembered = false
    @State private var loaded = false
    @State private var code = ""
    @State private var problem = ""
    @State private var consent = false
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var phase

    @State private var local = FreeVoiceSession()
    @State private var onDevice = true
    private var running: Bool { local.active || session.active }
    private var status: String { onDevice ? local.message : session.status }
    private var preview: UIImage? { onDevice ? local.preview : session.preview }
    private func stop(_ reason: String = "Session stopped.") {
        if local.active { local.stop(reason) }
        if session.active { session.stop(reason) }
    }

    private func pair(_ value: String) {
        do {
            pairing = try PCPairing.parse(value.trimmingCharacters(in:.whitespacesAndNewlines))
            remembered = false
            code = ""; problem = ""; scanning = false
        } catch { problem = error.localizedDescription; scanning = false }
    }

    private func restoreRemembered() {
        pairing = PCPairingVault().read()
        remembered = pairing != nil
    }

    private func forget() {
        do {
            try PCPairingVault().clear()
            pairing = nil; remembered = false; problem = ""
        } catch { problem = error.localizedDescription }
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment:.leading,spacing:20) {
                    if let screen = preview {
                        Image(uiImage:screen).resizable().scaledToFit()
                            .clipShape(RoundedRectangle(cornerRadius:12)).privacySensitive()
                            .accessibilityLabel("Live PC screen")
                    } else {
                        Image(systemName:"desktopcomputer").font(.system(size:62,weight:.light))
                            .foregroundStyle(.blue).frame(maxWidth:.infinity).padding(.vertical,14)
                    }
                    Text(running ? status : "Control your PC by voice")
                        .font(.title2.bold())
                    if running {
                        Label(onDevice ? "Voice and screen processed on this iPhone" : "Sharing PC screen and iPhone microphone with OpenAI",systemImage:"mic.fill")
                            .font(.subheadline).foregroundStyle(.secondary)
                        Button(role:.destructive) { stop(); restoreRemembered() } label: {
                            Label("Stop PC session",systemImage:"stop.fill").frame(maxWidth:.infinity)
                        }.buttonStyle(.borderedProminent).tint(.red).controlSize(.large)
                    } else {
                        if account.signedIn {
                            Picker("Assistant",selection:$onDevice) {
                                Text("Free · on device").tag(true)
                                Text("ChatGPT").tag(false)
                            }.pickerStyle(.segmented)
                        }
                        if !status.isEmpty && status != "Pair a PC to begin." {
                            Text(status).font(.subheadline).foregroundStyle(.secondary)
                        }
                        Text(remembered ? "Leave the PC companion open and connect to the same private Wi-Fi. Your saved PC is available until its reconnect window expires or you turn it off." : "Open Skydive PC Companion on Windows. Enable Remember my iPhone for QR-free reconnects, then scan its pairing code. Both devices must be on the same private Wi-Fi.")
                            .font(.body).foregroundStyle(.secondary)
                        if let pairing {
                            Label(remembered ? "Remembered PC • \(pairing.host)" : "PC paired • \(pairing.host)",systemImage:"checkmark.circle.fill")
                                .foregroundStyle(.green)
                            Button { consent = true } label: {
                                Label(remembered ? "Connect to my PC" : "Start PC voice session",systemImage:"waveform").frame(maxWidth:.infinity)
                            }.buttonStyle(.borderedProminent).controlSize(.large)
                            if remembered {
                                Button("Forget PC on this iPhone",role:.destructive) { forget() }
                                Text("To revoke access immediately, select Stop on the Windows companion.").font(.footnote).foregroundStyle(.secondary)
                            } else {
                                Button("Scan a different PC") { self.pairing = nil }
                            }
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
                    Text("Keep the companion open and this screen in the foreground. In remembered mode, stopping on your iPhone ends sharing; Stop on Windows turns off access. No public internet access.")
                        .font(.footnote).foregroundStyle(.secondary)
                }.padding(22)
            }
            .navigationTitle("Windows PC").navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement:.cancellationAction) {
                Button("Done") { stop(); pairing = nil; dismiss() }
            }}
            .interactiveDismissDisabled(running)
            .sheet(isPresented:$scanning) {
                NavigationStack {
                    PCQRScanner(onCode:pair,onError:{ message in problem = message; scanning = false })
                        .ignoresSafeArea(edges:.bottom)
                        .navigationTitle("Scan PC QR").navigationBarTitleDisplayMode(.inline)
                        .toolbar { Button("Cancel") { scanning = false } }
                }
            }
            .alert(onDevice ? "Start local PC control?" : "Share PC screen and microphone?",isPresented:$consent) {
                Button("Start listening") { if let pairing { if onDevice { local.startDesktop(pairing) } else { session.start(pairing,account:account) } } }
                Button("Cancel",role:.cancel) {}
            } message: {
                Text(onDevice ? "Your iPhone will process your voice and PC screen locally and control your unlocked PC. Web searches go to Google. Close sensitive windows first." : "Your PC screen and iPhone microphone will stream to OpenAI until you stop. Close private documents and sensitive apps first. The companion lets this session control your unlocked PC.")
            }
            .onAppear { if !loaded { loaded = true; restoreRemembered() } }
            .onChange(of:phase) { _, value in
                if value == .background && running { stop("Stopped when Skydive left the foreground."); restoreRemembered() }
            }
            .onChange(of:running) { was, now in if was && !now { restoreRemembered() } }
            .onDisappear { stop(); pairing = nil; code = "" }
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
