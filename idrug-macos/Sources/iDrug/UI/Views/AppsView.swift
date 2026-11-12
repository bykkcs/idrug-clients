import SwiftUI

public struct AppsView: View {
    @ObservedObject var appState: AppState
    @Environment(\.materialTheme) var theme
    
    @State private var searchFilter: String = ""
    
    private var runningApps: [String] {
        var list = appState.currentPolicy.apps
        let systemRunning = SystemIntegration.runningApps()
        for app in systemRunning {
            if !list.contains(app) {
                list.append(app)
            }
        }
        if !searchFilter.isEmpty {
            list = list.filter { $0.localizedCaseInsensitiveContains(searchFilter) }
        }
        return list.sorted { a, b in
            let aSel = appState.currentPolicy.apps.contains(a)
            let bSel = appState.currentPolicy.apps.contains(b)
            if aSel != bSel { return aSel && !bSel }
            return a.localizedCaseInsensitiveCompare(b) == .orderedAscending
        }
    }
    
    public var body: some View {
        ScrollView(.vertical, showsIndicators: true) {
            VStack(alignment: .leading, spacing: 24) {
                // Head
                HStack {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("Приложения")
                            .font(.system(size: 30, weight: .bold))
                            .foregroundColor(theme.text)
                        Text("Выберите, где использовать VPN.")
                            .font(.system(size: 13))
                            .foregroundColor(theme.muted)
                    }
                    Spacer()
                    MaterialButton("Создать список", icon: "plus") {
                        appState.listModalName = ""
                        appState.renamingProfileId = nil
                        appState.showListModal = true
                    }
                }
                
                // Profile Selector Tiles
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 10) {
                        ForEach(appState.splitProfiles) { profile in
                            let active = appState.selectedSplitProfile?.id == profile.id
                            HStack(spacing: 8) {
                                Button(action: { appState.selectSplitProfile(profile) }) {
                                    HStack(spacing: 10) {
                                        IconView("apps", color: theme.primary, size: 20)
                                        VStack(alignment: .leading, spacing: 2) {
                                            Text(profile.name)
                                                .font(.system(size: 13, weight: .semibold))
                                                .foregroundColor(theme.text)
                                            let countStr = profile.policy.apps.isEmpty ? "" : " · \(profile.policy.apps.count)"
                                            Text("\(profile.policy.splitMode.displayName)\(countStr)")
                                                .font(.system(size: 11))
                                                .foregroundColor(theme.muted)
                                        }
                                    }
                                    .padding(.vertical, 12)
                                    .padding(.horizontal, 14)
                                }
                                .buttonStyle(.plain)
                                
                                if active {
                                    MaterialIconButton("pencil", size: 28) {
                                        appState.listModalName = profile.name
                                        appState.renamingProfileId = profile.id
                                        appState.showListModal = true
                                    }
                                    
                                    if appState.splitProfiles.count > 1 {
                                        MaterialIconButton("trash", size: 28) {
                                            appState.splitProfiles.removeAll(where: { $0.id == profile.id })
                                            if let first = appState.splitProfiles.first {
                                                appState.selectSplitProfile(first)
                                            }
                                        }
                                    }
                                }
                            }
                            .padding(.trailing, active ? 8 : 0)
                            .background(active ? theme.secondary : theme.container)
                            .clipShape(RoundedRectangle(cornerRadius: 18))
                        }
                    }
                }
                
                // Websites Mode Section
                VStack(alignment: .leading, spacing: 14) {
                    Text("САЙТЫ")
                        .font(.system(size: 11, weight: .bold))
                        .foregroundColor(theme.muted)
                    Text("Какие сайты открывать через VPN")
                        .font(.system(size: 20, weight: .bold))
                        .foregroundColor(theme.text)
                    
                    HStack(spacing: 12) {
                        modeTile(
                            glyph: "gauge",
                            title: "Только при необходимости",
                            subtitle: "Сайты с ограниченным доступом — через VPN, остальные — напрямую.",
                            isSelected: appState.currentPolicy.websiteMode == .smart
                        ) {
                            appState.currentPolicy.websiteMode = .smart
                            appState.saveCurrentSplitProfile()
                        }
                        
                        modeTile(
                            glyph: "shield-check",
                            title: "Все сайты",
                            subtitle: "Любой сайт открывается через выбранную локацию.",
                            isSelected: appState.currentPolicy.websiteMode == .global
                        ) {
                            appState.currentPolicy.websiteMode = .global
                            appState.saveCurrentSplitProfile()
                        }
                    }
                }
                .padding(24)
                .background(theme.container)
                .clipShape(RoundedRectangle(cornerRadius: 26))
                
