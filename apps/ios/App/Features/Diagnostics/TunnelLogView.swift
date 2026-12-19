import NetworkExtension
import SwiftUI
import UIKit
import UniformTypeIdentifiers

struct TunnelLogView: View {
    @ObservedObject var client: Client
    @ObservedObject private var log: ClientLog

    init(client: Client) {
        self.client = client
        self.log = client.log
    }

    @State private var copied = false
    @State private var confirmingClear = false
    @State private var showDetails = false
    @State private var showReport = false
    @Environment(\.scenePhase) private var phase

    private var empty: Bool {
        log.journal.isEmpty && log.tunnelEvents.isEmpty && !log.hasCrashEvents
    }

    private struct RefreshKey: Equatable {
        let loaded: Bool
        let status: NEVPNStatus
        let connectedAt: Date?
        let available: Bool
    }

    private var refreshKey: RefreshKey? {
        guard phase == .active else { return nil }
        return RefreshKey(loaded: client.vpnLoaded, status: client.status,
                          connectedAt: client.started, available: client.vpnIssue == nil)
    }

    var body: some View {
        List {
            memorySection
            Section("Состояние VPN") {
                LabeledContent("Статус", value: client.label)
                LabeledContent("Локации", value: client.library.servers.count.formatted())
                if let issue = client.vpnIssue {
                    Text(issue).font(.footnote).foregroundStyle(.secondary)
                }
                if let channel = log.ipcChannelName {
                    LabeledContent("Канал диагностики", value: channel)
                }
            }
            .labeledContentStyle(AdaptiveValueStyle())
            Section {
                DisclosureGroup("Сводка для поддержки", isExpanded: $showReport) {
                    if showReport { reportContent }
                }
            }
            Section {
                LabeledContent("Журнал приложения", value: log.journal.count.formatted())
                    .labeledContentStyle(AdaptiveValueStyle())
                LabeledContent("PacketTunnel", value: log.tunnelEvents.count.formatted())
                    .labeledContentStyle(AdaptiveValueStyle())
                Toggle(isOn: Binding(
                    get: { log.coreLogVerbose },
                    set: { client.setCoreLogVerbose($0) }
                )) {
                    Label("Подробный журнал", systemImage: "text.magnifyingglass")
                }
            } header: {
                Text("События")
            } footer: {
                Text("Подробные события могут содержать адреса и маршруты. Они доступны только при просмотре на устройстве.")
            }

            if empty {
                Section {
                    EmptyStateView(String(localized: "Событий пока нет"), systemImage: "list.bullet.rectangle")
                }
            } else {
                Section {
                    Toggle("Показать исходные события", isOn: $showDetails)
                } footer: {
                    Text("Скрывайте события перед записью экрана. В сводку попадают только технические показатели.")
                }
            }
            if !empty || log.appMemorySample != nil || log.memorySample != nil {
                Section {
                    Button("Очистить журнал", role: .destructive) { confirmingClear = true }
                        .confirmationDialog("Очистить журнал?", isPresented: $confirmingClear, titleVisibility: .visible) {
                            Button("Очистить", role: .destructive) {
                                showDetails = false
                                showReport = false
                                copied = false
                                client.clearJournal()
                            }
                            Button("Отмена", role: .cancel) {}
                        } message: {
                            Text("Сохранённые события и снимок последнего обрыва будут удалены.")
                        }
                }
            }
            if !empty && showDetails {
                // Keep the most relevant snapshot and controls ahead of long histories.
                logSection("Последний обрыв", entries: log.lastCrashEvents)
                logSection("Журнал приложения", entries: log.journal)
                logSection("PacketTunnel и ядро · UTC", entries: log.tunnelEvents)
            }
        }
        .navigationTitle("Журнал VPN")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button(action: refresh) {
                    Label("Обновить", systemImage: "arrow.clockwise")
                }
            }
        }
        .task(id: refreshKey) {
            // NavigationStack keeps this view alive across Home → app. Only
            // the active log needs a fresh sample after a VPN transition.
            guard refreshKey != nil, !Task.isCancelled else { return }
            refresh()
        }
        .onChange(of: phase) { if $0 != .active { showDetails = false } }
        .onDisappear { showDetails = false }
        .task(id: copied) {
            guard copied else { return }
            do { try await Task.sleep(for: .seconds(2)) } catch { return }
            copied = false
        }
    }

    private var memorySection: some View {
        Section {
            if let idle = client.idleMemorySummary {
                LabeledContent("В покое без VPN", value: idle)
                    .accessibilityIdentifier("memory.idle")
                if let heap = client.idleAllocatorSummary {
                    LabeledContent("Занято в malloc в покое", value: heap)
                }
            }
            LabeledContent("Приложение", value: log.appMemorySample?.current ?? String(localized: "Нет замера"))
                .accessibilityIdentifier("memory.app")
            if let sample = log.appMemorySample {
                if let peak = sample.peak {
                    LabeledContent("Пик приложения", value: peak)
                }
                LabeledContent("Замер приложения", value: sample.capturedAt.formatted(date: .omitted, time: .standard))
                    .accessibilityIdentifier("memory.app.timestamp")
            }
            if let sample = log.memorySample {
                LabeledContent("Замер VPN", value: sample.capturedAt.formatted(date: .omitted, time: .standard))
                Text(verbatim: sample.details)
                    .font(.callout)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("memory.tunnel")
                if let total = sample.pairedTotal {
                    LabeledContent("Вместе с VPN", value: "≈ \(total)")
                }
                if let maximum = sample.pairedMaximum {
                    LabeledContent("Максимум за сеанс", value: "≈ \(maximum)")
                }
            } else {
                LabeledContent("VPN", value: String(localized: "Нет замера"))
            }
        } header: {
            Text("Память")
        } footer: {
            Text("Показаны последние замеры. Память процесса включает системные расходы. malloc учитывает только выделенные блоки. Показания iDroid и симулятора могут отличаться от iPhone.")
        }
        .monospacedDigit()
        .labeledContentStyle(AdaptiveValueStyle())
    }

    private var reportContent: some View {
        let summary = client.diagnosticsReport
        return Group {
            ShareLink(item: summary) {
                Label("Поделиться сводкой", systemImage: "square.and.arrow.up")
            }
            Button {
                UIPasteboard.general.setItems(
                    [[UTType.utf8PlainText.identifier: summary]],
                    options: [.localOnly: true, .expirationDate: Date().addingTimeInterval(120)]
                )
                copied = true
            } label: {
                if copied {
                    Label("Скопировано на 2 минуты", systemImage: "checkmark.circle.fill")
                } else {
                    Label("Скопировать сводку", systemImage: "doc.on.doc")
                }
            }
            Text(verbatim: summary)
                .font(.caption.monospaced())
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    @ViewBuilder private func logSection(_ title: LocalizedStringKey, entries: [String]) -> some View {
        if !entries.isEmpty {
            Section(title) {
                ForEach(entries.indices.reversed(), id: \.self) { index in
                    Text(verbatim: entries[index])
                        .font(.caption.monospaced())
                        .textSelection(.enabled)
                        .privacySensitive()
                }
            }
        }
    }

    private func refresh() {
        client.poll(diagnostics: true)
        client.refreshTunnelJournal()
    }
}
