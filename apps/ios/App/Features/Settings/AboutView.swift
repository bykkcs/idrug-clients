import SwiftUI

struct AboutView: View {
    @State private var showLicense = false
    @Environment(\.dynamicTypeSize) private var typeSize

    private var appVersion: String {
        let short = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "1.1.2"
        let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "?"
        return "\(short) (\(build))"
    }

    var body: some View {
        let header = typeSize >= .xxLarge
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 8))
            : AnyLayout(HStackLayout(spacing: 14))
        List {
            Section {
                header {
                    Image("VPNMark")
                        .resizable()
                        .scaledToFit()
                        .frame(width: 48, height: 48)
                        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                        .accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("iDrug Connections")
                            .font(.title2.weight(.semibold))
                        Text("Версия \(appVersion)")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                }
                .padding(.vertical, 4)
                .accessibilityElement(children: .combine)
                .accessibilityAddTraits(.isHeader)
                .textSelection(.enabled)

                LabeledContent("Xray-core", value: "26.10.21")
                    .labeledContentStyle(AdaptiveValueStyle())
                LabeledContent("AmneziaWG", value: "3.1.20260814")
                    .labeledContentStyle(AdaptiveValueStyle())
                    .accessibilityIdentifier("about.amnezia")
                Button {
                    showLicense = true
                } label: {
                    SettingsLabel(title: "Лицензия AmneziaWG", symbol: "scroll.fill", color: .gray)
                }
            }

            Section("Конфиденциальность и аккаунт") {
                Link(destination: URL(string: "https://idrug.pw/privacy")!) {
                    SettingsLabel(title: "Политика конфиденциальности", symbol: "hand.raised.fill", color: .drugMint)
                }
                Link(destination: URL(string: "https://idrug.pw/terms")!) {
                    SettingsLabel(title: "Условия использования", symbol: "doc.text.fill", color: .drugLeaf)
                }
                Link(destination: URL(string: "https://idrug.pw/account-deletion")!) {
                    SettingsLabel(title: "Запрос удаления аккаунта", symbol: "person.crop.circle.badge.xmark", color: .orange)
                }
            }

            Section("Контакты") {
                LabeledContent("Разработчик", value: "iDrug")
                    .labeledContentStyle(AdaptiveValueStyle())
                Link(destination: URL(string: "https://idrug.pw/")!) {
                    LabeledContent("Сайт", value: "idrug.pw")
                        .labeledContentStyle(AdaptiveValueStyle())
                }
                Link(destination: URL(string: "mailto:idrugllc@gmail.com")!) {
                    LabeledContent("Почта", value: "idrugllc@gmail.com")
                        .labeledContentStyle(AdaptiveValueStyle())
                }
            }
        }
        .listStyle(.insetGrouped)
        .navigationTitle("О приложении")
        .navigationBarTitleDisplayMode(.inline)
        .sheet(isPresented: $showLicense) { LicenseSheet() }
    }
}

private struct LicenseSheet: View {
    @Environment(\.dismiss) private var dismiss
    @State private var license: String?

    var body: some View {
        NavigationStack {
            ScrollView {
                if let license {
                    Text(license)
                        .font(.callout.monospaced())
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding()
                } else {
                    ProgressView("Загрузка лицензии…")
                }
            }
            .navigationTitle("Лицензия AmneziaWG")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Готово") { dismiss() }
                }
            }
            .task {
                guard license == nil else { return }
                if let url = Bundle.main.url(forResource: "AmneziaLicense", withExtension: "txt"),
                   let text = try? String(contentsOf: url, encoding: .utf8) {
                    license = text
                } else {
                    license = String(localized: "Не удалось открыть текст лицензии AmneziaWG.")
                }
            }
        }
    }
}
