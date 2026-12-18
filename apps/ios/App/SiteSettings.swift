import SwiftUI

/// The provider owns full configurations. Only simple external Xray links
/// offer a switch. The saved preference survives switching to a managed profile.
struct SiteSettings: View {
    @ObservedObject var client: Client
    @AppStorage("globalSites") private var globalSites = false
    @State private var eligibleLegacyID: String?

    private var legacyCandidate: Server? {
        guard !client.library.usesIDrugRules, let server = client.current,
              !server.wire, server.supportsLocalSmart == nil else { return nil }
        return server
    }

    private var mode: SitePolicy.WebsiteMode {
        guard let server = client.current else { return .profile }
        let eligible = !server.wire && (server.supportsLocalSmart ?? (eligibleLegacyID == server.id))
        return .resolve(managed: client.library.usesIDrugRules, eligible: eligible, global: globalSites)
    }

    var body: some View {
        Section {
            if mode == .profile {
                LabeledContent {
                    Text("Правила подписки")
                } label: {
                    Label("Режим сайтов", systemImage: "lock.fill")
                }
                .accessibilityIdentifier("website.managed")
            } else {
                Picker("Режим сайтов", selection: $globalSites) {
                    Text("Smart iDrug").tag(false)
                    Text("Direct").tag(true)
                }
                .pickerStyle(.menu)
                .accessibilityIdentifier("website.mode")
                .adaptiveSelectionHaptic(trigger: globalSites)
                if mode == .smart {
                    NavigationLink("Правила доменов") { DomainRulesView() }
                }
            }
        } footer: {
            switch mode {
            case .profile:
                managedExplanation
                    .accessibilityIdentifier("website.managed.explanation")
            case .smart:
                Text("Smart iDrug выбирает маршрут по домену и IP. Часть сайтов открывается напрямую. Незнакомые адреса идут через VPN.")
            case .direct:
                Text("Весь трафик идёт через выбранный VPN без разделения по сайтам.")
            }
        }
        .task(id: legacyCandidate?.id) {
            eligibleLegacyID = nil
            guard let server = legacyCandidate else { return }
            let eligible = await ProfileWork.shared.perform { server.canUseLocalSmart() }
            guard !Task.isCancelled, eligible, legacyCandidate?.id == server.id else { return }
            eligibleLegacyID = server.id
        }
    }

    private var managedExplanation: Text {
        guard let server = client.current else { return Text("Выберите локацию на вкладке VPN.") }
        if server.wire {
            return Text("Для WireGuard и AmneziaWG маршруты определяет конфигурация туннеля.")
        }
        return Text("Для этой локации используются правила провайдера. Режим нельзя изменить.")
    }
}
