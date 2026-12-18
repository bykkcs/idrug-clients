import AVFoundation
import CoreTransferable
import ImageIO
import PhotosUI
import SwiftUI
import UIKit
import UniformTypeIdentifiers
import Vision
#if canImport(VisionKit)
import VisionKit
#endif

private struct QRPhotoError: Error {
    let message: String

    init(_ message: String) {
        self.message = message
    }
}

// Photos guarantees the temporary file only during the transfer. Return just
// the payload or a local error, never a photo buffer or a borrowed URL.
private enum QRPhoto: Transferable {
    case scanned(String)
    case rejected(QRPhotoError)

    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation<QRPhoto>(importedContentType: .image) { transfer in
            do {
                return QRPhoto.scanned(try await decodeQRCode(from: transfer.file))
            } catch let error as QRPhotoError {
                return QRPhoto.rejected(error)
            }
        }
    }
}

@concurrent
private func decodeQRCode(from file: URL) async throws -> String {
    try Task.checkCancellation()
    let metadata = try file.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
    guard metadata.isRegularFile == true, let size = metadata.fileSize, size > 0 else {
        throw QRPhotoError(String(localized: "Не удалось загрузить изображение."))
    }
    guard size <= 25 * 1024 * 1024 else {
        throw QRPhotoError(String(localized: "Изображение больше 25 МБ."))
    }
    return try autoreleasepool {
        let options: [CFString: Any] = [
            kCGImageSourceShouldCache: false,
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: 2048
        ]
        guard let source = CGImageSourceCreateWithURL(file as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary) else {
            throw QRPhotoError(String(localized: "Неподдерживаемый формат изображения."))
        }
        try Task.checkCancellation()
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else {
            throw QRPhotoError(String(localized: "Не удалось прочитать изображение."))
        }
        try Task.checkCancellation()
        // Scan once at the original inspection resolution. A smaller preview
        // could miss a second code elsewhere in the frame.
        let request = VNDetectBarcodesRequest()
        request.symbologies = [.qr]
        do {
            try VNImageRequestHandler(cgImage: image, options: [:]).perform([request])
        } catch {
            try Task.checkCancellation()
            throw QRPhotoError(String(localized: "Не удалось распознать изображение. Попробуйте другое фото."))
        }
        try Task.checkCancellation()
        let results = request.results ?? []
        guard results.count <= 1 else {
            throw QRPhotoError(String(localized: "На изображении несколько QR-кодов. Обрежьте нужный код."))
        }
        guard let code = results.first?.payloadStringValue?.trimmingCharacters(in: .whitespacesAndNewlines),
              !code.isEmpty else {
            throw QRPhotoError(String(localized: "Читаемый QR-код не найден."))
        }
        return code
    }
}

private struct QRPhotoReader: ViewModifier {
    @Binding var photo: PhotosPickerItem?
    @Binding var errorMessage: String?
    let onRead: @MainActor (String) -> Void

