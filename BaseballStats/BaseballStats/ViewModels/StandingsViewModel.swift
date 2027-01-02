//
//  StandingsViewModel.swift
//  BaseballStats
//
//  Drives the Standings tab. One fetch per year selection, then partition
//  the 30 rows into AL/NL × E/C/W buckets sorted by win_pct.
//

import Combine
import Foundation

@MainActor
final class StandingsViewModel: ObservableObject {
    /// AL standings keyed by single-letter division code ("E", "C", "W").
    /// Each bucket is sorted by win_pct desc with rank as a tiebreaker.
    /// Whether the CURRENT year's standings show a game played — an input to
    /// `standingsDefault` (Opening Day has come once one has). `false` when the
    /// backend has no standings for the year yet; nil until a load of the
    /// current year succeeds, and left alone by a failed one — unknown is not
    /// "no games".
    @Published private(set) var currentYearGamesPlayed: Bool?
    @Published var alStandings: [String: [TeamStanding]] = [:]
    @Published var nlStandings: [String: [TeamStanding]] = [:]
    /// One table per league for a season before divisions (1871-1968), best
    /// record first; empty for every season since. The AL and NL lead, then the
    /// other major leagues of the day (`Self.leagueNames`).
    @Published private(set) var leagueTables: [LeagueStandings] = []

    struct LeagueStandings: Identifiable {
        let league: String
        let teams: [TeamStanding]
        var id: String { league }
        var name: String { StandingsViewModel.leagueNames.first { $0.code == league }?.name ?? league }
    }

    /// The major leagues by Lahman code, in the order they are shown.
    static let leagueNames: [(code: String, name: String)] = [
        ("AL", "American League"), ("NL", "National League"),
        ("NA", "National Association"), ("AA", "American Association"),
        ("UA", "Union Association"), ("PL", "Players League"), ("FL", "Federal League"),
    ]

    /// Nothing to show for the year on screen.
    var isEmpty: Bool { alStandings.isEmpty && nlStandings.isEmpty && leagueTables.isEmpty }

    /// Wildcard race per league — all non-division-leader teams sorted
    /// by win_pct desc. `wildcardHolders` says which are in.
    @Published var alWildcard: [TeamStanding] = []
    @Published var nlWildcard: [TeamStanding] = []
    /// Every club that played in the shown past season's postseason. nil for
    /// the current season, and until (or unless) that answer arrives.
    @Published private(set) var postseasonTeams: Set<String>?
    /// The year `postseasonTeams` answers for.
    private var postseasonYear: Int?
    @Published var selectedYear: Int
    @Published var isLoading = false
    @Published var error: String?
    /// ISO-8601 timestamp from the response — surfaced as "Updated …"
    /// at the bottom of the view.
    @Published var lastUpdated: String?

    /// Per-team W/L bumps for today's finals that the official standings
    /// haven't absorbed yet, keyed by **BDL team id**. Empty for
    /// historical years and when nothing today is unreflected. The row
    /// view folds these into the displayed W-L and flags them with "†".
    @Published var todayAdjustments: [Int: (wDelta: Int, lDelta: Int)] = [:]

    /// Recomputed GB / WCGB strings keyed by Lahman `team_id`, derived
    /// from the today-adjusted records so those columns stay consistent
    /// with the bumped W-L. Empty when there are no adjustments (rows
    /// then keep the backend / leader-derived values).
    @Published var adjustedGB: [String: (gb: String, wcgb: String, pct: Double?, strk: String?, homeW: Int?, homeL: Int?, awayW: Int?, awayL: Int?, runsScored: Int?, runsAllowed: Int?)] = [:]

    /// The live game-feed overlay from `/teams/standings`, when the response
    /// carried one. Current season only; nil for historical years and when the
    /// feed was unavailable, in which case the adjustment falls back to the
    /// behaviour that shipped before it existed.
    /// Read by the view for the L10 override — see `lastTen(for:)` in
    /// `StandingsView`. Internal rather than private because the cell reads it
    /// DIRECTLY rather than having it threaded through `recalculateGB`'s
    /// return tuple, which is already ten fields wide.
    @Published private(set) var recentForm: RecentForm?

