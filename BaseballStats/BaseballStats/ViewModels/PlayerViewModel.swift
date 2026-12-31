//
//  PlayerViewModel.swift
//  BaseballStats
//
//  Drives PlayerProfileView. The bio block is already on the
//  PlayerSearchResult passed in — we only fetch current + career here.
//
//  Two-way handling: every player gets four parallel fetches (batting
//  current, batting career, pitching current, pitching career). Whichever
//  endpoints return data determines isBatter/isPitcher/isTwoWay. The
//  backend returns 404 for the wrong group, which APIClient maps to nil
//  rather than throwing — so a position player just naturally has both
//  pitching responses as nil.
//

import Combine
import Foundation

/// Box-score line overlay applied on top of the overnight season
/// totals in the player profile. Populated by `loadRecentGameStats()`
/// across today's live/final games, with per-game lines summed
/// into a single cumulative overlay before being merged with the
/// overnight totals. Same shape serves both per-game parsing and
/// the accumulated total.
struct BoxBattingLine: Hashable {
    /// Number of games this line represents. A parsed single-game
    /// line has games == 1; the cumulative overlay accumulates this
    /// so the season G can be incremented by the correct amount when
    /// summing across multiple games (i.e. a doubleheader).
    var games:   Int = 0
    var AB:      Int = 0
    var R:       Int = 0
    var H:       Int = 0
    var doubles: Int = 0
    var triples: Int = 0
    var HR:      Int = 0
    var RBI:     Int = 0
    var BB:      Int = 0
    var SO:      Int = 0
    var SB:      Int = 0
    var HBP:     Int = 0
    var SF:      Int = 0

    /// Season-to-date rate stats as BDL has them after THIS game.
    /// Authoritative for display — BDL computes them off their own
    /// season counts (which already include today's PA), so using
    /// them avoids the rounding drift you get when the overlay
    /// recomputes from `overnight + this-game-counts`. nil when
    /// BDL didn't ship them on this row (early-season cold-start
    /// or the player has zero qualifying PAs).
    var seasonAVG: Double? = nil
    var seasonOBP: Double? = nil
    var seasonSLG: Double? = nil
    var seasonOPS: Double? = nil

    /// ⚠️ Fields this line leaves UNKNOWN ("doubles", "triples", "HBP",
    /// "SF", "SB") — balldontlie shipped them empty, so the 0 stored above
    /// is a placeholder, not a count. The merge onto the season row shows
    /// "—" for anything built on one (UnknownRule's activity rule).
    var unknown: Set<String> = []

    /// Plate appearances — approximated as AB + BB + HBP + SF. SH
    /// (sacrifice bunts) is omitted; rare enough at modern usage
    /// that the one-PA imprecision is acceptable for this overlay.
    var PA: Int { AB + BB + HBP + SF }

    /// "Did the batter actually appear?" — at least one PA of any
    /// kind. A pinch-runner-only row or DNP shouldn't trigger the
    /// overlay.
    var appeared: Bool { PA > 0 }

    /// Accumulator — sum another box-score line into this one.
    /// Used when the player appeared in more than one game today
    /// (i.e. a doubleheader). For the season rate stats we take
    /// whichever side has non-nil values — BDL's second-game
    /// rates already reflect the first game's contributions, so
    /// "most recent non-nil wins" gives the right cumulative
    /// view.
    mutating func add(_ o: BoxBattingLine) {
        games += o.games
        AB += o.AB; R += o.R; H += o.H
        doubles += o.doubles; triples += o.triples; HR += o.HR
        RBI += o.RBI; BB += o.BB; SO += o.SO; SB += o.SB
        HBP += o.HBP; SF += o.SF
        unknown.formUnion(o.unknown)
        if let v = o.seasonAVG { seasonAVG = v }
        if let v = o.seasonOBP { seasonOBP = v }
        if let v = o.seasonSLG { seasonSLG = v }
        if let v = o.seasonOPS { seasonOPS = v }
    }
}

struct BoxPitchingLine: Hashable {
    var games: Int = 0
    /// Already in true-decimal form (5.667 = 5⅔). The MLB box score
    /// ships "5.2" as a string; conversion happens at parse time.
    var IP: Double = 0
    var H:  Int    = 0
    var R:  Int    = 0
    var ER: Int    = 0
    var BB: Int    = 0
    var SO: Int    = 0
    var HR: Int    = 0
    /// Per-game decision flags. Zero for most box-score appearances
    /// (one pitcher per game earns each); the winning / losing /
    /// saving pitcher gets a 1. Folded into the season W-L-SV
    /// totals at render time.
    var W:  Int    = 0
    var L:  Int    = 0
    var SV: Int    = 0
    /// Games started. Only meaningful on the BDL-direct path
    /// (`BDLSeasonStat.pitchingGs`); per-game stats rows ship the
    /// flag too but the existing overlay path doesn't propagate it.
    var GS: Int    = 0
    /// ⚠️ Decisions this line leaves UNKNOWN ("W", "L", "SV"): a final whose
    /// decisions balldontlie didn't ship (UnknownRule.decisionUnknowns). The 0
    /// above is then a placeholder, and the merged record shows "—".
    var unknown: Set<String> = []

    /// A pitcher who got nobody out still pitched.
    var appeared: Bool { IP > 0 || H > 0 || R > 0 || BB > 0 || SO > 0 }

    mutating func add(_ o: BoxPitchingLine) {
        games += o.games
        IP += o.IP
        H  += o.H;  R  += o.R;  ER += o.ER
        BB += o.BB; SO += o.SO; HR += o.HR
        W  += o.W;  L  += o.L;  SV += o.SV
        unknown.formUnion(o.unknown)
        GS += o.GS
    }
}

@MainActor
final class PlayerViewModel: ObservableObject {
    /// Source of truth for the bio shown in the header. Comes from the
    /// search row that pushed this screen — no extra fetch required.
    let player: PlayerSearchResult

    @Published var currentBatting: PlayerCurrentStats?
    @Published var careerBatting: PlayerCareerStats?
    @Published var currentPitching: PitcherCurrentStats?
    @Published var careerPitching: PitcherCareerStats?
    /// Each traded season's clubs (`/season-teams`). nil until it lands, or
    /// on an older backend — the career table then reads as before.
    @Published var seasonTeams: SeasonTeamsResponse?
    /// Career-wide awards + vote-share data — keyed lookups built off
    /// `awards?.career_by_year` drive the per-season chiclets in the
    /// frozen pane and the headline-counts row in the header card.
    @Published var awards: PlayerAwardsResponse?
    /// The postseason record (`/players/{id}/postseason`). nil until loaded,
    /// and left nil on failure: the Career switch and the Overview line then
    /// simply don't appear.
    @Published var postseason: PlayerPostseason?
    /// `/season/phase` for today's season; nil until loaded or when it fails
    /// (unknown — the Hot/Cold meter and Recent Games then hide).
    @Published var seasonPhase: SeasonPhase?

