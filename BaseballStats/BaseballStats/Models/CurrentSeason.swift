//
//  CurrentSeason.swift
//  BaseballStats
//
//  The season the app calls "this season" — read from the service, not the calendar.
//

import Foundation

/// The season every "current season" screen and rule uses: the latest season with games
/// played (the server's `GET /season/current`, `data_service.display_season`).
///
/// ⚠️ WHY NOT THE CALENDAR YEAR. From Jan 1 until the new season's first games there is no
/// season for the calendar year: read that way, every active player turned "Retired" (his
/// latest season, 2026, was older than 2027), the profile dropped its Overview, Leaders and
/// Standings opened on an empty 2027, and a 2026 cell the server left unknown started
/// counting as 0 in career totals. Schedules, live scores and the live postseason still use
/// the calendar — they are about today, not about "this season".
///
/// HOW IT'S KNOWN. Read once per launch and remembered across launches. Until the service
/// answers (first launch, offline), and when the remembered answer is more than three days
/// old, it guesses: the previous season in January–March, the calendar year from April —
/// right every year but the few days between Opening Day and April 1 on a first launch.
enum CurrentSeason {

    private static let lock = NSLock()
    private static let storeKey = "currentSeason.v1"
    private static let trustFor: TimeInterval = 3 * 24 * 3600
    // Read synchronously from view models and view bodies on whatever actor they run on,
    // written once per launch behind the lock (the same shape as `RetrosheetCoverage`).
    nonisolated(unsafe) private static var fetched: Int?
    nonisolated(unsafe) private static var didLoad = false

    /// The season to treat as current.
    static var year: Int {
        lock.lock(); defer { lock.unlock() }
        if let fetched { return fetched }
        return remembered() ?? guess()
    }

    /// Previous season in January–March (Eastern), the calendar year from April.
    static func guess(now: Date = Date()) -> Int {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(identifier: "America/New_York") ?? .current
        let parts = cal.dateComponents([.year, .month], from: now)
        let year = parts.year ?? 2026
        return (parts.month ?? 12) < 4 ? year - 1 : year
    }

    /// Read the service's answer once per launch. A failure keeps the remembered or guessed
    /// value for the rest of the session rather than retrying on every screen.
    static func ensureLoaded(api: APIClient = .shared) async {
        lock.lock()
        let already = didLoad
        didLoad = true
        lock.unlock()
        if already { return }
        guard let season = try? await api.getCurrentSeason(), (1871...2200).contains(season) else { return }
        lock.lock()
        fetched = season
        lock.unlock()
        UserDefaults.standard.set(["season": season, "at": Date().timeIntervalSince1970], forKey: storeKey)
    }

    /// The last answer, if it's recent enough to trust.
    private static func remembered() -> Int? {
        guard let d = UserDefaults.standard.dictionary(forKey: storeKey),
              let season = d["season"] as? Int, let at = d["at"] as? Double,
              Date().timeIntervalSince1970 - at < trustFor else { return nil }
        return season
    }

    #if DEBUG
    /// Tests only: set (or clear) the session's answer.
    static func setForTesting(_ season: Int?) {
        lock.lock(); fetched = season; didLoad = season != nil; lock.unlock()
    }
    #endif
}
