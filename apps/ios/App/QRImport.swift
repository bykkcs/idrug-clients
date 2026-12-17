import ImageIO
import PhotosUI
import SwiftUI
import UIKit
import Vision
#if canImport(VisionKit)
import VisionKit
#endif

struct QRImport: View {
    @Binding var raw: String
    @State private var photo: PhotosPickerItem?
    @State private var scanningCamera = false
    @State private var decodingPhoto = false
    @State private var errorMessage: String?

    private var canScanWithCamera: Bool {
        #if canImport(VisionKit) && !targetEnvironment(simulator)
        DataScannerViewController.isSupported && DataScannerViewController.isAvailable
        #else
        false
        #endif
    }

    var body: some View {
        HStack(spacing: 12) {
            if canScanWithCamera {
                Button {
                    scanningCamera = true
                } label: {
                    Label("Камера QR", systemImage: "qrcode.viewfinder")
                }
            }

            PhotosPicker(selection: $photo, matching: .images) {
                HStack(spacing: 6) {
                    if decodingPhoto {
                        ProgressView().controlSize(.small)
                    } else {
                        Image(systemName: "photo.badge.plus")
                    }
                    Text(decodingPhoto ? "Чтение…" : "QR из фото")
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
            let outcome = await Task.detached(priority: .userInitiated) { () -> (String?, String?) in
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
                let payloads = (request.results ?? []).compactMap(\.payloadStringValue).filter { !$0.isEmpty }
                if payloads.count == 1 { return (payloads[0], nil) }
                if payloads.count > 1 { return (nil, "На изображении найдено несколько QR-кодов. Обрежьте нужный код.") }
                return (nil, "Читаемый QR-код не найден.")
            }.value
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

    var body: some View {
        NavigationStack {
            ZStack {
                #if canImport(VisionKit) && !targetEnvironment(simulator)
                if DataScannerViewController.isSupported && DataScannerViewController.isAvailable {
                    LiveQRScannerRepresentable(onScan: onScan)
                        .ignoresSafeArea()
                    VStack {
                        Spacer()
                        cameraHintPill
                            .padding(.bottom, 28)
                    }
                } else {
                    ContentUnavailableView(
                        "Сканер недоступен",
                        systemImage: "qrcode.viewfinder",
                        description: Text("Используйте импорт QR-кода из фото или вставьте ссылку вручную.")
                    )
                }
                #else
                ContentUnavailableView(
                    "Сканер камеры доступен на iPhone",
                    systemImage: "qrcode.viewfinder",
                    description: Text("В симуляторе используйте вставку ссылки или выбор файла.")
                )
                #endif
            }
            .navigationTitle("Сканировать QR")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Закрыть") { dismiss() }
                }
            }
        }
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
private struct LiveQRScannerRepresentable: UIViewControllerRepresentable {
    let onScan: @MainActor (String) -> Void

    func makeUIViewController(context: Context) -> DataScannerViewController {
        let controller = DataScannerViewController(
            recognizedDataTypes: [.barcode(symbologies: [.qr])],
            qualityLevel: .balanced,
            recognizesMultipleItems: false,
            isPinchToZoomEnabled: true,
            isGuidanceEnabled: false,
            isHighlightingEnabled: true
        )
        controller.delegate = context.coordinator
        try? controller.startScanning()
        return controller
    }

    func updateUIViewController(_ uiViewController: DataScannerViewController, context: Context) {
        if !uiViewController.isScanning {
            try? uiViewController.startScanning()
        }
    }

    static func dismantleUIViewController(_ uiViewController: DataScannerViewController, coordinator: Coordinator) {
        uiViewController.stopScanning()
    }

    func makeCoordinator() -> Coordinator {
        Coordinator(onScan: onScan)
    }

    @MainActor
    final class Coordinator: NSObject, DataScannerViewControllerDelegate {
        private let onScan: @MainActor (String) -> Void
        private var delivered = false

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
                    onScan(payload)
                    return
                }
            }
        }

        func dataScanner(_ dataScanner: DataScannerViewController, didAdd addedItems: [RecognizedItem], allItems: [RecognizedItem]) {
            deliver(addedItems, from: dataScanner)
        }

        func dataScanner(_ dataScanner: DataScannerViewController, didTapOn item: RecognizedItem) {
            deliver([item], from: dataScanner)
        }
    }
}
#endif