    /// `showsHotCold` for today — false while the phase is unknown.
    var showsHotCold: Bool {
        BaseballStats.showsHotCold(today: HotColdSeason.easternDateString(Date()), phase: seasonPhase)
    }

    /// `recentGamesMode` for today.
    var recentGamesMode: RecentGamesMode {
        BaseballStats.recentGamesMode(today: HotColdSeason.easternDateString(Date()),
                                      phase: seasonPhase, postseason: postseason)
    }

    /// Cumulative box-score overlay for the player across today's
    /// live/final games. Summed in `loadRecentGameStats()` and
    /// merged into the season totals at render time. nil → no
    /// overlay applied (no eligible games, or the player didn't
    /// appear in any of them).
    @Published var recentBatting: BoxBattingLine?
    @Published var recentPitching: BoxPitchingLine?
    /// True once `loadRecentGameStats()` has applied an overlay —
    /// any appearance in today's live or final games. Drives the
    /// silent stat update behavior but NOT the LIVE badge; see
    /// `hasLiveGame` for that.
    @Published var recentStatsLoaded: Bool = false
    /// True when the overlay is showing BDL's full season totals
    /// rather than a per-game delta on top of overnight. Set when
    /// `bdl_G > db_G` — BDL has absorbed a final our backend's
    /// nightly hasn't yet, so DB stats are stale. The renderer
    /// (`makeEffectiveBatting`/`makeEffectivePitching`) consults
    /// this flag to REPLACE the overnight stats with `recentBatting`
    /// / `recentPitching` rather than adding them on top.
    ///
    /// ⚠️ ONE PER SIDE, AND PUBLISHED TOGETHER WITH THE LINES (`publishOverlay`). A single flag reset at the
    /// top of every reload, while the previous run's full-season lines stayed published, made the card ADD
    /// those season totals to the overnight ones for the length of the reload — HR 60 for a 30-homer
    /// season — and for good if the reload then failed; and one flag for both sides showed a two-way
    /// player's live pitching line as his whole pitching season (the pre-release audit, 2026-12-01).
    @Published var usesBDLDirectBatting: Bool = false
    @Published var usesBDLDirectPitching: Bool = false
    /// True iff at least one of the games whose stats were folded
    /// into the overlay is currently in-progress. Final-only
    /// overlays (today's already-completed game) don't flip this.
    /// Gates the pulsing LIVE badge so the badge only appears
    /// when there's something genuinely live to watch — final-
    /// game stat fill-in stays silent.
    @Published var hasLiveGame: Bool = false
    /// Broader signal than `hasLiveGame`: true iff this player's
    /// team has *any* game currently in-progress, even when the
    /// player himself hasn't entered yet (a setup man waiting in
    /// the bullpen, a bench bat not yet called on). Drives the
    /// auto-refresh timer so we keep polling until either the
    /// player appears or the game ends.
    @Published var teamHasLiveGame: Bool = false

    /// Backing task for the 60-second `loadRecentGameStats()` poll
    /// loop. Started after the initial load lands; self-terminates
    /// when `teamHasLiveGame` flips false (all relevant games
    /// finished); cancelled on view disappear via
    /// `stopRecentGameRefresh()`.
    private var refreshTask: Task<Void, Never>?
    /// The postseason live-line reload (`startPostseasonLiveRefresh`).
    private var postseasonRefreshTask: Task<Void, Never>?

    @Published var isLoadingCurrentBatting = false
    @Published var isLoadingCareerBatting = false
    @Published var isLoadingCurrentPitching = false
    @Published var isLoadingCareerPitching = false
    @Published var isLoadingAwards = false
    @Published var error: String?
    /// The page's pieces have come back, or `openingLimit` is up. Until then the cards wait together: the
    /// awards row and the postseason cards used to land one by one and push down what was being read.
    @Published private(set) var isOpen = false
    private static let openingLimit: Duration = .seconds(2)

    /// Year → per-season awards block. Lazy-built; rebuilds whenever
    /// `awards` is republished (the parallel fetch only publishes
    /// once, so the cost is trivial).
    var awardsByYear: [Int: PlayerAwardYear] {
        var map: [Int: PlayerAwardYear] = [:]
        for entry in awards?.career_by_year ?? [] {
            map[entry.year] = entry
        }
        return map
    }

    private let api: APIClient

    init(player: PlayerSearchResult, api: APIClient = .shared) {
        self.player = player
        self.api = api
    }

    // MARK: - Role detection

    /// Average PA-per-season threshold for "true batter" status. Rate
    /// rather than total because pre-DH NL pitchers (deGrom: 423 PA over
    /// 8 NL seasons = 53 PA/season) easily clear any reasonable absolute
    /// PA bar but show up correctly here. 250 PA/season is comfortably
    /// below everyday-player rates (Ohtani 497, Ruth 483, Trout ~500)
    /// and well above any pitcher hitting in their own at-bats (~50–80).
    private static let batterPAPerSeasonThreshold = 250

    /// IP threshold for "true pitcher" status. 50 IP filters out position
    /// players who pitched a single mop-up inning in a blowout.
    private static let pitcherIPThreshold: Double = 50

    /// "True batter" — has batting career stats AND a per-season PA rate
    /// at or above the everyday-player threshold. Seasons with zero PA
    /// don't dilute the rate (denominator counts only seasons with
    /// PA > 0), so deGrom's 2020/2022+ shutout years aren't averaged in.
    var isBatter: Bool {
        guard careerBatting != nil else { return false }
        let counting = seasonsWithPA
        guard counting > 0 else { return false }
        return careerPA / counting >= Self.batterPAPerSeasonThreshold
    }

    /// "True pitcher" — has pitching career stats AND >= 50 career IP.
    var isPitcher: Bool {
        guard careerPitching != nil else { return false }
        return careerIP >= Self.pitcherIPThreshold
    }

    /// Player is retired iff the most recent season we hold for him is
    /// strictly before the current year. Unknown is treated as active
    /// (rookies whose row hasn't landed yet).
    ///
    /// ⚠️ PREFER `latest_season`, WHICH CANNOT GO STALE. It is the year of a
    /// season row the backend actually holds. `mlb_last_season` is only
    /// cleared when a man appears on BDL's ACTIVE roster, and BDL drops
    /// players from that list for a while after an injury or a demotion:
    /// Emmet Sheehan had twenty-one appearances in 2026 and it still read
    /// 2025, so this returned true and the profile opened on Career with no
    /// Overview — the app had retired a man who was pitching that week.
    ///
    /// `mlb_last_season` stays as the fallback for a payload that carries no
    /// `latest_season` (older responses, fixtures) and for the genuinely
    /// season-less player, where it is the only signal there is.
    var isRetired: Bool {
        let currentYear = CurrentSeason.year
        if let latest = player.latest_season {
            return latest < currentYear
        }
        guard let last = player.mlb_last_season else { return false }
        return last < currentYear
    }