    /// The win percentage each row is ORDERED by, keyed by Lahman code.
    ///
    /// ⚠️ THIS IS A PINNED ORDER, NOT A LIVE ONE, AND THAT IS THE POINT. It is
    /// recomputed only on a load the user asked for — opening the tab, pulling
    /// to refresh, changing the year. The 90-second background tick updates
    /// every NUMBER on screen and leaves this alone, so a table someone is
    /// reading does not rearrange under them.
    ///
    /// Rows still sort by it on every pass, including quiet ones. Without that
    /// a quiet tick would re-partition from the response and silently revert
    /// to the backend's unadjusted order — suppressing the re-sort has to mean
    /// "keep the order you have", never "fall back to the old one".
    ///
    /// Empty on first load, where every row falls back to `win_pct` and the
    /// order is exactly what shipped before.
    private var orderingPct: [String: Double] = [:]

    private let api: APIClient
    private let bdl: BallDontLieClient
    private let favorites: FavoriteTeamStore

    static var currentYear: Int {
        CurrentSeason.year
    }

    init(
        api: APIClient = .shared,
        bdl: BallDontLieClient = .shared,
        favorites: FavoriteTeamStore = .shared,
    ) {
        self.api = api
        self.bdl = bdl
        self.favorites = favorites
        self.selectedYear = Self.currentYear
    }

    /// Lahman team code of the user's favorite team (bridged from the
    /// stored BDL id), or nil when no favorite is set. Drives the
    /// default league tab, the favorite-division-first ordering, and
    /// the row star.
    var favoriteLahmanCode: String? {
        favorites.bdlTeamId.flatMap { bdlToLahmanTeamId[$0] }
    }

    /// The favorite team's league ("AL"/"NL") and division code
    /// ("E"/"C"/"W") for the currently-loaded standings, found by
    /// locating its row in the partitioned buckets. nil when there's
    /// no favorite or the team isn't in this year's standings (e.g. a
    /// historical year predating the franchise). Resolving off the
    /// loaded rows — rather than a static map — keeps it correct for
    /// teams that changed leagues across eras (1990s Brewers).
    var favoriteLeagueDivision: (league: String, division: String)? {
        guard let code = favoriteLahmanCode else { return nil }
        for (div, teams) in alStandings where teams.contains(where: { $0.team_id == code }) {
            return ("AL", div)
        }
        for (div, teams) in nlStandings where teams.contains(where: { $0.team_id == code }) {
            return ("NL", div)
        }
        return nil
    }

    /// - Parameter quiet: run as a background refresh — no spinner, and a failed
    ///   fetch leaves the table on screen instead of emptying it. Standings are
    ///   the third screen to need this (after the Scores slate and the Home hero
    ///   card) for the same reason each time: the user-initiated `load` is
    ///   written for someone who asked and is watching, so it announces itself
    ///   and treats a failure as a result. On a 90-second clock that is a
    ///   spinner flash and a table that empties on one dropped request — both
    ///   worse than the staleness the refresh exists to fix.
    func loadStandings(quiet: Bool = false) async {
        await loadStandings(quiet: quiet, commitOrder: !quiet)
    }

    /// Pull to refresh: the user asked, so rows may reorder, but a failure
    /// keeps the table. In its own task, so the pull can't cancel it.
    func refresh() async {
        await Task { await loadStandings(quiet: true, commitOrder: true) }.value
    }

