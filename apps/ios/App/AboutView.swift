import SwiftUI

struct AboutView: View {
    @State private var showLicense = false

    private var appVersion: String {
        let short = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "1.1.2"
        let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "?"
        return "\(short) (\(build))"
    }

    private var licenseText: String {
        guard let url = Bundle.main.url(forResource: "AmneziaLicense", withExtension: "txt"),
              let text = try? String(contentsOf: url, encoding: .utf8) else {
            return "AmneziaWG Go — MIT License."
        }
        return text
    }

    var body: some View {
        List {
            Section {
                HStack(spacing: 14) {
                    Image("VPNMark")
                        .resizable()
                        .frame(width: 48, height: 48)
                        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                    VStack(alignment: .leading, spacing: 2) {
                        Text("iDrug Connections")
                            .font(.headline)
                        Text("Версия \(appVersion)")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                }
                .padding(.vertical, 4)

                LabeledContent("Xray-core", value: "26.10.21")
                LabeledContent("AmneziaWG", value: "3.1.20260814")
            } header: {
                Text("Приложение и ядра")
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
                Button {
                    showLicense = true
                } label: {
                    SettingsLabel(title: "Лицензия AmneziaWG", symbol: "scroll.fill", color: .gray)
                }
            }

            Section("Контакты") {
                LabeledContent("Разработчик", value: "iDrug")
                Link(destination: URL(string: "https://idrug.pw/")!) {
                    LabeledContent("Сайт", value: "idrug.pw")
                }
                Link(destination: URL(string: "mailto:idrugllc@gmail.com")!) {
                    LabeledContent("Почта", value: "idrugllc@gmail.com")
                }
            }
        }
        .listStyle(.insetGrouped)
        .softScrollEdge()
        .navigationTitle("О приложении")
        .navigationBarTitleDisplayMode(.inline)
        .sheet(isPresented: $showLicense) {
            NavigationStack {
                ScrollView {
                    Text(licenseText)
                        .font(.caption.monospaced())
                        .textSelection(.enabled)
                        .padding()
                }
                .navigationTitle("Лицензия AmneziaWG")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Готово") { showLicense = false }
                    }
                }
            }
        }
    }
}
