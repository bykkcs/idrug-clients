import AVFoundation
import ImageIO
import PhotosUI
import SwiftUI
import UIKit
import Vision
#if canImport(VisionKit)
import VisionKit
#endif

private func decodeQRCodeFromImageData(_ data: Data?) async -> (String?, String?) {
    await Task.detached(priority: .userInitiated) { () -> (String?, String?) in
        guard let data else { return (nil, "Не удалось загрузить изображение.") }
        guard data.count <= 25 * 1024 * 1024 else { return (nil, "Изображение больше 25 МБ.") }
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else {
            return (nil, "Неподдерживаемый формат изображения.")
        }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: 2048
        ]
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else {
            return (nil, "Не удалось декодировать изображение.")
        }
        let request = VNDetectBarcodesRequest()
        request.symbologies = [.qr]
        try? VNImageRequestHandler(cgImage: image, options: [:]).perform([request])
        let payloads = (request.results ?? [])
            .compactMap { $0.payloadStringValue?.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        if payloads.count == 1 { return (payloads[0], nil) }
        if payloads.count > 1 { return (nil, "На изображении найдено несколько QR-кодов. Обрежьте нужный код.") }
        return (nil, "Читаемый QR-код не найден.")
    }.value
}

/// Separate Form rows so SwiftUI never collides Button and PhotosPicker taps inside a single row.
struct QRImport: View {
    @Binding var raw: String
    @State private var photo: PhotosPickerItem?
    @State private var scanningCamera = false
    @State private var decodingPhoto = false
    @State private var errorMessage: String?

    private var cameraSupported: Bool {
        #if canImport(VisionKit) && !targetEnvironment(simulator)
        DataScannerViewController.isSupported
        #else
        false
        #endif
    }

    var body: some View {
        Group {
            if cameraSupported {
                Button {
                    scanningCamera = true
                } label: {
                    Label("Сканировать QR камерой", systemImage: "qrcode.viewfinder")
                }
            }

            PhotosPicker(selection: $photo, matching: .images) {
                HStack(spacing: 8) {
                    if decodingPhoto {
                        ProgressView().controlSize(.small)
                    } else {
                        Image(systemName: "photo.badge.plus")
                    }
                    Text(decodingPhoto ? "Чтение QR…" : "Выбрать QR из фото")
                }
            }
            .disabled(decodingPhoto)
        }
        .sheet(isPresented: $scanningCamera) {
            LiveQRScannerSheet { scanned in
                raw = scanned
                scanningCamera = false
            }
        }
        .task(id: photo) {
            guard let item = photo else { return }
            decodingPhoto = true
            defer {
                decodingPhoto = false
                photo = nil
            }
            let data = try? await item.loadTransferable(type: Data.self)
            guard !Task.isCancelled else { return }
            let outcome = await decodeQRCodeFromImageData(data)
            guard !Task.isCancelled else { return }
            if let value = outcome.0 {
                raw = value
            } else {
                errorMessage = outcome.1 ?? "Выберите изображение с одним читаемым QR-кодом."
            }
        }
        .alert("QR-код", isPresented: Binding(
            get: { errorMessage != nil },
            set: { if !$0 { errorMessage = nil } }
        )) {
            Button("ОК", role: .cancel) {}
        } message: {
            Text(errorMessage ?? "")
        }
    }
}

