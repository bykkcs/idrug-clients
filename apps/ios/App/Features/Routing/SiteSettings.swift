import SwiftUI

/// The provider owns full configurations. Only simple external Xray links
/// offer a switch. The saved preference survives switching to a managed profile.
struct SiteSettings: View {
    @ObservedObject var client: Client
    @Environment(\.dynamicTypeSize) private var typeSize
    @AppStorage("globalSites") private var globalSites = false
    @State private var eligibleLegacyID: String?
    @State private var rejectedRules: DomainRulesView.RulesText?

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
        let currentMode = mode
        Section {
            if currentMode == .profile {
                managedMode
                    .labeledContentStyle(AdaptiveValueStyle())
                    .accessibilityIdentifier("website.managed")
            } else {
                modePicker
                    .accessibilityIdentifier("website.mode")
                if currentMode == .smart {
                    NavigationLink("Правила доменов") { DomainRulesView(rejected: $rejectedRules) }
                }
            }
        } footer: {
            switch currentMode {
            case .profile:
                managedExplanation
                    .accessibilityIdentifier("website.managed.explanation")
            case .smart:
                if rejectedRules != nil {
                    Label("Черновик не применён. Откройте «Правила доменов», чтобы исправить ошибку или отменить изменения.", systemImage: "exclamationmark.triangle")
                        .foregroundStyle(.primary)
                        .accessibilityIdentifier("routes.domains.rejected")
                }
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

    @ViewBuilder private var managedMode: some View {
        if let server = client.current {
            LabeledContent("Режим сайтов") {
                HStack(alignment: .firstTextBaseline, spacing: 4) {
                    Image(systemName: "lock.fill").font(.caption).accessibilityHidden(true)
                    if server.subscriptionID == nil { Text("По профилю") }
                    else { Text("Правила подписки") }
                }
            }
        } else {
            LabeledContent("Режим сайтов") { Text("Не выбрано") }
        }
    }

    @ViewBuilder private var modePicker: some View {
        let picker = Picker("Режим сайтов", selection: $globalSites) {
            Text("Smart iDrug").tag(false)
            Text("Direct").tag(true)
        }
        if typeSize >= .xxLarge {
            Text("Режим сайтов").accessibilityAddTraits(.isHeader)
            picker.labelsHidden().pickerStyle(.inline)
        } else {
            picker.pickerStyle(.menu)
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