    /// Both thresholds met — Ohtani, Babe Ruth. UI surfaces a role toggle.
    var isTwoWay: Bool { isBatter && isPitcher }

    // MARK: - Career-totals based role detection

    /// Threshold for "this player has a real career on this side of
    /// the ball." 50 PA / 50 IP is loose enough to include NL-era
    /// pitchers like deGrom (423 career PA — never 250 in a season,
    /// so `isBatter` rejects him, but he genuinely has a batting
    /// career worth surfacing) and tight enough to exclude pinch-hit-
    /// pitcher novelty stints.
    private static let meaningfulPA: Int     = 50
    private static let meaningfulIP: Double  = 50

    /// True iff this player's career batting volume crosses the
    /// "meaningful" line. Drives whether the profile should expose
    /// the Batting/Pitching role toggle alongside `hasMeaningfulPitching`.
    var hasMeaningfulBatting: Bool {
        careerPA > Self.meaningfulPA
    }

    /// True iff this player's career pitching volume crosses the
    /// "meaningful" line. Same purpose as `hasMeaningfulBatting`.
    var hasMeaningfulPitching: Bool {
        careerIP > Self.meaningfulIP
    }

    /// Heuristic the profile uses to pick a default role tab when the
    /// leaderboard `is_pitcher` hint isn't available (e.g. the user
    /// reached the player via search). Pitching wins when career IP
    /// exceeds career PA — true for pure pitchers (1500 IP, 0 PA) and
    /// for NL-era starters (deGrom: 1500 IP > 423 PA), false for
    /// position players and two-way batting-leans (Ohtani: 600 IP <
    /// 1500 PA, Ruth: 1221 IP < 10600 PA).
    var inferredPitcherRole: Bool {
        careerIP > Double(careerPA)
    }

    /// Whether any batting data is loaded — used by the View's fallback
    /// branch when neither threshold is met (e.g. rookies, sub-threshold
    /// careers, or before career data has loaded). Don't conflate with
    /// `isBatter`, which is the threshold-gated definition.
    var hasAnyBatting: Bool {
        if currentBatting != nil { return true }
        if let seasons = careerBatting?.seasons, !seasons.isEmpty { return true }
        return false
    }

    var hasAnyPitching: Bool {
        if currentPitching != nil { return true }
        if let seasons = careerPitching?.seasons, !seasons.isEmpty { return true }
        return false
    }

    /// Career PA, summed across the seasons array. Returns 0 when nothing
    /// is loaded or every season is missing PA.
    private var careerPA: Int {
        (careerBatting?.seasons ?? []).reduce(0) { $0 + ($1.PA ?? 0) }
    }

    /// Number of batting seasons with PA > 0 — the denominator for the
    /// PA-per-season rate. Seasons where the player didn't bat at all
    /// (pitchers in DH-era leagues, or skipped years) are excluded so
    /// they don't drag the average toward false negatives.
    private var seasonsWithPA: Int {
        (careerBatting?.seasons ?? []).filter { ($0.PA ?? 0) > 0 }.count
    }

    /// Career IP from the totals payload. The pitcher career_totals
    /// always carries IP when seasons exist, so no per-season fallback
    /// is needed here.
    private var careerIP: Double {
        careerPitching?.career_totals?.IP ?? 0
    }

    // MARK: - Loading

    /// Fires all four endpoints in parallel via `async let`. Each branch
    /// owns its own loading flag so the UI can render whichever finishes
    /// first; a slow career fetch doesn't block the overview.
    ///
    /// Once the main parallel loads finish, kicks off a background
    /// `loadRecentGameStats()` task — that fetch hits MLB Stats API
    /// directly and overlays the player's recent box-score lines
    /// onto the season totals. The overlay is silent (no spinner,
    /// no blocking) so the initial profile render stays fast.
    func loadData() async {
        error = nil
        let opening = Task { [weak self] in
            try? await Task.sleep(for: Self.openingLimit)
            if !Task.isCancelled { self?.isOpen = true }
        }

        async let currentBattingDone:  Void = loadCurrentBatting()
        async let careerBattingDone:   Void = loadCareerBatting()
        async let currentPitchingDone: Void = loadCurrentPitching()
        async let careerPitchingDone:  Void = loadCareerPitching()
        async let seasonTeamsDone:     Void = loadSeasonTeams()
        async let awardsDone:          Void = loadAwards()
        async let postseasonDone:      Void = loadPostseason()
        async let hotColdDone:         Void = loadHotColdSeason()

        _ = await (
            currentBattingDone, careerBattingDone,
            currentPitchingDone, careerPitchingDone, seasonTeamsDone,
            awardsDone, postseasonDone, hotColdDone
        )
        opening.cancel()
        isOpen = true

        // Background task — never awaited from `loadData`'s caller so
        // a slow/failed MLB Stats API call can't block UI updates.
        // Once the initial overlay lands, start the 60-second poll
        // loop so a profile opened before the player appears in
        // the box score still catches their stats once they do.
        Task { [weak self] in
            await self?.loadRecentGameStats()
            self?.startRecentGameRefresh()
            self?.startPostseasonLiveRefresh()
        }
    }

    // MARK: - Recent-game stats overlay

    /// Fetches the player's box-score lines for today's games and
    /// folds them into a cumulative overlay on top of the overnight
    /// season totals. Eligible games are today's Live + Final
    /// entries — Preview / Scheduled / Postponed skip.
    ///
    /// Yesterday's schedule is NOT consulted: the ~02:00 UTC
    /// nightly run reliably absorbs every game that finished
    /// yesterday (essentially nothing past 02:00 UTC ≈ 9 PM PT
    /// extra-innings edge case). Pulling yesterday risked double-
    /// counting more often than it fixed missing stats.
    ///
    /// Box scores are fetched in parallel and summed before applying
    /// so a doubleheader produces one merged overlay (not two
    /// stacked applications). The LIVE badge fires only when at
    /// least one folded game is actually live; pure final overlays
    /// fill stats silently.
    /// ⚠️ TEMPORARY DIAGNOSTIC — REMOVE ONCE THE MORNING QUESTION IS SETTLED.
    ///
    /// Two late games had not updated on the profile one morning while earlier
    /// ones had. The season line reaches the screen by three different routes
    /// depending on how our stored games-played compares with BDL's, and at
    /// ~08:00 ET an early game and a late game take DIFFERENT routes — early
    /// ones through `bdl-direct` (BDL has absorbed, ours has not), late ones
    /// through `overlay` (neither has). Both routes should produce a correct
    /// number, which is why reading the code has not settled it: the fault is
    /// in one branch and the branch taken is invisible from the outside.
    ///
    /// So this prints which branch ran, the three inputs that chose it, and
    /// what EACH branch would have produced — so a wrong number on screen
    /// names its own branch instead of leaving us to infer it.
    private func logStatPath(
        _ branch: String,
        db: (bat: Int?, pit: Int?),
        bdlGP: (bat: Int?, pit: Int?),
        includesToday: (bat: Bool, pit: Bool),
        finalDateET: String?,
        eligible: [(gameId: Int, isLive: Bool)],
        retriedYesterday: Bool,
        overlayWouldGive: String,
        bdlDirectWouldGive: String,
    ) {
        let games = eligible
            .map { "\($0.gameId)\($0.isLive ? "L" : "F")" }
            .joined(separator: ",")
        print("""
        [STATPATH] \(Self.diagMarker)
          player=\(player.name) bdlId=\(player.bdl_id.map(String.init) ?? "nil")
          BRANCH=\(branch)
          db.G      bat=\(db.bat.map(String.init) ?? "nil") pit=\(db.pit.map(String.init) ?? "nil")
          bdl.GP    bat=\(bdlGP.bat.map(String.init) ?? "nil") pit=\(bdlGP.pit.map(String.init) ?? "nil")
          includesToday bat=\(includesToday.bat) pit=\(includesToday.pit)  finalDateET=\(finalDateET ?? "nil")
          eligible=[\(games)]  retriedYesterday=\(retriedYesterday)
          overlayWouldGive=\(overlayWouldGive)
          bdlDirectWouldGive=\(bdlDirectWouldGive)
        """)
    }

