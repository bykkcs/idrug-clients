import SwiftUI

struct SiteSettings: View {
    @State private var policy = SitePolicy.preferences
    @Environment(\.dismiss) private var dismiss

    private var valid: Bool {
        (try? SitePolicy.domains(policy.direct)) != nil && (try? SitePolicy.domains(policy.proxy)) != nil
    }

    var body: some View {
        Form {
            Section {
                Picker("Сайты", selection: $policy.global) {
                    Text("По профилю").tag(false)
                    Text("Через VPN").tag(true)
                }
                .pickerStyle(.segmented)
            } footer: {
                Text(policy.global ? "Прямые выходы сайта отключены. Балансировка серверов сохраняется." : "Действуют правила выбранного профиля Xray. Ваши домены имеют приоритет.")
            }

            if !policy.global {
                Section("Напрямую") { editor($policy.direct) }
                Section("Всегда через VPN") { editor($policy.proxy) }
                Section {
                    Text("Укажите домены без https://, по одному в строке. Правило включает поддомены. При совпадении приоритет у VPN.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            }

            if !valid {
                Section {
                    Text("Проверьте домены. Используйте латиницу или Punycode, до 512 доменов в списке.")
                        .font(.footnote)
                        .foregroundStyle(.red)
                }
            }
        }
        .navigationTitle("Маршруты сайтов")
        .toolbar {
            ToolbarItem(placement: .confirmationAction) {
                Button("Сохранить") {
                    let d = UserDefaults.standard
                    d.set(policy.global, forKey: "globalSites")
                    d.set(policy.direct, forKey: "directSites")
                    d.set(policy.proxy, forKey: "proxySites")
                    dismiss()
                }
                .fontWeight(.semibold)
                .disabled(!valid)
            }
        }
    }

    private func editor(_ text: Binding<String>) -> some View {
        TextEditor(text: text)
            .font(.callout.monospaced())
            .frame(minHeight: 96)
            .autocorrectionDisabled()
            .textInputAutocapitalization(.never)
    }
}
