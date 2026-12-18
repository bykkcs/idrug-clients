import NetworkExtension
import SafariServices
import SwiftUI
import UIKit

struct LoginBrowser: UIViewControllerRepresentable {
    let url: URL
    let onFinish: @MainActor @Sendable () -> Void

    final class Coordinator: NSObject, SFSafariViewControllerDelegate {
        let onFinish: @MainActor @Sendable () -> Void
        init(onFinish: @escaping @MainActor @Sendable () -> Void) { self.onFinish = onFinish }

        nonisolated func safariViewControllerDidFinish(_ controller: SFSafariViewController) {
            let finish = onFinish
            Task { @MainActor in finish() }
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator(onFinish: onFinish) }

    func makeUIViewController(context: Context) -> SFSafariViewController {
        let controller = SFSafariViewController(url: url)
        controller.delegate = context.coordinator
        return controller
    }
    func updateUIViewController(_ controller: SFSafariViewController, context: Context) {}
}

@main struct DrugApp: App {
    @UIApplicationDelegateAdaptor(AppDelegate.self) var delegate
    @StateObject private var client = Client()
    @AppStorage("appearance") var appearance = 0

    var body: some Scene {
        WindowGroup {
            Root(client: client)
                .preferredColorScheme(appearance == 0 ? nil : appearance == 1 ? .light : .dark)
                .onOpenURL { url in
                    if !client.googleCallback(url) {
                        client.handleURL(url)
                    }
                }
        }
    }
}

enum SectionTab: Hashable {
    case connection, routing, account, settings
}

struct Root: View {
    @ObservedObject var client: Client
    @Environment(\.scenePhase) var phase
    @AppStorage("liveVPN") private var liveVPN = true
    @State var tab = SectionTab.connection
    @State var importing = false
    @State var showDevices = false
    @State var showSupport = false
    @State var confirmingLogout = false
    @State private var refreshedAccount = false

    private var home: some View {
        ConnectionScreen(client: client, tab: $tab, importing: $importing)
    }

    private var settings: some View {
        SettingsScreen(client: client)
    }

    // The safe-area inset reserves space for the one floating support action.
    // The standard tab bar and navigation stacks own all other chrome.
    private func withSupport<Content: View>(_ content: Content) -> some View {
        content.safeAreaInset(edge: .bottom, alignment: .trailing, spacing: 0) {
            GlobalSupportButton { showSupport = true }
        }
    }

    @ViewBuilder private var systemTabs: some View {
        if #available(iOS 18, *) {
            TabView(selection: $tab) {
                Tab("VPN", systemImage: "shield.lefthalf.filled", value: SectionTab.connection) {
                    NavigationStack { withSupport(home) }
                }
                Tab("Маршруты", systemImage: "point.3.connected.trianglepath.dotted", value: SectionTab.routing) {
                    NavigationStack { withSupport(RoutingView(client: client)) }
                }
                Tab("Профиль", systemImage: "person.crop.circle", value: SectionTab.account) {
                    NavigationStack { withSupport(account) }
                }
                Tab("Настройки", systemImage: "gearshape", value: SectionTab.settings) {
                    NavigationStack { withSupport(settings) }
                }
            }
        } else {
            TabView(selection: $tab) {
                NavigationStack { withSupport(home) }
                    .tabItem { Label("VPN", systemImage: "shield.lefthalf.filled") }
                    .tag(SectionTab.connection)
                NavigationStack { withSupport(RoutingView(client: client)) }
                    .tabItem { Label("Маршруты", systemImage: "point.3.connected.trianglepath.dotted") }
                    .tag(SectionTab.routing)
                NavigationStack { withSupport(account) }
                    .tabItem { Label("Профиль", systemImage: "person.crop.circle") }
                    .tag(SectionTab.account)
                NavigationStack { withSupport(settings) }
                    .tabItem { Label("Настройки", systemImage: "gearshape") }
                    .tag(SectionTab.settings)
            }
        }
    }

    var body: some View {
        systemTabs
        .fixedTabBar()
        .tint(Color.drugLeaf)
        .adaptiveSelectionHaptic(trigger: tab)
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.didReceiveMemoryWarningNotification)) { _ in
            Server.releaseBundledGeo()
        }
        .onChange(of: phase) { next in
            if next == .background { Server.releaseBundledGeo() }
        }
        .onChange(of: liveVPN) { _ in client.updateLiveStatus(force: true) }
        .task(id: phase) {
            if phase == .active { await client.refreshGeo() }
        }
        .task(id: phase) {
            guard phase == .active else { return }
            await client.restoreVPN()
            guard !Task.isCancelled else { return }
            if !refreshedAccount {
                refreshedAccount = true
                if let token = Vault.token {
                    client.run { try await client.refresh(token) }
                }
            }
            while !Task.isCancelled {
                client.autoRefresh()
                do { try await Task.sleep(for: .seconds(60)) } catch { return }
                client.updateLiveStatus()
            }
        }
        .task(id: phase == .active && client.status == .connected) {
            guard phase == .active, client.status == .connected else { return }
            while !Task.isCancelled {
                client.poll()
                let delay = tab == .connection && !showSupport ? (ProcessInfo.processInfo.isLowPowerModeEnabled ? 5 : 2) : 5
                do { try await Task.sleep(for: .seconds(delay)) } catch { return }
            }
        }
        .sheet(isPresented: $showSupport) { SupportChat() }
        .sheet(isPresented: $importing) { SubscriptionImporter(client: client) }
        .sheet(isPresented: $showDevices) { deviceSheet }
        .sheet(
            isPresented: Binding(
                get: { client.safariURL != nil },
                set: { if !$0 && client.safariURL != nil { client.cancelLogin() } }
            )
        ) {
            if let url = client.safariURL {
                LoginBrowser(url: url) {
                    client.cancelLogin()
                }
                .ignoresSafeArea()
            }
        }
        .alert(
            "iDrug Connections",
            isPresented: Binding(
                get: { client.warning != nil && !showDevices && !showSupport && !importing },
                set: { if !$0 { client.warning = nil } }
            )
        ) {
            Button("ОК", role: .cancel) {}
        } message: {
            Text(client.warning ?? "")
        }
    }
}