    private func loadStandings(quiet: Bool, commitOrder: Bool) async {
        // ⚠️ AN ANSWER FOR ANOTHER YEAR IS DROPPED. A quick year change — or a 90-second quiet tick
        // started under the old year — used to land last and put the old year's table under the new
        // year's label (pre-release audit, 2026-12-01). The load for the year now picked finishes
        // the job, spinner included.
        let year = selectedYear
        if !quiet {
            isLoading = true
            error = nil
        }
        do {
            let response = try await api.getStandings(year: year)
            guard year == selectedYear else { return }
            if postseasonYear != year { postseasonTeams = nil; postseasonYear = year }
            if year == Self.currentYear {
                currentYearGamesPlayed = (response?.standings ?? [])
                    .contains { ($0.W ?? 0) + ($0.L ?? 0) > 0 }
            }
            partition(response)
            lastUpdated = response?.last_updated
            recentForm  = response?.recent_form
        } catch {
            guard year == selectedYear else { return }
            // A quiet tick keeps what is on screen; only a load the user asked
            // for is allowed to replace the table with an error.
            if !quiet {
                self.error = error.localizedDescription
                alStandings = [:]
                nlStandings = [:]
                leagueTables = []
                lastUpdated = nil
                recentForm  = nil
            }
        }
        if !quiet { isLoading = false }
        // After the table, so a slow answer only delays the shading.
        if year < Self.currentYear, postseasonYears.isEmpty {
            postseasonYears = (try? await api.getPostseasonAvailable().years) ?? []
        }
        guard year == selectedYear else { return }
        if postseasonTeams == nil {
            let playedOn = await Self.postseasonTeams(year: year, api: api)
            guard year == selectedYear else { return }
            postseasonTeams = playedOn
        }
        // Overlay today's not-yet-official results once the standings
        // (and their `last_updated` cutoff) have landed.
        //
        // `commitOrder` is every load a person caused — the `.task` on tab
        // entry, pull to refresh, and a year change; without it, this is the
        // 90-second `periodicRefresh` tick.
        await loadTodayAdjustments(commitOrder: commitOrder)
    }

    /// Every year with a postseason to show, newest first; empty until known.
    @Published private(set) var postseasonYears: [Int] = []

    /// Whether the shown year gets a link to its bracket: a past season that had
    /// a postseason (none in 1904 or 1994). The current one's is this tab's own.
    var showsBracketLink: Bool {
        selectedYear < Self.currentYear && postseasonYears.contains(selectedYear)
    }

    /// The first season with wild cards in the standings.
    static let firstWildcardYear = 1994

    /// Who played in a past season's postseason, from its series. nil for the
    /// current season, before wild cards, and when the request fails.
    nonisolated private static func postseasonTeams(year: Int, api: APIClient) async -> Set<String>? {
        guard year >= firstWildcardYear, year < CurrentSeason.year,
              let series = try? await api.getPostseason(year: year).series else { return nil }
        return Set(series.flatMap { [$0.winner, $0.loser] })
    }

    /// The clubs in one league's wild-card list that hold (or held) a spot.
    ///
    /// A past season asks who actually played on: the number of spots changed
    /// (one to 2011, two to 2021, 2020's eight-team field, three since), and a
    /// tie on record can't say who got in. Unknown marks nobody. The current
    /// season uses the clinch marks once all three are set, else the top three.
    static func wildcardHolders(_ contenders: [TeamStanding], year: Int,
                                postseasonTeams: Set<String>?) -> Set<String> {
        let ids = contenders.compactMap(\.team_id)
        guard year == currentYear else { return postseasonTeams?.intersection(ids) ?? [] }
        let clinched = contenders.filter { ClinchMark($0.clinch_indicator) == .wildCard }.compactMap(\.team_id)
        return Set(clinched.count == 3 ? clinched : Array(ids.prefix(3)))
    }

