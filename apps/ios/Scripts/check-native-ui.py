#!/usr/bin/env python3
"""Source-level guardrails for this project's native SwiftUI visual design."""
from pathlib import Path
import re
import sys

app = Path(__file__).resolve().parents[1] / "App"
sources = {p.name: p.read_text(encoding="utf-8") for p in app.glob("*.swift")}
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
    "Glass.swift": [".buttonStyle(.glass)", ".buttonStyle(.glassProminent)", ".buttonBorderShape(.circle)", ".tabBarMinimizeBehavior(.never)", '"tab.support"'],
    "iDrugApp.swift": ["TabView(selection: $tab)", "NavigationStack", ".safeAreaInset(edge: .bottom", "withSupport(home)", "withSupport(account)", "withSupport(settings)", "withSupport(RoutingView"],
    "Locations.swift": ["connectionButtonStyle(connected:", "dynamicTypeSize.isAccessibilitySize", '"import.add"', '"import.manual"'],
}.items():
    for pattern in patterns:
        if pattern not in sources.get(name, ""):
            errors.append(f"{name}: missing expected native pattern: {pattern}")

if errors:
    sys.exit("\n".join(errors))
print("Native SwiftUI source guard: PASS")
