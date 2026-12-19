import CoreGraphics
import ImageIO
import SwiftUI

struct AccountIdentity: View {
    let name: String
    let detail: String
    let url: URL?
    let guest: Bool
    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(\.displayScale) private var scale
    @State private var thumbnail: CGImage?
    @State private var loadedURL: URL?

    var body: some View {
        let layout = typeSize >= .xxLarge
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 10))
            : AnyLayout(HStackLayout(spacing: 14))
        layout {
            avatar
                .frame(width: 56, height: 56)
                .clipShape(Circle())
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 4) {
                Text(name).font(.title3.weight(.semibold))
                if !detail.isEmpty {
                    Text(detail).font(.subheadline).foregroundStyle(.secondary)
                }
            }
            .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.vertical, 4)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isHeader)
        .task(id: url) {
            guard loadedURL != url else { return }
            loadedURL = nil
            thumbnail = nil
            guard let url else { return }
            let pixels = Int((56 * scale).rounded(.up))
            guard let image = try? await accountThumbnail(url: url, pixels: pixels),
                  !Task.isCancelled else { return }
            loadedURL = url
            thumbnail = image
        }
    }

    @ViewBuilder private var avatar: some View {
        if guest {
            Image(systemName: "person.crop.circle.fill")
                .resizable()
                .scaledToFit()
                .symbolRenderingMode(.hierarchical)
                .foregroundStyle(Color.drugLeaf)
        } else if loadedURL == url, let thumbnail {
            Image(decorative: thumbnail, scale: scale)
                .resizable()
                .scaledToFill()
        } else {
            Circle().fill(Color.drugForest)
                .overlay {
                    Text(String(name.prefix(1)).uppercased())
                        .font(.title.weight(.semibold))
                        .minimumScaleFactor(0.5)
                        .lineLimit(1)
                        .foregroundStyle(.white)
                }
        }
    }
}

// Decode only the display-sized thumbnail, outside the UI actor. No client headers or cookies.
@concurrent
private func accountThumbnail(url: URL, pixels: Int) async throws -> CGImage? {
    guard url.scheme == "https", url.user == nil, url.password == nil else { return nil }
    let request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 12)
    let (data, response) = try await ApiClient.bounded(request, limit: 2 * 1024 * 1024, cookies: false)
    try Task.checkCancellation()
    guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode),
          let source = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary) else { return nil }
    let options: [CFString: Any] = [
        kCGImageSourceCreateThumbnailFromImageAlways: true,
        kCGImageSourceCreateThumbnailWithTransform: true,
        kCGImageSourceShouldCacheImmediately: true,
        kCGImageSourceThumbnailMaxPixelSize: pixels
    ]
    return CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
}