    /// The exits that happen BEFORE the branch is chosen. ⚠️ These matter most:
    /// "no eligible games" is exactly what the late-game hypothesis predicts,
    /// and without a line here the diagnostic would be SILENT in the one state
    /// it exists to catch — which reads as "the build isn't installed".
    private func logStatExit(_ why: String, eligible: Int = -1,
                             retriedYesterday: Bool = false) {
        print("[STATPATH] \(Self.diagMarker)\n  player=\(player.name) "
              + "BRANCH=early-exit(\(why)) eligible=\(eligible) "
              + "retriedYesterday=\(retriedYesterday)")
    }

    /// Bumped by hand with each diagnostic build, so a console line can be told
    /// apart from one produced by an older install. The same marker trick the
    /// backend uses for `_BUILD_MARKER`, and the one thing that has reliably
    /// distinguished "the fix is not deployed" from "the fix does not work".
    static let diagMarker = "2026-09-04-statpath-1"

    /// The overlay's lines and its per-side BDL-direct flags, set in one step so the card never sees
    /// a flag that disagrees with the line it describes. nil lines clear the overlay.
    private func publishOverlay(bat: BoxBattingLine?, pit: BoxPitchingLine?, directBat: Bool, directPit: Bool) {
        recentBatting = bat
        recentPitching = pit
        usesBDLDirectBatting = bat != nil && directBat
        usesBDLDirectPitching = pit != nil && directPit
        if bat != nil || pit != nil { recentStatsLoaded = true }
    }