                // Apps Mode Section
                VStack(alignment: .leading, spacing: 14) {
                    Text("ПРИЛОЖЕНИЯ")
                        .font(.system(size: 11, weight: .bold))
                        .foregroundColor(theme.muted)
                    Text("Где использовать VPN")
                        .font(.system(size: 20, weight: .bold))
                        .foregroundColor(theme.text)
                    
                    HStack(spacing: 12) {
                        modeTile(
                            glyph: "shield-check",
                            title: "Все приложения",
                            subtitle: "Использовать VPN во всех приложениях",
                            isSelected: appState.currentPolicy.splitMode == .all
                        ) {
                            appState.currentPolicy.splitMode = .all
                            appState.saveCurrentSplitProfile()
                        }
                        
                        modeTile(
                            glyph: "apps",
                            title: "Только выбранные",
                            subtitle: "Использовать VPN только в выбранных приложениях",
                            isSelected: appState.currentPolicy.splitMode == .only
                        ) {
                            appState.currentPolicy.splitMode = .only
                            appState.saveCurrentSplitProfile()
                        }
                        
                        modeTile(
                            glyph: "shield-off",
                            title: "Кроме выбранных",
                            subtitle: "Выбранные приложения работают напрямую",
                            isSelected: appState.currentPolicy.splitMode == .exclude
                        ) {
                            appState.currentPolicy.splitMode = .exclude
                            appState.saveCurrentSplitProfile()
                        }
                    }
                }
                .padding(24)
                .background(theme.container)
                .clipShape(RoundedRectangle(cornerRadius: 26))
                
                // Applications Picker (when not All)
                if appState.currentPolicy.splitMode != .all {
                    VStack(alignment: .leading, spacing: 16) {
                        HStack {
                            VStack(alignment: .leading, spacing: 3) {
                                Text("ДОСТУПНЫЕ ПРИЛОЖЕНИЯ")
                                    .font(.system(size: 11, weight: .bold))
                                    .foregroundColor(theme.muted)
                                Text("Выбрано: \(appState.currentPolicy.apps.count)")
                                    .font(.system(size: 20, weight: .bold))
                                    .foregroundColor(theme.text)
                            }
                            Spacer()
                            MaterialButton("Обновить", icon: "refresh") {
                                appState.objectWillChange.send()
                            }
                        }
                        
                        // Search bar
                        HStack(spacing: 8) {
                            IconView("search", color: theme.muted, size: 16)
                            TextField("Найти приложение", text: $searchFilter)
                                .textFieldStyle(.plain)
                                .font(.system(size: 13))
                        }
                        .padding(12)
                        .background(theme.surface)
                        .clipShape(RoundedRectangle(cornerRadius: 14))
                        
                        // Apps grid
                        LazyVGrid(columns: [GridItem(.adaptive(minimum: 180, maximum: 260), spacing: 8)], spacing: 8) {
                            ForEach(runningApps, id: \.self) { appName in
                                let isSelected = appState.currentPolicy.apps.contains(appName)
                                Button(action: {
                                    if isSelected {
                                        appState.currentPolicy.apps.removeAll(where: { $0 == appName })
                                    } else {
                                        appState.currentPolicy.apps.append(appName)
                                    }
                                    appState.manualAppsInput = appState.currentPolicy.apps.joined(separator: ", ")
                                    appState.saveCurrentSplitProfile()
                                }) {
                                    HStack(spacing: 10) {
                                        IconView("apps", color: theme.primary, size: 18)
                                        Text(appName)
                                            .font(.system(size: 13, weight: .medium))
                                            .foregroundColor(theme.text)
                                            .lineLimit(1)
                                        Spacer()
                                        IconView(isSelected ? "check" : "plus", color: isSelected ? theme.primary : theme.outline, size: 14)
                                    }
                                    .padding(.horizontal, 14)
                                    .padding(.vertical, 10)
                                    .background(isSelected ? theme.secondary : theme.surface)
                                    .clipShape(RoundedRectangle(cornerRadius: 14))
                                }
                                .buttonStyle(.plain)
                            }
                        }
                        
                        // Manual process input
                        VStack(alignment: .leading, spacing: 6) {
                            Text("Добавить вручную через запятую")
                                .font(.system(size: 11, weight: .semibold))
                                .foregroundColor(theme.muted)
                            
                            TextField("Safari, Telegram, Discord, Steam", text: $appState.manualAppsInput)
                                .textFieldStyle(.plain)
                                .font(.system(size: 13))
                                .padding(12)
                                .background(theme.surface)
                                .clipShape(RoundedRectangle(cornerRadius: 12))
                                .onSubmit {
                                    let parts = appState.manualAppsInput.components(separatedBy: ",")
                                        .map { $0.trimmingCharacters(in: .whitespaces) }
                                        .filter { !$0.isEmpty }
                                    appState.currentPolicy.apps = parts
                                    appState.saveCurrentSplitProfile()
                                }
                        }
                    }
                    .padding(24)
                    .background(theme.container)
                    .clipShape(RoundedRectangle(cornerRadius: 26))
                }
            }
            .padding(.bottom, 32)
        }
    }
    
    private func modeTile(glyph: String, title: String, subtitle: String, isSelected: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    IconView(glyph, color: isSelected ? theme.onPrimary : theme.primary, size: 22)
                    Spacer()
                    if isSelected {
                        IconView("check", color: theme.primary, size: 16)
                    }
                }
                Text(title)
                    .font(.system(size: 14, weight: .bold))
                    .foregroundColor(theme.text)
                Text(subtitle)
                    .font(.system(size: 12))
                    .foregroundColor(theme.muted)
                    .lineLimit(2)
            }
            .padding(16)
            .frame(maxWidth: .infinity, minHeight: 96, alignment: .topLeading)
            .background(isSelected ? theme.secondary : theme.high)
            .clipShape(RoundedRectangle(cornerRadius: 20))
            .overlay(
                RoundedRectangle(cornerRadius: 20)
                    .stroke(isSelected ? theme.primary : Color.clear, lineWidth: 1.5)
            )
        }
        .buttonStyle(.plain)
    }
}