    /// The clubs in one league's divisions that made (or are in line for) the
    /// postseason: a past season asks who played on, the current one takes each
    /// division's leader and the wild-card holders.
    static func playoffTeams(_ divisions: [String: [TeamStanding]], contenders: [TeamStanding],
                             year: Int, postseasonTeams: Set<String>?) -> Set<String> {
        let all = divisions.values.flatMap { $0 }
        guard year == currentYear else { return postseasonTeams?.intersection(all.compactMap(\.team_id)) ?? [] }
        return Set(all.filter { $0.rank == 1 }.compactMap(\.team_id))
            .union(wildcardHolders(contenders, year: year, postseasonTeams: nil))
    }

    /// Fold today's already-final games into a per-team W/L delta keyed
    /// by BDL team id. Mirrors the Scores tab's ±1 UTC day envelope +
    /// ET-date filter so evening games (which land on "UTC tomorrow")
    /// are still attributed to today. Only the current season is
    /// adjusted; a game is counted only when it finished AFTER the
    /// standings' `last_updated` (approximated by its start time, which
    /// is strictly before its end) so already-absorbed games aren't
    /// double-counted.
    /// - Parameter commitOrder: whether this pass is allowed to REORDER the
    ///   table. True for a load the user asked for — tab entry, pull to
    ///   refresh, a year change — and false for the 90-second background tick.
    ///
    ///   ⚠️ FALSE DOES NOT MEAN "SKIP THE REFRESH". Every number still updates
    ///   on a quiet tick: the records, the streak, GB, the splits. Only the
    ///   row ORDER is held, so the table cannot rearrange under someone who is
    ///   reading it. The cost is bounded and visible — between a quiet tick
    ///   and the next real load a club can show a record that its position
    ///   contradicts, which is the same 79-54-above-78-54 shape the reorder
    ///   exists to fix, except temporary. The dagger on an adjusted row is
    ///   what marks those numbers as provisional while that is true.
    func loadTodayAdjustments(commitOrder: Bool = true) async {
        guard selectedYear == Self.currentYear else {
            todayAdjustments = [:]
            adjustedGB = [:]
            orderingPct = [:]       // this season's pinned order must not sort a past year's teams
            return
        }

        // ±1 day UTC envelope — yesterday / today / tomorrow in UTC —
        // so evening-ET games (which land on "UTC tomorrow") are still
        // fetched. The ET-date filter, `last_updated` cutoff, and
        // winner/loser delta math live in the shared helper.
        var utcCal = Calendar(identifier: .gregorian)
        utcCal.timeZone = TimeZone(identifier: "UTC")!
        let utcFormatter = DateFormatter()
        utcFormatter.calendar = utcCal
        utcFormatter.timeZone = TimeZone(identifier: "UTC")
        utcFormatter.dateFormat = "yyyy-MM-dd"
        let now = Date()
        let dateStrings: [String] = [-1, 0, 1].compactMap { offset in
            utcCal.date(byAdding: .day, value: offset, to: now)
                .map { utcFormatter.string(from: $0) }
        }

        var seen: Set<Int> = []
        var games: [Game] = []
        for ds in dateStrings {
            guard let bdlGames = try? await bdl.getGames(date: ds) else { continue }
            for g in bdlGames where !seen.contains(g.id) {
                seen.insert(g.id)
                games.append(g.toGame())
            }
        }
        // The year can change during those fetches; a past year gets no overlay (cleared by its own load).
        guard selectedYear == Self.currentYear else { return }

        // ⚠️ `.counted` REPLACES `.unanchored`, AND THE OLD COMMENT HERE WAS
        // WRONG ABOUT WHY THAT WAS SAFE. It argued the cutoff was trustworthy
        // because the base and `lastUpdated` came from the same response — true,
        // but beside the point. `lastUpdated` records when WE fetched, not what
        // the fetch contained, and BDL trails a final by ~9.4h. So a game could
        // start before our refresh, be dropped by the cutoff as "already
        // counted", and still be missing from the base. That is the reversion:
        // right all evening, wrong from 06:00 ET until BDL catches up.
        //
        // The feed's `games_played` is an independent live count of what each
        // club has actually played, which is the second source this tab never
        // had — its base and its cutoff were the same daily table talking to
        // itself. Falls back to `.unanchored` when the overlay is absent
        // (historical seasons, or a BDL outage), which is exactly today's
        // behaviour rather than a new failure mode.
        // The flat team list is the union of the division buckets (every team
        // sits in one). Needed by both the absorption below and `recalculateGB`.
        let allTeams = alStandings.values.flatMap { $0 }
            + nlStandings.values.flatMap { $0 }

        let absorption: TodayRecordAdjustments.Absorption = {
            guard let feed = recentForm?.gamesPlayedByBDLId, !feed.isEmpty else {
                return .unanchored
            }
            // The displayed record, keyed by BDL id — the standings rows this
            // view renders, bridged through the map the tab already holds.
            var current: [Int: TeamRecord] = [:]
            for row in allTeams {
                guard let code = row.team_id, let bdlId = lahmanToBDLTeamId[code],
                      let w = row.W, let l = row.L else { continue }
                // `pct` is a display String on TeamRecord and is unused by the
                // absorption, which reads only wins + losses.
                current[bdlId] = TeamRecord(wins: w, losses: l, pct: nil)
            }
            return .counted(feedGamesPlayed: feed, current: current)
        }()

        todayAdjustments = TodayRecordAdjustments.deltas(
            from: games, lastUpdated: lastUpdated, absorption: absorption,
        )
        // The SAME absorption the deltas used. These two derive their game set
        // from `unabsorbedResultsByTeam` together, and handing them different
        // absorptions would put a record and the streak beside it on different
        // evenings — the same class of fault as the record double-counting,
        // one field over.
        adjustedGB = TodayRecordAdjustments.recalculateGB(
            standings: allTeams, games: games,
            adjustments: todayAdjustments, lastUpdated: lastUpdated,
            absorption: absorption,
        )

        // Pin the new order and re-sort into it. Only now — the adjusted pcts
        // do not exist until `recalculateGB` has run, so the sort in
        // `partition` above necessarily used the PREVIOUS pinned values.
        guard commitOrder else { return }
        var pinned: [String: Double] = [:]
        for (code, cols) in adjustedGB {
            if let pct = cols.pct { pinned[code] = pct }
        }
        // Unchanged when nothing was adjusted, so a day with no finals yet
        // sorts exactly as the backend ordered it.
        guard pinned != orderingPct else { return }
        orderingPct = pinned
        resortIntoPinnedOrder()
    }

