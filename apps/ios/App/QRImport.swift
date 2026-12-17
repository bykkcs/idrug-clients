import PhotosUI
import SwiftUI
import Vision
import ImageIO

struct QRImport: View {
    @Binding var raw: String
    @State private var photo: PhotosPickerItem?
    @State private var failed = false

    var body: some View {
        PhotosPicker(selection: $photo, matching: .images) {
            Label("QR-код из фото", systemImage: "qrcode")
        }
        .task(id: photo) {
            guard let item = photo else { return }
            let data = try? await item.loadTransferable(type: Data.self)
            guard !Task.isCancelled else { return }
            let result = await Task.detached(priority: .userInitiated) {
                guard let data, data.count <= 25 * 1024 * 1024,
                      let source = CGImageSourceCreateWithData(data as CFData, nil) else { return String?.none }
                let options: [CFString: Any] = [
                    kCGImageSourceCreateThumbnailFromImageAlways: true,
                    kCGImageSourceCreateThumbnailWithTransform: true,
                    kCGImageSourceThumbnailMaxPixelSize: 2048
                ]
                guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else { return nil }
                let request = VNDetectBarcodesRequest()
                request.symbologies = [.qr]
                try? VNImageRequestHandler(cgImage: image, options: [:]).perform([request])
                guard request.results?.count == 1 else { return nil }
                return request.results?.first?.payloadStringValue
            }.value
            guard !Task.isCancelled else { return }
            if let result, !result.isEmpty { raw = result } else { failed = true }
            photo = nil
        }
        .alert("Выберите изображение с одним читаемым QR-кодом", isPresented: $failed) {
            Button("ОК", role: .cancel) {}
        }
    }
}