    func body(content: Content) -> some View {
        content
            .task(id: photo) { [photo] in
                guard let photo else { return }
                await read(photo)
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

    private func read(_ item: PhotosPickerItem) async {
        defer { if photo == item { photo = nil } }
        do {
            guard let result = try await item.loadTransferable(type: QRPhoto.self) else {
                throw QRPhotoError(String(localized: "Не удалось загрузить изображение."))
            }
            guard !Task.isCancelled, photo == item else { return }
            switch result {
            case .scanned(let value): onRead(value)
            case .rejected(let error): errorMessage = error.message
            }
        } catch {
            guard !Task.isCancelled, photo == item, !(error is CancellationError) else { return }
            errorMessage = (error as? QRPhotoError)?.message
                ?? String(localized: "Не удалось загрузить изображение.")
        }
    }
}

/// Keep each action in its own Form row. Attach one presenter to each control.
struct QRImport: View {
    @Binding var raw: String
    @State private var photo: PhotosPickerItem?
    @State private var scanningCamera = false
    @State private var errorMessage: String?

    var body: some View {
        #if canImport(VisionKit) && !targetEnvironment(simulator)
        if DataScannerViewController.isSupported {
            Button { scanningCamera = true } label: {
                Label("Сканировать QR-код", systemImage: "qrcode.viewfinder")
            }
            .disabled(photo != nil)
            .sheet(isPresented: $scanningCamera) {
                LiveQRScannerSheet { scanned in
                    raw = scanned
                    scanningCamera = false
                }
            }
        }
        #endif

        let original = raw
        let readingPhoto = photo != nil
        PhotosPicker(selection: $photo, matching: .images) {
            if readingPhoto {
                ProgressView("Чтение QR-кода…")
            } else {
                Label("Выбрать QR-код из фото", systemImage: "photo")
            }
        }
        .disabled(photo != nil)
        .modifier(QRPhotoReader(photo: $photo, errorMessage: $errorMessage) { scanned in
            guard raw == original else {
                errorMessage = String(localized: "Поле изменилось. Выберите фото ещё раз, чтобы заменить текст.")
                return
            }
            raw = scanned
        })
    }
}

struct LiveQRScannerSheet: View {
    let onScan: @MainActor (String) -> Void
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openURL) private var openURL
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @State private var cameraState: CameraPermissionState = .checking
    @State private var showingLibrary = false
    @State private var photo: PhotosPickerItem?
    @State private var errorMessage: String?
    @State private var finished = false

    private enum CameraPermissionState {
        case checking, authorized, denied, unsupported
    }

    private var canScan: Bool {
        scenePhase == .active && !showingLibrary && photo == nil && errorMessage == nil && !finished
    }

    var body: some View {
        NavigationStack {
            ZStack {
                if photo != nil {
                    ProgressView("Чтение QR-кода…")
                } else {
                    cameraContent
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .navigationTitle("Сканировать QR-код")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Закрыть") {
                        finished = true
                        dismiss()
                    }
                }
                ToolbarItem(placement: .primaryAction) {
                    if cameraState == .authorized {
                        photoPickerButton.disabled(photo != nil)
                    }
                }
            }
            .photosPicker(isPresented: $showingLibrary, selection: $photo, matching: .images)
            .modifier(QRPhotoReader(photo: $photo, errorMessage: $errorMessage, onRead: deliver))
            .task { await resolveCameraPermission() }
            .onChange(of: scenePhase) { phase in
                if phase == .active { refreshCameraState() }
            }
        }
    }

    @ViewBuilder private var cameraContent: some View {
        switch cameraState {
        case .checking:
            ProgressView("Подготовка камеры…")
        case .authorized:
            #if canImport(VisionKit) && !targetEnvironment(simulator)
            if canScan {
                LiveQRScannerRepresentable(onScan: { value in
                    guard canScan else { return }
                    deliver(value)
                }, onUnavailable: {
                    if canScan { cameraState = .unsupported }
                })
                .ignoresSafeArea()
                .safeAreaInset(edge: .bottom) {
                    Text("Наведите камеру на QR-код подписки")
                        .font(.subheadline.weight(.semibold))
                        .multilineTextAlignment(.center)
                        .padding()
                        .background {
                            if reduceTransparency {
                                Color(uiColor: .systemBackground)
                            } else {
                                Rectangle().fill(.regularMaterial)
                            }
                        }
                        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
                        .padding()
                }
            }
            #else
            fallback
            #endif
        case .denied, .unsupported:
            fallback
        }
    }

    private var fallback: some View {
        let denied = cameraState == .denied
        return ScrollView {
            EmptyStateView(
                denied ? String(localized: "Нет доступа к камере") : String(localized: "Сканер камеры недоступен"),
                systemImage: denied ? "camera.fill" : "qrcode.viewfinder",
                description: denied
                    ? String(localized: "Разрешите доступ в настройках или выберите фото с QR-кодом.")
                    : String(localized: "Выберите фото или снимок экрана с одним QR-кодом.")
            ) {
                VStack(spacing: 12) {
                    photoPickerButton.contentPrimaryButton()
                    if denied {
                        Button("Открыть настройки") {
                            if let url = URL(string: UIApplication.openSettingsURLString) { openURL(url) }
                        }
                        .contentSecondaryButton()
                    }
                }
            }
        }
    }

