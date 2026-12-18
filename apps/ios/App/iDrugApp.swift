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
    @AppStorage("privacy.notice.v1") private var noticeRead = false

    var body: some Scene {
        WindowGroup {
            if noticeRead {
                application
            } else {
                NavigationStack {
                    Form {
                        Section("Подключение") {
                            Text("VPN направляет трафик через выбранный сервер. В режиме Smart часть соединений идёт напрямую. DNS-запросы обрабатывает выбранный резолвер.")
                        }
                        Section("Аккаунт и подписки") {
                            Text("iDrug использует данные аккаунта, срок подписки и идентификатор устройства для входа и проверки доступа. HWID можно отключить в настройках. При входе через Google используются Google Sign-In и Firebase Authentication.")
                            Text("Содержимое обращений получает поддержка. Подробная диагностика выключена по умолчанию. Вы сами решаете, делиться ли сводкой.")
                            #if IDRUG_SIDELOAD
                            Text("При оплате открывается сайт MulenPay. Для оформления передаются тариф и применённый промокод.")
                            #endif
                            Link("Политика конфиденциальности", destination: URL(string: "https://idrug.pw/privacy")!)
                        }
                        Button("Продолжить") { noticeRead = true }
                            .accessibilityIdentifier("privacy.continue")
                    }
                    .navigationTitle("Ваши данные")
                }
            }
        }
    }

    private var application: some View {
        Root(client: client)
                .preferredColorScheme(appearance == 0 ? nil : appearance == 1 ? .light : .dark)
                .onOpenURL { url in
                    if !client.googleCallback(url) {
                        client.handleURL(url)
                    }
                }
    }
}

enum SectionTab: Hashable {
    case connection, routing, account
}

// UIKit derives the next screen's Back button from the source navigation item.
// Leave SwiftUI in charge of the button, its frame, the history menu and the pop gesture.
private struct BackButtonSource: UIViewControllerRepresentable {
    final class Controller: UIViewController {
        override func didMove(toParent parent: UIViewController?) {
            super.didMove(toParent: parent)
            if parent != nil { configureSource() }
        }

        override func viewDidAppear(_ animated: Bool) {
            super.viewDidAppear(animated)
            configureSource()
        }

        private func configureSource() {
            guard let navigationController, let top = navigationController.topViewController else { return }
            var ancestor = parent
            while let owner = ancestor, owner !== navigationController {
                if owner === top {
                    let item = owner.navigationItem
                    guard item.backBarButtonItem == nil, item.backButtonDisplayMode != .minimal else { return }
                    item.backButtonDisplayMode = .minimal
                    return
                }
                ancestor = owner.parent
            }
        }
    }

    func makeUIViewController(context: Context) -> Controller { Controller() }
    func updateUIViewController(_ controller: Controller, context: Context) {}
}

extension View {
    func minimalSystemBackTitle() -> some View {
        background {
            BackButtonSource()
                .frame(width: 0, height: 0)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
        }
    }
}

struct Root: View {
    @ObservedObject var client: Client
    @Environment(\.scenePhase) var phase
    @AppStorage("liveVPN") private var liveVPN = true
    @AppStorage("autoUpdate") private var autoUpdate = true
    @AppStorage("hours") private var refreshHours = 6
    @State var tab = SectionTab.connection
    @State private var importSource: SubscriptionImportSource?
    private var importing: Bool { importSource != nil }
    @State var showDevices = false
    @State var showSupport = false
    @State var confirmingLogout = false
    @State private var refreshedAccount = false
    @State private var metricsVisible = false

    private enum PollMode { case stopped, visible, diagnostics }

    private var pollMode: PollMode {
        guard phase == .active, client.status == .connected else { return .stopped }
        return tab == .connection && metricsVisible && !showSupport && !importing ? .visible : .diagnostics
    }

    private var subscriptionInterval: Int? {
        guard phase == .active, autoUpdate, !importing, client.vpnLoaded, client.inactive,
              client.library.subscriptions.contains(where: { $0.source != nil }) else { return nil }
        return refreshHours
    }

