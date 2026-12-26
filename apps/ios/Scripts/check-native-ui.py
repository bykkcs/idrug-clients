#!/usr/bin/env python3
"""Source-level guardrails for this project's native SwiftUI visual design."""
from pathlib import Path
import re
import sys

app = Path(__file__).resolve().parents[1] / "App"
sources = {p.name: p.read_text(encoding="utf-8") for p in app.rglob("*.swift")}
if len(sources) != len(list(app.rglob("*.swift"))):
    sys.exit("Swift files with duplicate names in the application target")
def feature(name):
    members = {
        "Locations.swift": ["ConnectionControl.swift", "LocationCell.swift", "LocationLatency.swift"],
        "ApiClient.swift": ["SupportService.swift", "GeoService.swift", "HTTPTransport.swift"],
    }
    return "\n".join(sources.get(item, "") for item in [name, *members.get(name, [])])
errors = []
for name, source in sources.items():
    for pattern in (
        r"\bWKWebView\b",
        r"\bLinearGradient\s*\(",
        r"\bliquidGlass(?:Orb|Capsule|FAB)\b",
        r"\bScrollTabBarVisibilityModifier\b",
        r"\.shadow\s*\(",
        r"\.blur\s*\(",
        r"\.toolbar\(\.hidden,\s*for:\s*\.tabBar\)",
    ):
        if re.search(pattern, source):
            errors.append(f"{name}: disallowed UI pattern: {pattern}")
    if name != "Glass.swift" and re.search(r"\.glassEffect\s*\(", source):
        errors.append(f"{name}: review Liquid Glass functional surfaces in Glass.swift")

for name, patterns in {
    "Glass.swift": ["buttonStyle(.glass)", ".glassEffect(.regular", ".buttonBorderShape(.circle)",
                    ".tabBarMinimizeBehavior(.never)", "safeAreaBar(edge: .bottom", "safeAreaInset(edge: .bottom"],
    "iDrugApp.swift": ["TabView(selection: $tab)", "NavigationStack", "arrow.trianglehead.swap", "arrow.triangle.swap"],
    "Account.swift": ['"tab.support"', '"profile.settings"', "SettingsScreen(client: client)", "LinkedAccounts(client: client)"],
    "TunnelLogView.swift": [".task(id: refreshKey)", '"memory.app"', '"memory.app.timestamp"', '"memory.tunnel"'],
    "LinkedAccounts.swift": ["Привязать Telegram", "Привязать Google"],
    "SubscriptionCard.swift": ["DisclosureGroup {", '"subscription.refresh"', '"subscription.notice"', "if subscription.isCustom", "SubscriptionMenu(client:"],
    "Support.swift": [".bottomControlBar", ".chatComposerSurface()", '"support.message"', '"support.send"', "SupportChatSession()"],
    "ConnectionControl.swift": ['Button(action: performAction)', '"power.circle.fill"', '"stop.circle.fill"',
                               '"vpn.power"', '"vpn.servers"', 'Color.drugMint : Color.secondary', '.buttonStyle(.plain)',
                               'SessionMetrics(start: started,'],
    "RoutingView.swift": ['"routes.domains.cancel"', '"routes.dns.application"', '"routes.dns.explanation"'],
    "SubscriptionMenu.swift": ['"subscription.rename"', '"subscription.changeURL"', '"subscription.remove"', '.confirmationDialog('],
    "Benefits.swift": ["getReferrals(", "Реферальная программа"],
    "ImportedLocations.swift": ["List(selection: $selected)", ".confirmationDialog("],
    "SiteSettings.swift": ['"website.managed"', '"website.mode"', 'Text("Smart iDrug")', 'Text("Direct")'],
    "SubscriptionImporter.swift": ["LiveQRScannerSheet", ".fileImporter(", "UIPasteboard.general", "client.install(input,"],
    "Locations.swift": ['"import.clipboard"', '"import.qr"', '"import.file"', "ConnectionControl(", "client.locationCatalogue(", "Другие подписки", 'section.accessibilityID',
                        "LocationGridRows.columnCount(", ".onGeometryChange(for: Int.self)", '"locations.tile.menu"', "dynamicTypeSize.isAccessibilitySize", '"import.add"', '"locations.menu"', "SubscriptionCard(client: client,", "SubscriptionRefreshButton(client: client,", "ToolbarItem(placement: .topBarTrailing)", ".lineLimit(2, reservesSpace: true)",
                        '"locations.tile"', '"locations.row"', ".accessibilityDifferentiateWithoutColor", ".isSelected", "activeID == item.id"],
}.items():
    for pattern in patterns:
        if pattern not in feature(name):
            errors.append(f"{name}: missing expected native pattern: {pattern}")

for name, patterns in {
    "iDrugApp.swift": ["SectionTab.settings", "withSupport(", "GlobalSupportButton", "BackButtonSource", "backButtonDisplayMode"],
    "ConnectionControl.swift": ["performAction()", ".glassEffect(", ".buttonStyle(.glass", "if connected, let start = started"],
    "Support.swift": [".onTapGesture"],
    "SubscriptionImporter.swift": ["ProfileTextInput", "import.submit", "replacesList("],
    "Locations.swift": ["SubscriptionDetails(", "LocationFilter", ".searchable(", "vpn.search.stop", 'Picker("Фильтр"', 'Text("Все")', 'Text("Smart")',
                        ".safeAreaInset(edge: .bottom", ".refreshable", "import.manual", 'Text("Выбрано ·', 'Label(connectedHere ?'],
    "ApiClient.swift": ["/api/v1/family"],
    "Account.swift": ["Семья и рефералы"],
    "SettingsScreen.swift": ["locationsGrid", "RemoveLibraryButton("],
}.items():
    for pattern in patterns:
        if pattern in feature(name):
            errors.append(f"{name}: duplicate or obsolete control: {pattern}")

for marker in ('"tab.support"', '"profile.settings"', '"import.add"', '"locations.menu"', '"vpn.power"', 'Button(action: performAction)',
               '"import.clipboard"', '"import.qr"', '"import.file"', '"subscription.refresh"', 'client.reload(id:', '@AppStorage("locationsGrid")'):
    if sum(source.count(marker) for source in sources.values()) != 1:
        errors.append(f"Expected a single owner of {marker}")

if errors:
    sys.exit("\n".join(errors))
print("Native SwiftUI source guard: PASS")
