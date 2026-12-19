import Foundation
@preconcurrency import NetworkExtension

extension Client {
    // A SwiftUI ShareLink can read this on every refresh. Never decode rule tables here.
    var geoSummary: String {
        guard geoDate != nil else { return String(localized: "Встроенные базы") }
        let count = UserDefaults.standard.integer(forKey: "geo.v2.lastCount")
        return count > 0 ? String(localized: "API (\(count.formatted()) правил)") : "API"
    }

    var shouldRefreshGeo: Bool {
        #if targetEnvironment(simulator)
        // No packet tunnel can consume an automatic download here. Manual updates remain available.
        false
        #else
        vpnLoaded && vpnIssue == nil && inactive && !busy && !loginActive && !vpnBusy && restoreTask == nil &&
            Date().timeIntervalSince(geoDate ?? .distantPast) >= 86400 &&
            ((library.selectedSubscription?.official == true || library.resourceArchive == nil) && librarySummary.hasSmart
                || (!library.usesIDrugRules && !UserDefaults.standard.bool(forKey: "globalSites")
                    && current?.supportsLocalSmart == true))
        #endif
    }

    func refreshGeo(manual: Bool = false) async {
        guard !geoBusy else { return }
        if !manual {
            guard shouldRefreshGeo, Date().timeIntervalSince(lastGeoAttempt) > 3600 else { return }
        }
        geoBusy = true
        lastGeoAttempt = Date()
        defer {
            requestIdleReading()
            geoBusy = false
        }
        do {
            let result = try await ApiClient.fetchGeo()
            UserDefaults.standard.set(result.count, forKey: "geo.v2.lastCount")
            captureFootprint(.smartGeoReady)
            geoDate = Date()
            UserDefaults.standard.set(geoDate, forKey: "geo.v2.checked")
            geoFailure = nil
            record((result.changed ? "Базы обновлены" : "Базы актуальны") + " · \(result.count) правил")
        } catch {
            if Task.isCancelled || error is CancellationError || (error as? URLError)?.code == .cancelled {
                lastGeoAttempt = .distantPast
                return
            }
            let reason: String
            if case ApiError.serverError(let code) = error { reason = "HTTP \(code)" }
            else if case SubscriptionError.tooLarge = error { reason = String(localized: "превышен лимит правил") }
            else { reason = String(localized: "не удалось загрузить или проверить пакет") }
            geoFailure = String(localized: "Обновление не применено · \(reason)")
            record("Geo · " + reason)
        }
    }
}
