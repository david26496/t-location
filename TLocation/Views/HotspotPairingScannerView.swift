//
//  HotspotPairingScannerView.swift
//  TLocation
//

import SwiftUI
#if canImport(AVFoundation) && canImport(UIKit)
import AVFoundation
import UIKit
#endif

/// iPad 端掃描或貼上 iPhone 256-bit TLS-PSK 配對碼的視圖。
struct HotspotPairingScannerView: View {
    @Environment(\.dismiss) private var dismiss
    @State private var manualInput = ""
    @State private var feedbackMessage: (text: String, isError: Bool)?
    @State private var currentCredential = HotspotPairingStore.load()

    var onPaired: ((HotspotPairingCredential) -> Void)?

    var body: some View {
        NavigationStack {
            Form {
                if let current = currentCredential {
                    Section("目前已配對的發送端") {
                        HStack {
                            Text("裝置名稱")
                            Spacer()
                            Text(current.deviceName)
                                .foregroundStyle(.secondary)
                        }
                        HStack {
                            Text("金鑰識別碼")
                            Spacer()
                            Text(current.keyID)
                                .font(.caption.monospaced())
                                .foregroundStyle(.secondary)
                        }
                        Button(role: .destructive) {
                            HotspotPairingStore.delete()
                            currentCredential = nil
                            feedbackMessage = ("已解除配對並清除 Keychain 金鑰", false)
                        } label: {
                            Label("解除配對", systemImage: "trash")
                        }
                    }
                }

                #if canImport(AVFoundation) && canImport(UIKit)
                Section("掃描 iPhone 螢幕上的配對 QR Code") {
                    QRScannerContainerView { scanned in
                        handlePairingString(scanned)
                    }
                    .frame(height: 240)
                    .clipShape(RoundedRectangle(cornerRadius: 12))
                }
                #endif

                Section("手動貼上配對碼（支援通用剪貼簿）") {
                    #if canImport(UIKit)
                    Button {
                        if let text = UIPasteboard.general.string {
                            manualInput = text
                            handlePairingString(text)
                        } else {
                            feedbackMessage = ("剪貼簿目前為空", true)
                        }
                    } label: {
                        Label("從剪貼簿一鍵貼上並配對", systemImage: "doc.on.clipboard")
                    }
                    #endif

                    TextField("tlocation://pair?v=1&...", text: $manualInput)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .font(.caption.monospaced())

                    Button("驗證並儲存配對金鑰") {
                        handlePairingString(manualInput)
                    }
                    .disabled(manualInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }

                if let feedbackMessage {
                    Section {
                        Label(
                            feedbackMessage.text,
                            systemImage: feedbackMessage.isError ? "exclamationmark.triangle.fill" : "checkmark.circle.fill"
                        )
                        .foregroundStyle(feedbackMessage.isError ? .red : .green)
                    }
                }
            }
            .navigationTitle("熱點 GPS 加密配對")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { dismiss() }
                }
            }
        }
    }

    private func handlePairingString(_ text: String) {
        guard let credential = HotspotPairingCredential.parse(pairingURLString: text) else {
            feedbackMessage = ("無效的配對碼格式或金鑰長度不符（需要 256-bit 金鑰）", true)
            return
        }
        guard HotspotPairingStore.save(credential) else {
            feedbackMessage = ("無法將配對金鑰寫入 Keychain", true)
            return
        }
        currentCredential = credential
        feedbackMessage = ("配對成功！裝置：\(credential.deviceName)（ID: \(credential.keyID)）", false)
        onPaired?(credential)
    }
}

#if canImport(AVFoundation) && canImport(UIKit)
private struct QRScannerContainerView: UIViewControllerRepresentable {
    let onScanned: (String) -> Void

    func makeUIViewController(context: Context) -> QRScannerViewController {
        let controller = QRScannerViewController()
        controller.onScanned = onScanned
        return controller
    }

    func updateUIViewController(_ uiViewController: QRScannerViewController, context: Context) {}
}

private final class QRScannerViewController: UIViewController, AVCaptureMetadataOutputObjectsDelegate {
    var onScanned: ((String) -> Void)?

    private var captureSession: AVCaptureSession?
    private var previewLayer: AVCaptureVideoPreviewLayer?
    private var lastScannedText: String?

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .black
        setupCameraIfPermitted()
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        previewLayer?.frame = view.bounds
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        stopSession()
    }

    private func setupCameraIfPermitted() {
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized:
            configureSession()
        case .notDetermined:
            AVCaptureDevice.requestAccess(for: .video) { [weak self] granted in
                DispatchQueue.main.async {
                    if granted {
                        self?.configureSession()
                    } else {
                        self?.showFallbackLabel("未授與相機權限，請改用下方剪貼簿貼上配對碼")
                    }
                }
            }
        default:
            showFallbackLabel("相機權限受限，請改用下方剪貼簿貼上配對碼或至系統設定開啟")
        }
    }

    private func configureSession() {
        let session = AVCaptureSession()
        guard let device = AVCaptureDevice.default(for: .video),
              let input = try? AVCaptureDeviceInput(device: device),
              session.canAddInput(input) else {
            showFallbackLabel("找不到可用相機，請改用下方手動貼上配對碼")
            return
        }

        session.addInput(input)
        let metadataOutput = AVCaptureMetadataOutput()
        guard session.canAddOutput(metadataOutput) else {
            showFallbackLabel("相機輸出初始化失敗")
            return
        }
        session.addOutput(metadataOutput)
        metadataOutput.setMetadataObjectsDelegate(self, queue: .main)
        metadataOutput.metadataObjectTypes = [.qr]

        let preview = AVCaptureVideoPreviewLayer(session: session)
        preview.videoGravity = .resizeAspectFill
        preview.frame = view.bounds
        view.layer.addSublayer(preview)

        self.captureSession = session
        self.previewLayer = preview

        DispatchQueue.global(qos: .userInitiated).async {
            session.startRunning()
        }
    }

    private func stopSession() {
        let session = captureSession
        captureSession = nil
        DispatchQueue.global(qos: .userInitiated).async {
            session?.stopRunning()
        }
    }

    private func showFallbackLabel(_ text: String) {
        let label = UILabel()
        label.text = text
        label.textColor = .white
        label.font = .preferredFont(forTextStyle: .caption1)
        label.numberOfLines = 0
        label.textAlignment = .center
        label.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(label)
        NSLayoutConstraint.activate([
            label.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            label.centerYAnchor.constraint(equalTo: view.centerYAnchor),
            label.leadingAnchor.constraint(greaterThanOrEqualTo: view.leadingAnchor, constant: 16),
            label.trailingAnchor.constraint(lessThanOrEqualTo: view.trailingAnchor, constant: -16)
        ])
    }

    func metadataOutput(
        _ output: AVCaptureMetadataOutput,
        didOutput metadataObjects: [AVMetadataObject],
        from connection: AVCaptureConnection
    ) {
        guard let readable = metadataObjects.first as? AVMetadataMachineReadableCodeObject,
              let stringValue = readable.stringValue,
              stringValue != lastScannedText else {
            return
        }
        lastScannedText = stringValue
        onScanned?(stringValue)
    }
}
#endif