    func loadRecentGameStats() async {
        guard !isRetired else { logStatExit("retired"); return }
        // The BDL-direct choice is worked out below, per side, and published only together with
        // the lines it describes (`publishOverlay`) — never reset ahead of them.
        var directBat = false, directPit = false
        // BDL team id is the hop the team-scoped game query needs.
        // Falls back silently when the player's Lahman teamCode
        // isn't in the BDL map (extreme edge case — rebranded
        // teams whose code we haven't added yet).
        guard let teamCode = player.teamCode,
              let bdlTeamId = lahmanToBDLTeamId[teamCode] else {
            logStatExit("no team code / not in the BDL map")
            publishOverlay(bat: nil, pit: nil, directBat: false, directPit: false)
            return
        }
        let bdl = BallDontLieClient.shared
        let today = Self.dateOnly.string(from: Date())

        let todayGames = (try? await bdl.getTeamGames(date: today, teamId: bdlTeamId)) ?? []

        // Tag each eligible game with whether it's currently live.
        // BDL's status enum collapses to two states we care about:
        // STATUS_IN_PROGRESS → overlay + keep polling; STATUS_FINAL
        // → overlay once, stop polling.
        var eligible: [(gameId: Int, isLive: Bool)] = []
        var liveOnSchedule = false
        var hasFinal = false
        // ET-formatted `yyyy-MM-dd` of any STATUS_FINAL game we've
        // enqueued. Used downstream as the `game_date` param on the
        // `/batter-stats-at-date` and `/pitcher-record-at-date`
        // calls — those drive the `includesToday` gate that tells
        // us whether the game is already absorbed into our gamelog
        // tables. First-wins because doubleheader finals share a
        // date and we only need one to fix the absorption signal.
        var finalGameDateET: String? = nil
        // Scheduled first pitch of the earliest final on the slate — the
        // instant the season row must post-date to be said to contain it.
        var earliestFinalStart: Date? = nil
        // ⚠️ REGULAR SEASON ONLY. Everything added below lands on the player's
        // regular-season line, and BDL's schedule carries the postseason too:
        // without this a Wild Card final was overlaid onto the season. See
        // `SeasonType`.
        for g in Self.overlayCandidates(todayGames) {
            switch g.status {
            case "STATUS_IN_PROGRESS", "STATUS_DELAYED":
                liveOnSchedule = true
                eligible.append((g.id, true))
            case "STATUS_FINAL":
                hasFinal = true
                eligible.append((g.id, false))
                if finalGameDateET == nil { finalGameDateET = today }
                let f = ISO8601DateFormatter()
                f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
                let g2 = ISO8601DateFormatter()
                g2.formatOptions = [.withInternetDateTime]
                if let d = f.date(from: g.date) ?? g2.date(from: g.date) {
                    if earliestFinalStart == nil || d < earliestFinalStart! { earliestFinalStart = d }
                }
            default:
                break
            }
        }
        // Post-midnight-ET fallback. When nothing landed under
        // "today ET", a player's evening West-Coast game may have
        // shipped under yesterday's ET date (10pm PT == 1am ET ==
        // yesterday's date in ET's calendar).
        //
        // No time-of-day or timestamp gate here. The downstream
        // GP comparison (`shouldOverlayFinals` / `shouldUseBDLDirect`
        // inside the `if hasFinal` block below) is the authoritative
        // signal for whether a game has been absorbed:
        //   dbG > bdlG → DB already absorbed, finals drop;
        //   dbG == bdlG → DB still pre-game, overlay applies;
        //   bdlG > dbG → BDL ahead, switch to direct totals.
        // That comparison is GP-truthful and timing-independent —
        // it works for an afternoon yesterday-game just as well as
        // for a late-night carry-over.
        var retriedYesterday = false
        if eligible.isEmpty {
            retriedYesterday = true
            var etCal = Calendar(identifier: .gregorian)
            etCal.timeZone = TimeZone(identifier: "America/New_York")
                ?? TimeZone.current
            if let yest = etCal.date(byAdding: .day, value: -1, to: Date()) {
                let yString = Self.dateOnly.string(from: yest)
                let yGames = (try? await bdl.getTeamGames(
                    date: yString, teamId: bdlTeamId,
                )) ?? []
                // Status branching matches the primary today-ET loop
                // above: a late West Coast game can start before
                // midnight ET (yesterday's BDL bucket) and still be
                // mid-game after the user opens the profile at 1am
                // ET. The previous filter dropped these live games
                // entirely because it only let `STATUS_FINAL` rows
                // through.
                for g in Self.overlayCandidates(yGames) {
                    guard g.startDate != nil else { continue }
                    switch g.status {
                    case "STATUS_IN_PROGRESS", "STATUS_DELAYED":
                        liveOnSchedule = true
                        eligible.append((g.id, true))
                    case "STATUS_FINAL":
                        hasFinal = true
                        eligible.append((g.id, false))
                        if finalGameDateET == nil { finalGameDateET = yString }
                    default:
                        break
                    }
                }
            }
        }
        // Publish the team-live signal after BOTH the today-ET and
        // yesterday-ET fallback loops have run — gates the refresh-
        // loop continuation. A late West Coast game discovered in
        // the fallback (10pm PT first-pitch == 1am ET == yesterday's
        // ET date) now keeps the 60s poll alive instead of being
        // silently dropped by a flag that had already been written
        // before the fallback executed.
        teamHasLiveGame = liveOnSchedule

        guard !eligible.isEmpty else {
            // ⚠️ THE STATE THE LATE-GAME HYPOTHESIS PREDICTS: neither today's
            // nor yesterday's ET date produced a game for this club, so nothing
            // is overlaid and the season line is whatever the base says.
            logStatExit("no eligible games", eligible: 0,
                        retriedYesterday: retriedYesterday)
            publishOverlay(bat: nil, pit: nil, directBat: false, directPit: false)
            return
        }
        // BDL player id is the join key on the stats response. If
        // we don't have one (mapping bootstrap hasn't reached this
        // player yet), we can't filter — bail out and leave the
        // overnight totals as-is.
        guard let bdlPlayerId = player.bdl_id else {
            logStatExit("no bdl_id", eligible: eligible.count,
                        retriedYesterday: retriedYesterday)
            publishOverlay(bat: nil, pit: nil, directBat: false, directPit: false)
            return
        }

        // Games-played gate for Final games. Three resolutions:
        //
        // • bdl_G == db_G  → overlay finals normally (the box-score
        //   data exists but neither BDL nor our DB has absorbed
        //   it yet).
        // • bdl_G  > db_G  → BDL has absorbed a final our nightly
        //   hasn't. Fetch BDL's full season totals and use them as
        //   the displayed stats via the per-side `usesBDLDirect*` flags,
        //   so the user sees current numbers instead of stale DB.
        // • Otherwise → skip finals (would double-count) but keep
        //   live games. Two-way needs the rule satisfied on the
        //   relevant side(s).
        //
        // Live games are never in the nightly by definition; they
        // bypass the gate.
        var totalBat = BoxBattingLine()
        var totalPit = BoxPitchingLine()
        var sawBat = false
        var sawPit = false

        // Diagnostic capture — see `logStatPath`. Nil/false when `hasFinal` is
        // false, which is itself the answer in the live-only case.
        var diagDB: (Int?, Int?) = (nil, nil)
        var diagBDLGP: (Int?, Int?) = (nil, nil)
        var diagIncludesToday = (false, false)
        var diagFinalDateET: String? = nil
        var diagBDLDirect = "not fetched"

        if hasFinal {
            let season = CurrentSeason.year
            let rows = (try? await bdl.getSeasonStats(
                playerIds: [bdlPlayerId], season: season,
            )) ?? []
            // The REGULAR row: once he has played in the postseason BDL sends
            // two, in no guaranteed order.
            let bdlSeason = BDLSeasonStat.regularRow(in: rows, for: bdlPlayerId)
            let dbBattingG   = currentBatting?.standard?.G
            let dbPitchingG  = currentPitching?.standard?.G
            let bdlBattingG  = bdlSeason?.battingGp
            let bdlPitchingG = bdlSeason?.pitchingGp
            // Absorption signal from our own gamelog tables.
            // `dbG == bdlG` alone is ambiguous — it could mean
            // "neither side absorbed yet" (overlay should fire) OR
            // "both sides absorbed" (overlay would double-count).
            // `includesToday` from `/batter-stats-at-date` /
            // `/pitcher-record-at-date` answers the GP-equal
            // ambiguity directly: true → the game is already in
            // batting_gamelogs / pitching_gamelogs, so the overnight
            // totals already cover it. Fetches are best-effort; any
            // failure falls back to the historical behavior (treat
            // as not-absorbed, fire the overlay).
            //
            // Fetch only when there's GP data to compare on that
            // side. `dbG == nil` (no current-season row of that
            // type) or `bdlG == nil` (BDL doesn't carry that side)
            // means the gate below short-circuits anyway, so the
            // network call would be wasted work.
            // ⚠️ Derived, no longer nil. The season row carries its own
            // write time (`stats_last_updated`, per row); a final that
            // started BEFORE that stamp is already in the row, one that
            // started after is not. See
            // `OverlayDecision.seasonRowIncludes(written:firstPitch:)`
            // for why this can only ever suppress, never fire.
            let iso = ISO8601DateFormatter()
            iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            let isoPlain = ISO8601DateFormatter()
            isoPlain.formatOptions = [.withInternetDateTime]
            func parse(_ s: String?) -> Date? {
                guard let s else { return nil }
                return iso.date(from: s) ?? isoPlain.date(from: s)
            }
            let firstPitch = earliestFinalStart
            let batSeasonWritten = parse(currentBatting?.stats_last_updated)
            let pitSeasonWritten = parse(currentPitching?.stats_last_updated)
            let batRowHasToday = OverlayDecision.seasonRowIncludes(
                written: batSeasonWritten, firstPitch: firstPitch)
            let pitRowHasToday = OverlayDecision.seasonRowIncludes(
                written: pitSeasonWritten, firstPitch: firstPitch)
            var batterIncludesToday = false
            var pitcherIncludesToday = false
            var batterGamelogRows: Int? = nil
            var pitcherGamelogRows: Int? = nil
            if let date = finalGameDateET {
                if dbBattingG != nil && bdlBattingG != nil {
                    let outer = try? await api.getBatterStatsAtDate(
                        playerId: player.player_id, gameDate: date,
                    )
                    batterIncludesToday = (outer ?? nil)?.includesToday ?? false
                    batterGamelogRows  = (outer ?? nil)?.gamelogRows
                }
                if dbPitchingG != nil && bdlPitchingG != nil {
                    let outer = try? await api.getPitcherRecordAtDate(
                        playerId: player.player_id, gameDate: date,
                    )
                    pitcherIncludesToday = (outer ?? nil)?.includesToday ?? false
                    pitcherGamelogRows  = (outer ?? nil)?.gamelogRows
                }
            }
            // The rule itself lives in `OverlayDecision` — extracted so
            // it can be tested apart from the fetching, and so the three
            // branches (behind > 0 / == 0 / < 0) are stated in one place.
            let battingSide = OverlayDecision.Side(
                seasonG: dbBattingG, bdlG: bdlBattingG,
                gamelogRows: batterGamelogRows, includesToday: batterIncludesToday,
                seasonRowIncludesToday: batRowHasToday,
            )
            let pitchingSide = OverlayDecision.Side(
                seasonG: dbPitchingG, bdlG: bdlPitchingG,
                gamelogRows: pitcherGamelogRows, includesToday: pitcherIncludesToday,
                seasonRowIncludesToday: pitRowHasToday,
            )
            let decision = OverlayDecision.decide(batting: battingSide, pitching: pitchingSide)
            let shouldOverlayFinals = decision.shouldOverlayFinals
            // Captured for the diagnostic below — the three inputs that choose
            // the branch, plus what the OTHER branch would have produced.
            diagDB            = (dbBattingG, dbPitchingG)
            diagBDLGP         = (bdlBattingG, bdlPitchingG)
            diagIncludesToday = (batterIncludesToday, pitcherIncludesToday)
            diagFinalDateET   = finalGameDateET
            diagBDLDirect     = bdlSeason.map {
                "G=\($0.battingGp.map(String.init) ?? "nil") "
                + "H=\($0.battingH.map(String.init) ?? "nil")"
            } ?? "no bdl season row"
            // `shouldUseBDLDirect` follows the same nil-aware
            // pattern: if EITHER side has BDL ahead of DB, BDL has
            // absorbed a final our nightly hasn't, and the overlay
            // should use BDL's full season totals directly. Sides
            // with missing data don't contribute — the `if let`
            // guards short-circuit to false for those.
            let shouldUseBDLDirect: Bool = {
                guard !shouldOverlayFinals, bdlSeason != nil else { return false }
                if let db = dbBattingG, let bdl = bdlBattingG, bdl > db {
                    return true
                }
                if let db = dbPitchingG, let bdl = bdlPitchingG, bdl > db {
                    return true
                }
                return false
            }()
            if shouldUseBDLDirect, let bdlSeason {
                // Seed totalBat/totalPit with BDL's full season
                // totals — but ONLY on sides where BDL is actually
                // ahead. The previous version seeded based on the
                // `hasMeaningfulXxx` career-volume flags, which
                // either over-seeded (a two-way player whose
                // pitching is up-to-date got its pitching stats
                // overwritten with redundant BDL totals) or
                // under-seeded (a thin-sample rookie whose career
                // PA is < 50 was rejected even when BDL was ahead).
                // Live games (if any) will accumulate on top via
                // the existing per-game add() loop — BDL's
                // snapshot is post-final, today's live game is
                // separate. The per-side `usesBDLDirect*` flags tell the
                // renderer to REPLACE the overnight stats rather
                // than add to them.
                if let db = dbBattingG, let bdl = bdlBattingG, bdl > db {
                    totalBat = bdlSeason.toBattingLine()
                    sawBat = true
                    directBat = true
                }
                if let db = dbPitchingG, let bdl = bdlPitchingG, bdl > db {
                    totalPit = bdlSeason.toPitchingLine()
                    sawPit = true
                    directPit = true
                }
            }
            // ⚠️ BOUND THE FINALS TO WHAT THE COUNT SAYS IS MISSING, and
            // dedupe by game id.
            //
            // The schedule can offer more finals than the season row is
            // actually behind — a doubleheader, or a yesterday-retry that
            // enqueues a game already absorbed. Adding an extra one reads
            // as a plausible stat line and is wrong, which is the failure
            // this whole change exists to remove; adding one too few
            // leaves the row briefly stale, which self-corrects on the
            // next aggregate. Prefer short over inflated.
            //
            // Live games are never bounded away — the count describes
            // FINALS the aggregate has not absorbed, and a game in
            // progress is in neither.
            if shouldOverlayFinals {
                eligible = OverlayDecision.boundedGames(
                    eligible, budget: decision.budget,
                    isLive: { $0.isLive }, gameId: { $0.gameId },
                )
            }
            if !shouldOverlayFinals {
                // BDL-direct or not, finals shouldn't go through
                // the per-game add() — BDL totals already cover
                // them (BDL-direct path) OR they'd double-count
                // (non-BDL-direct path).
                eligible.removeAll { !$0.isLive }
                if eligible.isEmpty {
                    // No live games remain. Publish whatever
                    // BDL-direct totals we computed (or do nothing
                    // when neither side qualified).
                    logStatPath(
                        sawBat || sawPit ? "bdl-direct" : "neither",
                        db: diagDB, bdlGP: diagBDLGP,
                        includesToday: diagIncludesToday,
                        finalDateET: diagFinalDateET,
                        eligible: eligible, retriedYesterday: retriedYesterday,
                        overlayWouldGive: "not taken (gate failed)",
                        bdlDirectWouldGive: diagBDLDirect)
                    if sawBat || sawPit {
                        publishOverlay(bat: sawBat ? totalBat : nil, pit: sawPit ? totalPit : nil,
                                       directBat: directBat, directPit: directPit)
                        hasLiveGame      = false
                    } else {
                        publishOverlay(bat: nil, pit: nil, directBat: false, directPit: false)
                    }
                    return
                }
            }
        }

        // Fan out stats fetches in parallel.
        let perGame: [(bat: BoxBattingLine?, pit: BoxPitchingLine?, isLive: Bool)]
            = await withTaskGroup(
                of: (BoxBattingLine?, BoxPitchingLine?, Bool)?.self
            ) { group in
                for entry in eligible {
                    let gid = entry.gameId
                    let live = entry.isLive
                    group.addTask {
                        guard let rows = try? await bdl.getGameStats(gameId: gid) else {
                            return nil
                        }
                        // BDL returns one row per (player, side) — a
                        // two-way player gets two rows in the same
                        // response, one batting one pitching. Sum
                        // across them for the overlay.
                        let mine = rows.filter { $0.player.id == bdlPlayerId }
                        guard !mine.isEmpty else { return nil }
                        var bat: BoxBattingLine? = nil
                        var pit: BoxPitchingLine? = nil
                        for r in mine {
                            if let line = Self.bdlBattingLine(r) {
                                if var existing = bat { existing.add(line); bat = existing }
                                else                  { bat = line }
                            }
                            if var line = Self.bdlPitchingLine(r) {
                                line.unknown = UnknownRule.decisionUnknowns(gameLines: rows, isLive: live)
                                if var existing = pit { existing.add(line); pit = existing }
                                else                  { pit = line }
                            }
                        }
                        return (bat, pit, live)
                    }
                }
                var hits: [(BoxBattingLine?, BoxPitchingLine?, Bool)] = []
                for await maybe in group {
                    if let m = maybe { hits.append(m) }
                }
                return hits.map { (bat: $0.0, pit: $0.1, isLive: $0.2) }
            }

        var anyLive = false

        for entry in perGame {
            if let b = entry.bat, b.appeared { totalBat.add(b); sawBat = true }
            if let p = entry.pit, p.appeared { totalPit.add(p); sawPit = true }
            if entry.isLive { anyLive = true }
        }

        let overlaySummary = sawBat
            ? "G=+\(totalBat.games) AB=+\(totalBat.AB) H=+\(totalBat.H)"
            : (sawPit ? "pitching only" : "nothing matched the player")
        logStatPath(
            (sawBat || sawPit) ? "overlay" : "overlay-empty",
            db: diagDB, bdlGP: diagBDLGP,
            includesToday: diagIncludesToday,
            finalDateET: diagFinalDateET,
            eligible: eligible, retriedYesterday: retriedYesterday,
            overlayWouldGive: overlaySummary,
            bdlDirectWouldGive: diagBDLDirect)
        guard sawBat || sawPit else {
            publishOverlay(bat: nil, pit: nil, directBat: false, directPit: false)
            return
        }
        publishOverlay(bat: sawBat ? totalBat : nil, pit: sawPit ? totalPit : nil,
                       directBat: directBat, directPit: directPit)
        hasLiveGame      = anyLive
    }