struct LiveQRScannerSheet: View {
    let onScan: @MainActor (String) -> Void
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openURL) private var openURL
    @State private var cameraState: CameraPermissionState = .checking
    @State private var photo: PhotosPickerItem?
    @State private var decodingPhoto = false
    @State private var errorMessage: String?

    private enum CameraPermissionState {
        case checking, authorized, denied, unsupported
    }

    var body: some View {
        NavigationStack {
            ZStack {
                switch cameraState {
                case .checking:
                    ProgressView("Подготовка камеры…")
                case .authorized:
                    #if canImport(VisionKit) && !targetEnvironment(simulator)
                    LiveQRScannerRepresentable(onScan: onScan)
                        .ignoresSafeArea()
                    VStack {
                        Spacer()
                        cameraHintPill
                            .padding(.bottom, 28)
                    }
                    #else
                    unsupportedView
                    #endif
                case .denied:
                    ContentUnavailableView {
                        Label("Нет доступа к камере", systemImage: "camera.fill")
                    } description: {
                        Text("Разрешите доступ к камере в настройках iPhone или выберите QR-код из галереи.")
                    } actions: {
                        Button("Открыть Настройки") {
                            if let url = URL(string: UIApplication.openSettingsURLString) {
                                openURL(url)
                            }
                        }
                        .contentPrimaryButton()

                        photoPickerButton
                            .contentSecondaryButton()
                    }
                case .unsupported:
                    unsupportedView
                }

                if decodingPhoto {
                    ProgressView("Распознавание QR…")
                        .padding(20)
                        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                }
            }
            .navigationTitle("Сканировать QR")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Закрыть") { dismiss() }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    PhotosPicker(selection: $photo, matching: .images) {
                        Label("Из фото", systemImage: "photo")
                    }
                    .disabled(decodingPhoto)
                }
            }
            .task {
                await resolveCameraPermission()
            }
            .task(id: photo) {
                guard let item = photo else { return }
                decodingPhoto = true
                defer {
                    decodingPhoto = false
                    photo = nil
                }
                let data = try? await item.loadTransferable(type: Data.self)
                guard !Task.isCancelled else { return }
                let outcome = await decodeQRCodeFromImageData(data)
                guard !Task.isCancelled else { return }
                if let value = outcome.0 {
                    onScan(value)
                } else {
                    errorMessage = outcome.1 ?? "Читаемый QR-код не найден."
                }
            }
            .alert("QR-код", isPresented: Binding(
                get: { errorMessage != nil },
                set: { if !$0 { errorMessage = nil } }
            )) {
                Button("ОК", role: .cancel) {}
            } message: {
                Text(errorMessage ?? "")
            }
        }
    }

    private var unsupportedView: some View {
        ContentUnavailableView {
            Label("Сканер камеры недоступен", systemImage: "qrcode.viewfinder")
        } description: {
            Text("Вы можете выбрать скриншот с QR-кодом из фото.")
        } actions: {
            photoPickerButton
                .contentPrimaryButton()
        }
    }

    private var photoPickerButton: some View {
        PhotosPicker(selection: $photo, matching: .images) {
            Label("Выбрать QR из фото", systemImage: "photo.badge.plus")
        }
        .disabled(decodingPhoto)
    }

    private func resolveCameraPermission() async {
        #if canImport(VisionKit) && !targetEnvironment(simulator)
        guard DataScannerViewController.isSupported else {
            cameraState = .unsupported
            return
        }
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized:
            cameraState = DataScannerViewController.isAvailable ? .authorized : .unsupported
        case .notDetermined:
            let granted = await AVCaptureDevice.requestAccess(for: .video)
            guard !Task.isCancelled else { return }
            cameraState = granted
                ? (DataScannerViewController.isAvailable ? .authorized : .unsupported)
                : .denied
        case .denied, .restricted:
            cameraState = .denied
        @unknown default:
            cameraState = .denied
        }
        #else
        cameraState = .unsupported
        #endif
    }

    @ViewBuilder private var cameraHintPill: some View {
        let label = Text("Наведите камеру на QR-код подписки")
            .font(.subheadline.weight(.semibold))
            .foregroundStyle(.white)
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
        // Media-rich live camera feed: Apple HIG .clear glass with mandatory 35% dark dimming layer.
        if #available(iOS 26, *) {
            label
                .background(Color.black.opacity(0.35), in: Capsule())
                .glassEffect(.clear, in: .capsule)
        } else {
            label
                .background(Color.black.opacity(0.60), in: Capsule())
        }
    }
}

#if canImport(VisionKit) && !targetEnvironment(simulator)
@MainActor
private final class QRScannerHostController: UIViewController {
    private let scanner: DataScannerViewController
    private var started = false

    init(delegate: DataScannerViewControllerDelegate) {
        self.scanner = DataScannerViewController(
            recognizedDataTypes: [.barcode(symbologies: [.qr])],
            qualityLevel: .balanced,
            recognizesMultipleItems: false,
            isPinchToZoomEnabled: true,
            isGuidanceEnabled: false,
            isHighlightingEnabled: true
        )
        super.init(nibName: nil, bundle: nil)
        self.scanner.delegate = delegate
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .black
        addChild(scanner)
        scanner.view.frame = view.bounds
        scanner.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        view.addSubview(scanner.view)
        scanner.didMove(toParent: self)
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        startIfPossible()
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        stop()
    }

    func startIfPossible() {
        guard !started, DataScannerViewController.isAvailable else { return }
        do {
            try scanner.startScanning()
            started = true
        } catch {
            started = false
        }
    }

    func stop() {
        if scanner.isScanning {
            scanner.stopScanning()
        }
        started = false
    }
}

private struct LiveQRScannerRepresentable: UIViewControllerRepresentable {
    let onScan: @MainActor (String) -> Void

    func makeUIViewController(context: Context) -> QRScannerHostController {
        QRScannerHostController(delegate: context.coordinator)
    }

    func updateUIViewController(_ uiViewController: QRScannerHostController, context: Context) {
        if uiViewController.view.window != nil && !context.coordinator.delivered {
            uiViewController.startIfPossible()
        }
    }

    static func dismantleUIViewController(_ uiViewController: QRScannerHostController, coordinator: Coordinator) {
        uiViewController.stop()
    }

    func makeCoordinator() -> Coordinator {
        Coordinator(onScan: onScan)
    }

    @MainActor
    final class Coordinator: NSObject, DataScannerViewControllerDelegate {
        private let onScan: @MainActor (String) -> Void
        fileprivate var delivered = false

        init(onScan: @escaping @MainActor (String) -> Void) {
            self.onScan = onScan
        }

        private func deliver(_ items: [RecognizedItem], from scanner: DataScannerViewController) {
            guard !delivered else { return }
            for item in items {
                if case .barcode(let barcode) = item,
                   let payload = barcode.payloadStringValue?.trimmingCharacters(in: .whitespacesAndNewlines),
                   !payload.isEmpty {
                    delivered = true
                    scanner.stopScanning()
                    UINotificationFeedbackGenerator().notificationOccurred(.success)
                    onScan(payload)
                    return
                }
            }
        }

        func dataScanner(_ dataScanner: DataScannerViewController, didAdd addedItems: [RecognizedItem], allItems: [RecognizedItem]) {
            deliver(addedItems, from: dataScanner)
        }

        func dataScanner(_ dataScanner: DataScannerViewController, didUpdate updatedItems: [RecognizedItem], allItems: [RecognizedItem]) {
            deliver(updatedItems, from: dataScanner)
        }

        func dataScanner(_ dataScanner: DataScannerViewController, didTapOn item: RecognizedItem) {
            deliver([item], from: dataScanner)
        }
    }
}
#endif