    private var photoPickerButton: some View {
        Button { showingLibrary = true } label: {
            Label("Выбрать QR-код из фото", systemImage: "photo")
        }
    }

    private func deliver(_ value: String) {
        guard !finished else { return }
        finished = true
        onScan(value)
    }

    private func resolveCameraPermission() async {
        #if canImport(VisionKit) && !targetEnvironment(simulator)
        if DataScannerViewController.isSupported, AVCaptureDevice.authorizationStatus(for: .video) == .notDetermined {
            _ = await AVCaptureDevice.requestAccess(for: .video)
        }
        #endif
        guard !Task.isCancelled else { return }
        refreshCameraState()
    }

    private func refreshCameraState() {
        #if canImport(VisionKit) && !targetEnvironment(simulator)
        guard DataScannerViewController.isSupported else {
            cameraState = .unsupported
            return
        }
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized:
            cameraState = DataScannerViewController.isAvailable ? .authorized : .unsupported
        case .notDetermined:
            cameraState = .checking
        case .denied:
            cameraState = .denied
        case .restricted:
            cameraState = .unsupported
        @unknown default:
            cameraState = .unsupported
        }
        #else
        cameraState = .unsupported
        #endif
    }
}

#if canImport(VisionKit) && !targetEnvironment(simulator)
@MainActor
private final class QRScannerHostController: UIViewController {
    private let scanner: DataScannerViewController
    private let onUnavailable: @MainActor () -> Void

    init(delegate: DataScannerViewControllerDelegate, onUnavailable: @escaping @MainActor () -> Void) {
        self.onUnavailable = onUnavailable
        self.scanner = DataScannerViewController(
            recognizedDataTypes: [.barcode(symbologies: [.qr])],
            qualityLevel: .balanced,
            recognizesMultipleItems: false,
            isHighFrameRateTrackingEnabled: false,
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
        guard !scanner.isScanning else { return }
        guard DataScannerViewController.isAvailable else {
            onUnavailable()
            return
        }
        do {
            try scanner.startScanning()
        } catch {
            onUnavailable()
        }
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        stop()
    }

    func stop() {
        if scanner.isScanning { scanner.stopScanning() }
    }
}

private struct LiveQRScannerRepresentable: UIViewControllerRepresentable {
    let onScan: @MainActor (String) -> Void
    let onUnavailable: @MainActor () -> Void

    func makeUIViewController(context: Context) -> QRScannerHostController {
        QRScannerHostController(delegate: context.coordinator, onUnavailable: onUnavailable)
    }

    func updateUIViewController(_ uiViewController: QRScannerHostController, context: Context) {}

    static func dismantleUIViewController(_ uiViewController: QRScannerHostController, coordinator: Coordinator) {
        coordinator.finished = true
        uiViewController.stop()
    }

    func makeCoordinator() -> Coordinator {
        Coordinator(onScan: onScan, onUnavailable: onUnavailable)
    }

    @MainActor
    final class Coordinator: NSObject, DataScannerViewControllerDelegate {
        private let onScan: @MainActor (String) -> Void
        private let onUnavailable: @MainActor () -> Void
        fileprivate var finished = false

        init(onScan: @escaping @MainActor (String) -> Void, onUnavailable: @escaping @MainActor () -> Void) {
            self.onScan = onScan
            self.onUnavailable = onUnavailable
        }

        private func deliver(_ items: [RecognizedItem], from scanner: DataScannerViewController) {
            guard !finished, scanner.isScanning else { return }
            for item in items {
                if case .barcode(let barcode) = item,
                   let payload = barcode.payloadStringValue?.trimmingCharacters(in: .whitespacesAndNewlines),
                   !payload.isEmpty {
                    finished = true
                    scanner.stopScanning()
                    UINotificationFeedbackGenerator().notificationOccurred(.success)
                    onScan(payload)
                    return
                }
            }
        }

        func dataScanner(_ dataScanner: DataScannerViewController, becameUnavailableWithError error: DataScannerViewController.ScanningUnavailable) {
            guard !finished else { return }
            finished = true
            onUnavailable()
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