    /// BDL `BDLPlayerStat` → batting line. Returns nil when the
    /// row has no batting activity (pure pitching appearances on
    /// a two-way player's other row).
    nonisolated private static func bdlBattingLine(_ s: BDLPlayerStat) -> BoxBattingLine? {
        let ab = s.atBats ?? 0
        let bb = s.bb ?? 0
        let pa = s.plateAppearances ?? 0
        // Skip if no plate appearances. `appeared` flag elsewhere
        // gates the overlay sum, so an all-zeros row would no-op
        // anyway — but bailing here avoids a wasted `add()`.
        if ab == 0, bb == 0, pa == 0 { return nil }
        // BDL's per-game row carries season-to-date AVG / OBP /
        // SLG as of (and including) this game. OPS isn't shipped
        // directly — derive from OBP + SLG when both are present
        // (the same convention the box-score synthesizer uses).
        let opsValue: Double? = (s.obp != nil && s.slg != nil)
            ? (s.obp! + s.slg!)
            : nil
        // The activity rule, as the server applies it to the same line.
        var unknown: Set<String> = []
        for (name, value) in [("doubles", s.doubles), ("triples", s.triples), ("HBP", s.hitByPitch),
                              ("SF", s.sacFlies), ("SB", s.stolenBases)]
        where UnknownRule.battingUnknown(name, value: value, ab: ab, bb: bb) {
            unknown.insert(name)
        }
        var line = BoxBattingLine(
            games:   1,
            AB:      ab,
            R:       s.runs           ?? 0,
            H:       s.hits           ?? 0,
            doubles: s.doubles        ?? 0,
            triples: s.triples        ?? 0,
            HR:      s.hr             ?? 0,
            RBI:     s.rbi            ?? 0,
            BB:      bb,
            SO:      s.k              ?? 0,
            SB:      s.stolenBases    ?? 0,
            HBP:     s.hitByPitch     ?? 0,
            SF:      s.sacFlies       ?? 0,
            seasonAVG: s.avg,
            seasonOBP: s.obp,
            seasonSLG: s.slg,
            seasonOPS: opsValue
        )
        line.unknown = unknown
        return line
    }

