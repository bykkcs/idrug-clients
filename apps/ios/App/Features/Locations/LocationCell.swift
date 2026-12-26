import SwiftUI
import UIKit

/// A section owns the grid/list layout and exposes the same actions in both.
/// Client is used only for commands. Its changing flags are passed as values
/// by ConnectionScreen, so rows never subscribe to unrelated account events.
struct LocationRows: View {
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.accessibilityDifferentiateWithoutColor) private var differentiateWithoutColor
    @Environment(\.colorSchemeContrast) private var contrast
    let client: Client
    let servers: [LocationRow]
    let gridColumns: Int
    let selectedID: String
    let activeID: String?
    let generation: UUID?
    let canSelect: Bool
    let removalBlocked: Bool
    let testing: Bool
    let reserveLatency: Bool
    @ObservedObject var readings: LocationLatency.Readings
    @Binding var pendingRemoval: ManualRemoval?
    @Binding var inspectingServer: LocationRow?
    let select: (String) -> Void
    let measure: (LocationRow) -> Void

    private var markSelection: Bool { differentiateWithoutColor || contrast == .increased }
    private var latency: [String: Int] { readings.values }

    var body: some View {
        if gridColumns > 1 {
            // Give List a separate, reusable row per group of tiles. The last row
            // keeps empty columns so a lone entry has the same width as the rest.
            ForEach(LocationGridRows(servers, columns: gridColumns)) { row in
                HStack(spacing: LocationGridRows.spacing) {
                    ForEach(0..<gridColumns, id: \.self) { column in
                        let index = row.index + column
                        if index < servers.count {
                            let item = servers[index]
                            serverGridCard(item)
                                .modifier(removal(for: item))
                                .id(item.id)
                                .frame(minWidth: 0, maxWidth: .infinity)
                        } else {
                            Color.clear
                                .frame(minWidth: 0, maxWidth: .infinity)
                                .accessibilityHidden(true)
                        }
                    }
                }
                // Propose the tallest tile's intrinsic height to the full row.
                .fixedSize(horizontal: false, vertical: true)
                .listRowBackground(Color.clear)
                .listRowSeparator(.hidden)
                .listRowInsets(EdgeInsets(top: 5, leading: 0, bottom: 5, trailing: 0))
            }
        } else {
            ForEach(servers) { item in
                serverRow(item).modifier(removal(for: item))
            }
        }
    }

    private func removal(for server: LocationRow) -> ServerRemoval {
        let manual = server.subscriptionID == nil
        return ServerRemoval(client: client, id: server.id, title: manual ? server.displayName.title : "",
                             manual: manual, removal: $pendingRemoval)
    }

    private func requestMeasurement(_ item: LocationRow) {
        guard client.library.generation == generation else { return }
        measure(item)
    }

    private func toggleFavorite(_ item: LocationRow) {
        guard client.library.generation == generation else { return }
        client.toggleFavorite(item.id)
    }

    private func requestRemoval(_ item: LocationRow) {
        guard client.library.generation == generation, item.subscriptionID == nil, !client.locationRemovalBlocked else { return }
        pendingRemoval = ManualRemoval(ids: [item.id], generation: generation)
    }

    private func locationBackground(selected: Bool, active: Bool) -> some View {
        Color(uiColor: .secondarySystemGroupedBackground)
            .overlay {
                if selected { Color.drugLeaf.opacity(active ? 0.21 : 0.14) }
            }
    }

    private func protocolLabel(_ item: LocationRow, active: Bool, compact: Bool) -> some View {
        HStack(spacing: 4) {
            if active {
                Image(systemName: "shield.fill")
                    .foregroundStyle(Color.drugMint)
                    .accessibilityHidden(true)
            }
            if compact {
                ViewThatFits(in: .horizontal) {
                    Text(verbatim: item.protocolSummary).fixedSize()
                    Text(verbatim: item.family)
                }
                .accessibilityLabel(Text(verbatim: item.protocolSummary))
            } else {
                Text(verbatim: item.protocolSummary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .font(.caption)
        .foregroundStyle(.secondary)
    }

    @ViewBuilder private func markers(_ item: LocationRow, selected: Bool) -> some View {
        if item.favorite {
            Image(systemName: "star.fill")
                .font(.caption)
                .foregroundStyle(Color.drugLeaf)
                .fixedSize()
                .accessibilityLabel("Избранное")
        }
        if selected && markSelection {
            Image(systemName: "checkmark.circle.fill")
                .font(.caption)
                .foregroundStyle(.primary)
                .fixedSize()
                .accessibilityHidden(true) // The button already has the selected trait.
        }
    }

    private func serverGridCard(_ item: LocationRow) -> some View {
        let display = item.displayName
        let selected = item.id == selectedID
        let connectedHere = activeID == item.id
        let title = display.title

        // Keep the entire header and the entire body independently actionable.
        // A trailing menu column would leave a dead strip beside the title.
        return VStack(spacing: 0) {
            Menu {
                Section {
                    serverMenuButtons(item)
                } header: {
                    Text(verbatim: title)
                }
            } label: {
                HStack(spacing: 4) {
                    Text(verbatim: display.icon).font(.title2).fixedSize()
                    markers(item, selected: selected)
                    Spacer(minLength: 0)
                    Image(systemName: "ellipsis")
                        .font(.body.weight(.medium))
                        .foregroundStyle(Color.secondary)
                        .frame(minWidth: 44, minHeight: 44)
                }
                .padding(.leading, 12)
                .frame(minWidth: 0, maxWidth: .infinity, minHeight: 44)
                .contentShape(Rectangle())
            }
            .menuOrder(.fixed)
            .buttonStyle(.borderless)
            .accessibilityLabel("Действия для \(title)")
            .accessibilityValue(item.favorite ? Text("Избранное") : Text(""))
            .accessibilityIdentifier("locations.tile.menu")

            Button {
                guard client.library.generation == generation else { return }
                select(item.id)
            } label: {
                VStack(alignment: .leading, spacing: 8) {
                    Text(verbatim: display.body.isEmpty ? item.family : display.body)
                        .font(.subheadline.weight(selected ? .bold : .medium))
                        .multilineTextAlignment(.leading)
                        .lineLimit(2, reservesSpace: true)
                        .truncationMode(.middle)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityLabel(Text(verbatim: title))
                    VStack(alignment: .leading, spacing: 3) {
                        protocolLabel(item, active: connectedHere, compact: true)
                        // Reserve the same row for every tile once the user measures latency.
                        if reserveLatency {
                            if let ms = latency[item.id] {
                                latencyBadge(ms)
                            } else {
                                Text("—").hidden()
                            }
                        }
                    }
                    .font(.caption)
                    .lineLimit(1)
                }
                .padding([.horizontal, .bottom], 12)
                .padding(.top, 4)
                .frame(minWidth: 0, maxWidth: .infinity, minHeight: 44, maxHeight: .infinity, alignment: .topLeading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(!canSelect)
            .accessibilityIdentifier("locations.tile")
            .accessibilityAddTraits(selected ? .isSelected : [])
            .accessibilityValue(connectedHere ? Text("Подключено") : Text(""))
            .accessibilitySortPriority(1)
        }
        .accessibilityElement(children: .contain)
        .background {
            locationBackground(selected: selected, active: connectedHere)
                .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
        }
    }

    private func serverRow(_ item: LocationRow) -> some View {
        let display = item.displayName
        let selected = item.id == selectedID
        let connectedHere = activeID == item.id
        let ms = latency[item.id]
        let stackDetails = dynamicTypeSize >= .xxLarge
        let title = dynamicTypeSize.isAccessibilitySize ? display.title : (display.body.isEmpty ? item.family : display.body)

        return Button {
            guard client.library.generation == generation else { return }
            select(item.id)
        } label: {
            HStack(alignment: .firstTextBaseline, spacing: 10) {
                if !dynamicTypeSize.isAccessibilitySize {
                    Text(verbatim: display.icon).font(.title3).fixedSize()
                }
                VStack(alignment: .leading, spacing: 4) {
                    Text(verbatim: title)
                        .font(.body.weight(selected ? .semibold : .regular))
                        .multilineTextAlignment(.leading)
                        .fixedSize(horizontal: false, vertical: true)
                    protocolLabel(item, active: connectedHere, compact: false)
                    if stackDetails {
                        if item.favorite || (selected && markSelection) {
                            HStack(spacing: 6) { markers(item, selected: selected) }
                        }
                        if let ms { latencyBadge(ms) }
                    }
                }
                Spacer(minLength: 0)
                if !stackDetails {
                    markers(item, selected: selected)
                    if let ms { latencyBadge(ms).fixedSize() }
                }
            }
            .padding(.vertical, 3)
            .frame(minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .listRowBackground(locationBackground(selected: selected, active: connectedHere))
        .accessibilityIdentifier("locations.row")
        .accessibilityAddTraits(selected ? .isSelected : [])
        .accessibilityValue(connectedHere ? Text("Подключено") : Text(""))
        .disabled(!canSelect)
        .swipeActions(edge: .leading, allowsFullSwipe: true) {
            if item.subscriptionID == nil {
                Button {
                    toggleFavorite(item)
                } label: {
                    Label(item.favorite ? "Убрать" : "Избранное", systemImage: item.favorite ? "star.slash" : "star.fill")
                }
                .tint(.yellow)
            }
        }
        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
            if item.subscriptionID == nil {
                Button(role: .destructive) {
                    requestRemoval(item)
                } label: {
                    Label("Удалить", systemImage: "trash")
                }
                .disabled(removalBlocked)

                Button {
                    requestMeasurement(item)
                } label: {
                    Label("Пинг", systemImage: "speedometer")
                }
                .tint(.drugLeaf)
                .disabled(testing || item.wire)
            }
        }
        .contextMenu {
            serverMenuButtons(item)
        }
        .accessibilityActions {
            serverMenuButtons(item)
        }
    }

    @ViewBuilder private func serverMenuButtons(_ item: LocationRow) -> some View {
        Button {
            toggleFavorite(item)
        } label: {
            Label(item.favorite ? "Убрать из избранного" : "Добавить в избранное", systemImage: item.favorite ? "star.slash" : "star")
        }

        Button {
            requestMeasurement(item)
        } label: {
            Label("Проверить задержку", systemImage: "speedometer")
        }
        .disabled(testing || item.wire)

        if item.subscriptionID == nil {
            Button {
                if client.library.generation == generation { inspectingServer = item }
            } label: {
                Label("Параметры профиля", systemImage: "doc.text.magnifyingglass")
            }
            Divider()
            Button(role: .destructive) {
                requestRemoval(item)
            } label: {
                Label("Удалить локацию", systemImage: "trash")
            }
            .disabled(removalBlocked)
        }
    }

    @ViewBuilder private func latencyBadge(_ ms: Int) -> some View {
        let color: Color = ms < 0 ? .secondary : ms < 120 ? .drugMint : .primary
        let value = ms < 0 ? "" : ms.formatted()
        Text(ms < 0 ? "—" : String(localized: "\(value) мс"))
            .font(.caption.monospacedDigit().weight(.semibold))
            .foregroundStyle(color)
            .lineLimit(dynamicTypeSize.isAccessibilitySize ? nil : 1)
            .accessibilityLabel(ms < 0 ? Text("Нет ответа TCP") : Text("Задержка \(value) мс"))
    }
}