    /// Re-sort the already-partitioned buckets into `orderingPct` and restamp
    /// `rank` from the new positions. Separate from `partition` because the
    /// order can only be settled AFTER the adjustment, and re-partitioning
    /// from the response to achieve that would mean holding two sort orders
    /// at once — the shape that invites someone to collapse it back.
    private func resortIntoPinnedOrder() {
        let pinned = orderingPct
        func fix(_ bucket: inout [String: [TeamStanding]]) {
            for key in bucket.keys {
                bucket[key]?.sort { Self.standingsSort($0, $1, pinned) }
                for i in bucket[key]!.indices { bucket[key]![i].rank = i + 1 }
            }
        }
        fix(&alStandings)
        fix(&nlStandings)
        // Contention follows the restamped ranks, same rule as `partition`.
        alWildcard = alStandings.values.flatMap { $0 }.filter { $0.rank != 1 }
            .sorted { Self.standingsSort($0, $1, pinned) }
        nlWildcard = nlStandings.values.flatMap { $0 }.filter { $0.rank != 1 }
            .sorted { Self.standingsSort($0, $1, pinned) }
    }

    /// Split the flat array into AL/NL × division buckets and sort each
    /// bucket by win_pct desc. A season in which no team has a division (1871-1968)
    /// becomes one table per league instead (`leagueTables`): those rows used to be
    /// dropped, and 98 seasons read "No standings".
    /// Also builds the wildcard list per league (non-division-leaders
    /// ranked by win_pct desc).
    private func partition(_ response: StandingsResponse?) {
        let teams = response?.standings ?? []
        leagueTables = teams.contains { $0.division != nil } ? [] : Self.leagueTables(teams)
        var al: [String: [TeamStanding]] = [:]
        var nl: [String: [TeamStanding]] = [:]
        for team in teams {
            guard let div = team.division else { continue }
            switch team.league {
            case "AL": al[div, default: []].append(team)
            case "NL": nl[div, default: []].append(team)
            default:   continue
            }
        }
        // The pinned order is THIS season's (today's results folded in), keyed by team code: applied
        // to a past year it sorted, ranked and picked division leaders and wild cards from the
        // current season's percentages beside that year's W-L (the pre-release audit, 2026-12-01).
        let pinned = response?.year == Self.currentYear ? orderingPct : [:]
        for key in al.keys {
            al[key]?.sort { Self.standingsSort($0, $1, pinned) }
            // ⚠️ RANK IS RESTAMPED FROM POSITION, and this is where the two
            // notions of "leader" stop being able to disagree. The view had
            // both `team.rank == 1` (a stored field) and `index == 0` (list
            // position) driving different parts of the same row; after a
            // re-sort those are the same fact, so it is derived once here.
            for i in al[key]!.indices { al[key]![i].rank = i + 1 }
        }
        for key in nl.keys {
            nl[key]?.sort { Self.standingsSort($0, $1, pinned) }
            for i in nl[key]!.indices { nl[key]![i].rank = i + 1 }
        }
        alStandings = al
        nlStandings = nl
        // Contenders are every team not ranked first in its division.
        //
        // ⚠️ REBUILT FROM THE RESTAMPED ROWS, not from the pre-sort copies
        // collected above. Contention is "not first in its division", so a
        // club whose adjusted record moved it into first has to leave this
        // list and one it displaced has to enter it. Reading the stale copies
        // would leave the wild-card race describing yesterday's division.
        let alRestamped = al.values.flatMap { $0 }.filter { $0.rank != 1 }
        let nlRestamped = nl.values.flatMap { $0 }.filter { $0.rank != 1 }
        alWildcard = alRestamped.sorted { Self.standingsSort($0, $1, pinned) }
        nlWildcard = nlRestamped.sorted { Self.standingsSort($0, $1, pinned) }
    }