    /// BDL `BDLPlayerStat` → pitching line. Returns nil when the
    /// row has no pitching activity.
    nonisolated static func bdlPitchingLine(_ s: BDLPlayerStat) -> BoxPitchingLine? {
        // BDL's per-game `ip` is a baseball-notation string ("5.2"
        // = 5⅔, "0.1" = ⅓), NOT a decimal — parse to true decimal
        // before any arithmetic. "0.0" is a pitcher who recorded
        // no out: his hits, walks and runs still count.
        guard let ipStr = s.ip, !ipStr.isEmpty else { return nil }
        let ip = Self.parseInningsString(ipStr)
        return BoxPitchingLine(
            games: 1,
            IP:    ip,
            H:     s.pHits ?? 0,
            R:     s.pRuns ?? 0,
            ER:    s.er    ?? 0,
            BB:    s.pBb   ?? 0,
            SO:    s.pK    ?? 0,
            HR:    s.pHr   ?? 0,
            W:     s.wins  ?? 0,
            L:     s.losses ?? 0,
            SV:    s.saves ?? 0
        )
    }

    /// Kick off a 60-second poll that re-runs `loadRecentGameStats()`
    /// while the player's team has a game in progress. Idempotent —
    /// cancels any existing task before installing a new one so it's
    /// safe to call multiple times. Self-terminates when
    /// `teamHasLiveGame` flips to false (all games finished); the
    /// view-side `.onDisappear` calls `stopRecentGameRefresh()` as a
    /// belt-and-suspenders so a backgrounded profile doesn't keep
    /// the task alive across screens.
    func startRecentGameRefresh() {
        stopRecentGameRefresh()
        guard !isRetired else { return }
        guard teamHasLiveGame else { return }
        refreshTask = Task { @MainActor [weak self] in
            // Fire one refresh immediately on task start so the LIVE
            // badge appears without waiting a full 60s window. The
            // BDL client's in-process TTL cache collapses the call
            // when this method is invoked right after the initial
            // `loadRecentGameStats()` from `loadData` — no double
            // HTTP cost. The defense matters when the method is
            // called fresh (e.g. profile re-entry after backgrounding,
            // or a game flipping to Live between initial load and
            // the timer kickoff).
            if let strong = self {
                await strong.loadRecentGameStats()
                if !strong.teamHasLiveGame { return }
            } else {
                return
            }
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 60 * 1_000_000_000)
                guard !Task.isCancelled, let self else { return }
                await self.loadRecentGameStats()
                // Exit once the schedule no longer has any live
                // games for this team — once everything's final,
                // overnight totals are the next state change.
                if !self.teamHasLiveGame { return }
            }
        }
    }

    func stopRecentGameRefresh() {
        refreshTask?.cancel()
        refreshTask = nil
        postseasonRefreshTask?.cancel()
        postseasonRefreshTask = nil
    }

    /// While the league's postseason runs and his game is in progress, reload
    /// `/players/{id}/postseason` — whose totals carry the backend's live line
    /// — on the live store's cadence, so both Overview postseason boxes move
    /// with the game. Stops once neither his team's live game nor a live line
    /// remains; `stopRecentGameRefresh` (the view's `.onDisappear`) cancels it.
    func startPostseasonLiveRefresh() {
        postseasonRefreshTask?.cancel()
        guard postseason?.current.leagueInProgress == true else { return }
        guard teamHasLiveGame || postseason?.live != nil else { return }
        postseasonRefreshTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: LiveGameStore.defaultRefreshIntervalNanos)
                guard !Task.isCancelled, let self else { return }
                await self.loadPostseason()
                if !(self.teamHasLiveGame || self.postseason?.live != nil) { return }
            }
        }
    }

    /// `yyyy-MM-dd` in local timezone for BDL's `dates[]` filter.
    /// `yyyy-MM-dd` for today, anchored to US Eastern time. MLB
    /// schedules games off ET, and the BDL client's `getTeamGames`
    /// expects a date in the same calendar. Anchoring this formatter
    /// to `America/New_York` (instead of the device's local timezone)
    /// prevents the "device on PT at 11pm sees today as yesterday"
    /// bug — at 23:00 PT a request for `today` would resolve to
    /// PT's date string (the calendar day already over on the East
    /// Coast) and miss tonight's game which BDL files under ET's
    /// next day.
    /// The schedule games the season overlay may add to the player's line —
    /// regular season only (`SeasonType`). A Wild Card final is on the same
    /// BDL schedule and must never land on the regular-season line.
    nonisolated static func overlayCandidates(_ games: [BDLGame]) -> [BDLGame] {
        games.filter(\.isRegularSeason)
    }

    private static let dateOnly: DateFormatter = {
        let f = DateFormatter()
        f.calendar = .init(identifier: .gregorian)
        f.timeZone = TimeZone(identifier: "America/New_York") ?? .current
        f.locale   = .init(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd"
        return f
    }()

    /// MLB conventions ship innings as "5.2" → 5 and ⅔ innings, NOT
    /// 5.2 in decimal. Convert to true decimal (5.667) so it can be
    /// added to the overnight Float-stored IP without distortion.
    /// `nonisolated` so the nonisolated `bdlPitchingLine` in this
    /// `@MainActor` class can call it without an actor hop.
    nonisolated private static func parseInningsString(_ s: String?) -> Double {
        guard let s, !s.isEmpty else { return 0 }
        if let dot = s.firstIndex(of: ".") {
            let whole = Double(s[..<dot]) ?? 0
            let after = s.index(after: dot)
            let frac = Double(s[after...]) ?? 0
            return whole + frac / 3.0
        }
        return Double(s) ?? 0
    }

    private func loadAwards() async {
        isLoadingAwards = true
        do {
            awards = try await api.getPlayerAwards(playerId: player.player_id)
        } catch {
            // Award absence shouldn't bubble a screen-level error
            // ("Couldn't load profile") — a player with no awards
            // and no votes legitimately 404s.
        }
        isLoadingAwards = false
    }

    private func loadPostseason() async {
        do {
            postseason = try await api.getPlayerPostseason(playerId: player.player_id)
        } catch {
            // Never a screen-level error: without it the profile just has
            // no postseason view, exactly as for a player who never played one.
        }
    }

    private func loadHotColdSeason() async {
        seasonPhase = await HotColdSeason.load()
    }

    private func loadCurrentBatting() async {
        isLoadingCurrentBatting = true
        do {
            currentBatting = try await api.getPlayerCurrentStats(playerId: player.player_id)
        } catch {
            recordError(error)
        }
        isLoadingCurrentBatting = false
    }

    private func loadCareerBatting() async {
        isLoadingCareerBatting = true
        do {
            careerBatting = try await api.getPlayerCareerStats(playerId: player.player_id)
        } catch {
            recordError(error)
        }
        isLoadingCareerBatting = false
    }

    private func loadCurrentPitching() async {
        isLoadingCurrentPitching = true
        do {
            currentPitching = try await api.getPitcherCurrentStats(playerId: player.player_id)
        } catch {
            recordError(error)
        }
        isLoadingCurrentPitching = false
    }

    /// Best-effort: a failure leaves the table as it was, with no error shown.
    private func loadSeasonTeams() async {
        seasonTeams = (try? await api.getSeasonTeams(playerId: player.player_id)) ?? nil
    }

    private func loadCareerPitching() async {
        isLoadingCareerPitching = true
        do {
            careerPitching = try await api.getPitcherCareerStats(playerId: player.player_id)
        } catch {
            recordError(error)
        }
        isLoadingCareerPitching = false
    }

    /// Don't clobber the first error — once we've surfaced a failure, keep
    /// it visible. The other parallel branches may succeed and replace
    /// their data; we only show one error in the UI at a time.
    private func recordError(_ error: Error) {
        if self.error == nil {
            self.error = error.localizedDescription
        }
    }
}