    private var home: some View {
        ConnectionScreen(client: client, tab: $tab, importSource: $importSource, metricsVisible: $metricsVisible)
    }

    @ViewBuilder private var systemTabs: some View {
        if #available(iOS 18, *) {
            TabView(selection: $tab) {
                Tab("VPN", systemImage: "shield.lefthalf.filled", value: SectionTab.connection) {
                    NavigationStack { home.minimalSystemBackTitle() }
                }
                Tab("Маршруты", systemImage: "arrow.trianglehead.swap", value: SectionTab.routing) {
                    NavigationStack { RoutingView(client: client).minimalSystemBackTitle() }
                }
                Tab("Профиль", systemImage: "person.crop.circle", value: SectionTab.account) {
                    NavigationStack { account.minimalSystemBackTitle() }
                }
            }
        } else {
            TabView(selection: $tab) {
                NavigationStack { home.minimalSystemBackTitle() }
                    .tabItem { Label("VPN", systemImage: "shield.lefthalf.filled") }
                    .tag(SectionTab.connection)
                NavigationStack { RoutingView(client: client).minimalSystemBackTitle() }
                    .tabItem { Label("Маршруты", systemImage: "arrow.triangle.swap") }
                    .tag(SectionTab.routing)
                NavigationStack { account.minimalSystemBackTitle() }
                    .tabItem { Label("Профиль", systemImage: "person.crop.circle") }
                    .tag(SectionTab.account)
            }
        }
    }

    var body: some View {
        systemTabs
        .fixedTabBar()
        .tint(Color.drugLeaf)
        .adaptiveSelectionHaptic(trigger: tab)
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.didReceiveMemoryWarningNotification)) { _ in
            client.releasePresentationCache()
            Server.releaseBundledGeo()
        }
        .onChange(of: phase) { next in
            if next == .background {
                client.releasePresentationCache()
                Server.releaseBundledGeo()
            }
        }
        .onChange(of: liveVPN) { _ in client.updateLiveStatus(force: true) }
        .task(id: phase == .active && !importing && client.libraryReady, priority: .utility) {
            guard phase == .active, !importing, client.libraryReady else { return }
            // Let foreground restoration and pending imports take priority.
            do { try await Task.sleep(for: .seconds(2)) } catch { return }
            while !Task.isCancelled {
                if client.shouldRefreshGeo { await client.refreshGeo() }
                do { try await Task.sleep(for: .seconds(3601)) } catch { return }
            }
        }
        .task(id: phase) {
            guard phase == .active else { return }
            await client.restoreVPN()
            guard !Task.isCancelled else { return }
            if !refreshedAccount {
                if Vault.token != nil {
                    if await client.refreshAccount() {
                        refreshedAccount = true
                    }
                } else {
                    refreshedAccount = true
                }
            }
            guard !Task.isCancelled else { return }
            if !importing { client.autoRefresh() }
        }
        .task(id: subscriptionInterval, priority: .utility) {
            guard let hours = subscriptionInterval else { return }
            while !Task.isCancelled {
                let delay = client.nextSubscriptionCheck(hours: hours)
                do { try await Task.sleep(for: delay) } catch { return }
                guard !Task.isCancelled else { return }
                client.autoRefresh()
            }
        }
        .task(id: pollMode) { [pollMode] in
            guard pollMode != .stopped else { return }
            // Keep a low-frequency 60-second diagnostic snapshot when the counters are offscreen.
            let initialDelay: Duration = pollMode == .visible ? .milliseconds(250) : .seconds(60)
            do { try await Task.sleep(for: initialDelay) } catch { return }
            while !Task.isCancelled {
                client.poll()
                let delay = pollMode == .visible ? (ProcessInfo.processInfo.isLowPowerModeEnabled ? 5 : 2) : 60
                do { try await Task.sleep(for: .seconds(delay)) } catch { return }
            }
        }
        .sheet(isPresented: $showSupport) { SupportChat() }
        .modifier(SubscriptionImporter(client: client, source: $importSource))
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