    /// Whole-league tables, each sorted and ranked by record.
    static func leagueTables(_ teams: [TeamStanding]) -> [LeagueStandings] {
        leagueNames.compactMap { code, _ in
            var rows = teams.filter { $0.league == code }.sorted { standingsSort($0, $1) }
            guard !rows.isEmpty else { return nil }
            for i in rows.indices { rows[i].rank = i + 1 }
            return LeagueStandings(league: code, teams: rows)
        }
    }

    /// Best record first. win_pct is the primary key; if two teams are
    /// tied (rare exact decimal collision), fall back to the backend's
    /// `rank` field, then to wins.
    /// The pct a row sorts on: the pinned adjusted value when there is one,
    /// else the backend's. Free function rather than a closure capture so the
    /// division buckets and the wild-card lists cannot drift apart.
    static func orderingValue(_ t: TeamStanding,
                                      _ pinned: [String: Double]) -> Double {
        if let code = t.team_id, let p = pinned[code] { return p }
        return t.win_pct ?? 0
    }

    /// Internal rather than private so the ordering rules can be tested
    /// without standing up a view model and a network.
    static func standingsSort(_ a: TeamStanding, _ b: TeamStanding,
                                      _ pinned: [String: Double] = [:]) -> Bool {
        let aPct = orderingValue(a, pinned)
        let bPct = orderingValue(b, pinned)
        if aPct != bPct { return aPct > bPct }
        let aRank = a.rank ?? Int.max
        let bRank = b.rank ?? Int.max
        if aRank != bRank { return aRank < bRank }
        return (a.W ?? 0) > (b.W ?? 0)
    }
}