// MARK: - BDL season stats → BoxBattingLine / BoxPitchingLine

extension BDLSeasonStat {
    /// Convert BDL's season totals to a `BoxBattingLine` carrying
    /// the FULL season counts (not a delta). Used by the
    /// `usesBDLDirect*` path when BDL is ahead of the DB and
    /// the renderer needs to replace overnight stats. BDL doesn't
    /// ship HBP / SF; they're left at 0 and marked unknown, so PA and any
    /// rate the merge would build on them show "—".
    func toBattingLine() -> BoxBattingLine {
        var line = BoxBattingLine()
        line.games   = battingGp  ?? 0
        line.AB      = battingAb  ?? 0
        line.R       = battingR   ?? 0
        line.H       = battingH   ?? 0
        line.doubles = batting2B  ?? 0
        line.triples = batting3B  ?? 0
        line.HR      = battingHr  ?? 0
        line.RBI     = battingRbi ?? 0
        line.BB      = battingBb  ?? 0
        line.SO      = battingSo  ?? 0
        line.SB      = battingSb  ?? 0
        line.HBP     = 0
        line.SF      = 0
        line.unknown = ["HBP", "SF"]
        line.seasonAVG = battingAvg
        line.seasonOBP = battingObp
        line.seasonSLG = battingSlg
        line.seasonOPS = battingOps
        return line
    }

    /// Pitcher counterpart to `toBattingLine`. BDL's
    /// `pitching_ip` is in baseball notation (22.2 = 22⅔) so the
    /// converter promotes it to true decimal before storing on
    /// `BoxPitchingLine.IP`. R isn't shipped on the season-stats
    /// endpoint; ER is the relevant counter for ERA anyway.
    func toPitchingLine() -> BoxPitchingLine {
        var line = BoxPitchingLine()
        line.games = pitchingGp ?? 0
        line.IP    = BDLSeasonStat.ipBaseballToDecimal(pitchingIp)
        line.H     = pitchingH  ?? 0
        line.R     = 0
        line.ER    = pitchingEr ?? 0
        line.BB    = pitchingBb ?? 0
        line.SO    = pitchingK  ?? 0
        line.HR    = pitchingHr ?? 0
        line.W     = pitchingW  ?? 0
        line.L     = pitchingL  ?? 0
        line.SV    = pitchingSv ?? 0
        line.GS    = pitchingGs ?? 0
        return line
    }

    /// Baseball notation → true decimal: 22.2 → 22.667.
    /// nil / non-positive → 0.
    private static func ipBaseballToDecimal(_ v: Double?) -> Double {
        guard let v, v > 0 else { return 0 }
        let whole = Int(v)
        let outs  = Int(((v - Double(whole)) * 10).rounded())
        return Double(whole) + Double(outs) / 3.0
    }
}
