//
//  HomeViewModel.swift
//  BaseballStats
//
//  Drives the Home tab. Fetches a ±5-day window of games for the
//  user's favorite team and the current-year standings, then
//  projects a few derived shapes (last/next game, recent+upcoming
//  strip, record, standing) the view binds to directly.
//
//  Auto-refresh: 60s polling while any game in the window is live.
//

import Combine
import Foundation

@MainActor
final class HomeViewModel: ObservableObject {
    /// Last 3 finals + next 3 upcoming (or live if any), oldest →
    /// newest. Up to 7 entries; fewer when the team is off mid-week.
    @Published var recentAndUpcoming: [Game] = []
    @Published var lastGame: Game?
    @Published var nextGame: Game?
    @Published var teamRecord: TeamRecord?
    @Published var teamStanding: TeamStandingInfo?

    /// Favorite team's current streak ("W2" / "L3") + last-ten record
    /// (e.g. (6, 4) for L10 6-4). Pulled from our backend's
    /// `/teams/standings?year=N` endpoint — BDL's standings response
    /// only carries W/L, not these dynamic fields. Optional everywhere
    /// because pre-current-season + cold-start scenarios leave them
    /// nil; the hero card hides the row when they are.
    @Published var teamStreakCode: String?
    @Published var teamLastTenW: Int?
    @Published var teamLastTenL: Int?
    /// How the team's season stands — over (and how it ended) or not. The hero
    /// shows it once there's nothing left to play. nil before the first load.
    @Published var seasonResult: SeasonResult?
    @Published var isLoading: Bool = false
    /// In-flight `finalize` retry chain — a later game ending supersedes an
    /// earlier chase instead of running two refreshes at once.
    private var finalizeTask: Task<Void, Never>?
    @Published var didLoad: Bool = false
    @Published var error: String?
    /// The last load of the team's games, and of its record, got no answer — so the
    /// card says it couldn't load instead of "No recent games".
    @Published private(set) var scheduleFailed = false
    @Published private(set) var recordFailed = false
    @Published private(set) var newsFailed = false
    /// Counts "Try Again" on the card, so the cards that load themselves try again too.
    @Published private(set) var retries = 0

    /// Standings + records for ALL teams — passed into BoxScoreView
    /// when the user taps a strip card, so the box score's header
    /// can render division rank + W-L for both sides.
    @Published var teamRecords: [Int: TeamRecord] = [:]
    @Published var teamStandings: [Int: TeamStandingInfo] = [:]

    /// Team-leader cards for the four batting + four pitching stats.
    /// nil before the first fetch; an empty inner array means the
    /// fetch landed but the leaderboard returned no qualifying rows.
    @Published var teamLeaders: TeamLeaders?
    @Published var isLoadingLeaders: Bool = false

    /// Last stat the user tapped on the See-All Team Leaders sheet.
    /// Persisted on the VM so re-opening the sheet returns to the
    /// same column. nil before any selection is made — the sheet
    /// falls back to its own default in that case.
    @Published var selectedLeaderStat: String?

    /// Hydrated bio + summary stat line for each id in
    /// `FavoritePlayersStore.shared.playerIds`, preserving the
    /// store's order. Refetched whenever the id list changes.
    @Published var favoritePlayers: [FavoritePlayerDisplay] = []
    @Published var isLoadingFavorites: Bool = false

    /// Active roster for the favorite team — BDL's active list with
    /// each player's MLBAM id resolved + current-season stat line
    /// folded in. Empty before the first fetch; the compact roster
    /// strip and the Roster sheet both read from this.
    @Published var roster: [RosterPlayer] = []
    @Published private(set) var rosterPhase = LoadPhase.pending

    /// Currently-injured players for the favorite team, sorted by
    /// severity ascending (Day-To-Day → 10-Day IL → 15-Day IL →
    /// 60-Day IL). Empty when there are no injuries OR before the
    /// first fetch completes; the Home tab hides the whole Injury
    /// Report section in either case.
    @Published var injuredPlayers: [InjuredPlayer] = []
    /// `{bdl_id → resolved PlayerSearchResult}`, resolved by the server in
    /// `/teams/{id}/roster`. Missing entries mean the lookup failed — the
    /// corresponding row is rendered as non-tappable.
    @Published var injuredPlayersResolved: [Int: PlayerSearchResult] = [:]
    @Published var isLoadingInjuries: Bool = false

    /// Season-by-season history for the favorite franchise, most-
    /// recent year first, filtered to `year >= 1900` so the Hub
    /// table doesn't get cluttered with 19th-century NL/AA rows.
    /// Uses the existing `TeamStanding` shape (shared with the
    /// Standings tab) — it's a strict superset of what the history
    /// sheet renders.
    @Published var teamHistory: [TeamStanding] = []
    /// Every postseason series the franchise has played in (winner
    /// or loser), pulled from the SeriesPost pipeline. Used together
    /// with `teamHistory` so the year row can display "🏆 WS" /
    /// "NLCS" / etc. without per-row fetches.
    @Published var teamPostseason: [TeamPostseasonSeries] = []
    /// Major-award winners (MVP / CY Young / ROY / Gold Glove /
    /// Silver Slugger) across the franchise's history, grouped by
    /// award type. Loaded alongside `teamHistory`; empty before the
    /// first fetch or when the franchise has no winners on record.
    @Published var teamAwards: [TeamAwardGroup] = []
    @Published private(set) var historyPhase = LoadPhase.pending
    @Published private(set) var awardsPhase = LoadPhase.pending

    /// Team news (MLB.com RSS). Nice-to-have: a failed/empty fetch leaves
    /// this empty and the Home section hides itself rather than erroring.
    @Published var news: [NewsArticle] = []
    @Published var isLoadingNews: Bool = false
    /// Whether the news requests have come back for the team shown, with or without news.
    @Published private(set) var newsAnswered = false

    /// League-wide news teaser (team omitted), deduped to collapse the
    /// cross-team syndicated copies the league feed returns. Powers the
    /// "League" toggle in the Home news carousel.
    @Published var leagueNews: [NewsArticle] = []

    /// `{year → list of series the team played that year}`. Built
    /// off `teamPostseason` so the history table can do an O(1)
    /// lookup per row instead of re-scanning the array per cell.
    var postseasonByYear: [Int: [TeamPostseasonSeries]] {
        Dictionary(grouping: teamPostseason) { $0.year }
    }

    /// First live game in the favorite team's ±5-day window, if any.
    /// `recentAndUpcoming` is already team-scoped (every entry has
    /// the favorite in either `home` or `away`), so a plain
    /// `phase == .live` scan is sufficient.
    var liveGame: Game? {
        recentAndUpcoming.first { $0.phase == .live }
    }

    /// True when the favorite team is currently in a live game.
    /// Drives the hero card's live-score branch and the 30s auto-
    /// refresh cadence on the polling task.
    var hasLiveGame: Bool {
        liveGame != nil
    }

    /// The favourite's games this session watched LEAVE `liveList`. Same
    /// mechanism, same reason, as `ScoresViewModel.endedLocally` — the BDL
    /// slate that supplies `Game.phase` keeps calling a game live for minutes
    /// after the last out, so the hero line and the strip card were drawing an
    /// inning off a linescore frozen at the final pitch.
    @Published private(set) var endedLocally: Set<Int> = []

    /// Membership from the previous tick. NOT derived from `phase`, unlike the
    /// `wereLive` that triggers the chase below: a game whose slate turns live
    /// a moment before the list does has never been in the list, and calling
    /// its absence an ending would show a starting game as finished.
    private var previouslyInLiveList: Set<Int> = []

    /// The one question the Home views ask. Shared with Scores via
    /// `LiveStatus` so the two screens cannot drift the way they just did.
    func isOver(_ game: Game) -> Bool {
        LiveStatus.isOver(phaseIsFinal: game.phase == .final,
                          gamePk:       game.gamePk,
                          endedLocally: endedLocally)
    }

    private let bdl: BallDontLieClient
    private let api: APIClient
    /// The team's season from our server (`/teams/{id}/schedule`) — the read
    /// that says a game is final, so it sits behind a seam (LiveSeams.swift)
    /// the live→final tests can drive. Everything else goes through `bdl` and
    /// `api`.
    private let schedule: TeamScheduleProviding

    private let finalizeDelays: [UInt64]

    init(
        bdl: BallDontLieClient = .shared,
        api: APIClient = .shared,
        schedule: TeamScheduleProviding? = nil,
        finalizeDelays: [UInt64] = LiveFinalize.defaultDelays,
    ) {
        self.bdl = bdl
        self.api = api
        self.schedule = schedule ?? api
        self.finalizeDelays = finalizeDelays
    }

    /// Full reload: ±5 days of team games + standings. Cheap on
    /// repeat calls — the server caches the team's season for a minute
    /// while it has a game today. `bypassCache` is set only by `finalize` —
    /// see there; it asks the server for a copy no older than ten seconds.
    /// - Parameter quiet: run as a background refresh — no loading spinner, and
    ///   a fetch that comes back empty leaves the previous games on screen
    ///   instead of blanking the hero card. The schedule fetch below swallows
    ///   its error with `try?`, so a network failure is indistinguishable from
    ///   "this team has no games", and assigning that would wipe the card on a
    ///   single dropped request. Set by `periodicRefresh`; never by a user
    ///   action, where an empty result IS the answer.
    /// The team this page is showing. Set by `load`; see `showTeam`.
    private(set) var shownTeamId: Int?

    /// ⚠️ A FAVOURITE-TEAM SWITCH STARTS FROM EMPTY. The page used to keep the old team's leaders,
    /// roster, history and news on screen for the seconds the six loaders took — and when a standings
    /// call failed, the new team's hero card kept the OLD team's record and streak for good
    /// (pre-release audit, 2026-12-01). The same team reloading keeps what it has, so a failed
    /// refresh still leaves the last good numbers up.
    private func showTeam(_ bdlTeamId: Int) {
        guard shownTeamId != bdlTeamId else { return }
        if shownTeamId != nil {
            lastGame = nil; nextGame = nil; recentAndUpcoming = []; seasonResult = nil
            teamRecord = nil; teamStanding = nil
            teamStreakCode = nil; teamLastTenW = nil; teamLastTenL = nil
            teamLeaders = nil; roster = []; injuredPlayers = []; injuredPlayersResolved = [:]
            teamHistory = []; teamPostseason = []; teamAwards = []; news = []; newsAnswered = false
            endedLocally = []
            rosterPhase = .pending; historyPhase = .pending; awardsPhase = .pending
            scheduleFailed = false; recordFailed = false; newsFailed = false
            didLoad = false      // the new club opens whole, like the first one
        }
        shownTeamId = bdlTeamId
    }

    /// A load for `bdlTeamId` may still publish: the page hasn't moved to another team since it began.
    private func isShowing(_ bdlTeamId: Int) -> Bool {
        shownTeamId == nil || shownTeamId == bdlTeamId
    }

    func load(bdlTeamId: Int, bypassCache: Bool = false, quiet: Bool = false) async {
        showTeam(bdlTeamId)
        if !quiet {
            isLoading = true
            error = nil
        }
        let today = Date()
        let cal = Calendar.current
        let year = cal.component(.year, from: today)

        let likelySeason = Self.recordSeason(calendarYear: year, games: [], current: CurrentSeason.year)
        async let likelyStandings: [BDLStandingsEntry]? = try? bdl.getStandings(season: likelySeason)
        async let likelyForm = (try? await api.getStandings(year: likelySeason)) ?? nil

        let dates: [String] = (-5...5).compactMap { offset in
            cal.date(byAdding: .day, value: offset, to: today)
                .map { ScoresViewModel.iso($0) }
        }

        // The team's season from our server — one request where the hero
        // used to make eleven balldontlie calls, one per day — cut to the
        // same ±5 Eastern days the per-day calls covered.
        var fetched: [Game] = []
        var seen: Set<Int> = []
        var seasonGames: [BDLGame] = []
        var result: SeasonResult?
        var opener: BDLGame?
        var answered = false
        if let season = try? await schedule.getTeamSchedule(bdlTeamId: bdlTeamId, season: year,
                                                            fresh: bypassCache) {
            answered = true
            seasonGames = season.games.filter { !$0.hasPlaceholderTeam }
            result = season.seasonResult
            opener = season.nextSeasonFirstGame
            let window = Set(dates)
            for g in seasonGames where !seen.contains(g.id) {
                guard let day = BallDontLieClient.easternDateString(for: g),
                      window.contains(day) else { continue }
                seen.insert(g.id)
                fetched.append(g.toGame())
            }
        }
        // Before Opening Day this year's schedule holds no finished game, so
        // the hero shows how last season ended, and this season's opener next.
        var lastSeasonGames: [BDLGame] = []
        if !seasonGames.contains(where: { $0.status == "STATUS_FINAL" }) {
            if let last = try? await schedule.getTeamSchedule(bdlTeamId: bdlTeamId, season: year - 1,
                                                              fresh: false) {
                lastSeasonGames = last.games.filter { !$0.hasPlaceholderTeam }
                result = last.seasonResult
                opener = Self.firstRegularGame(seasonGames) ?? last.nextSeasonFirstGame
            } else {
                answered = false      // a year with no games yet, and last year's unknown
            }
        }
        guard isShowing(bdlTeamId) else { return }      // switched team mid-load: the new load owns the page
        let sorted = Game.numberingDoubleheaders(fetched).sorted {
            ($0.startDate ?? .distantFuture) < ($1.startDate ?? .distantFuture)
        }

        // A quiet tick that fetched nothing is a failed tick, not an empty
        // schedule — keep what is on screen. A user-initiated load still
        // assigns, because for them an empty result is a real answer.
        // ⚠️ `isLoading` is the FIRST load's, not this tick's: clearing it here
        // uncovered Home half-loaded all winter, and the L10 and streak pills
        // then pushed the card down.
        // Except when the card says it couldn't load: then any answer is news.
        let recovering = answered && (scheduleFailed || recordFailed)
        if quiet && sorted.isEmpty && !recovering { return }
        // A failed reload keeps the games already on the card, as the record is kept below.
        let keepsGames = !answered && (lastGame != nil || nextGame != nil)
        if !keepsGames {
            let finals = sorted.filter { $0.phase == .final }
            let liveOrPreview = sorted.filter { $0.phase != .final }
            // The last game in the five-day window, else the season's last — so an
            // eliminated team, or one on a long break, still shows its last result.
            self.lastGame = finals.last ?? Self.lastFinal(seasonGames + lastSeasonGames)
            // `nextGame` prioritizes live > earliest upcoming in the window, then the
            // season's next game to be played, then — once the season is over — next
            // season's opener, if balldontlie lists it.
            self.nextGame = liveOrPreview.first(where: { $0.phase == .live })
                ?? liveOrPreview.first
                ?? Self.nextToPlay(seasonGames)
                ?? ((result?.isOver ?? false) ? opener?.toGame() : nil)
            self.seasonResult = result
            self.recentAndUpcoming = Self.buildStrip(
                finals: finals, liveOrPreview: liveOrPreview,
            )
            // Drop ids no longer on the strip — a favourite-team switch or a day
            // rollover must not carry yesterday's endings across.
            self.endedLocally.formIntersection(Set(self.recentAndUpcoming.map(\.gamePk)))
        }
        scheduleFailed = !answered && lastGame == nil && nextGame == nil

        let recordSeason = Self.recordSeason(calendarYear: year, games: seasonGames, current: CurrentSeason.year)
        var standingsResult = await likelyStandings
        if recordSeason != likelySeason {
            standingsResult = try? await bdl.getStandings(season: recordSeason)
        }
        guard isShowing(bdlTeamId) else { return }
        if let standings = standingsResult {
            self.teamRecords   = Self.recordsByBDLTeamId(standings)
            self.teamStandings = Self.standingsByBDLTeamId(standings)
            self.teamRecord    = self.teamRecords[bdlTeamId]
            self.teamStanding  = self.teamStandings[bdlTeamId]
        }
        self.recordFailed = standingsResult == nil && self.teamRecord == nil

        // Streak + last-ten come from our backend (BDL doesn't ship
        // them on `/standings`). Best-effort: failures leave the
        // fields nil and the hero card just hides the secondary
        // line. Fired AFTER the primary state lands so the card can
        // paint everything else without waiting on this.
        var standingsLastUpdated: String?
        var recentForm: RecentForm?
        // Hoisted out of the fetch block below so the streak overlay
        // (which needs the full league rows + the favorite's Lahman
        // code) can reuse them after the `deltas` are computed.
        let favLahmanCode = bdlToLahmanTeamId[bdlTeamId]
        var standingsRows: [TeamStanding] = []
        if let lahmanCode = favLahmanCode {
            var fetchedStandings = await likelyForm
            if recordSeason != likelySeason {
                fetchedStandings = (try? await api.getStandings(year: recordSeason)) ?? nil
            }
            guard isShowing(bdlTeamId) else { return }
            if let resp = fetchedStandings {
                standingsLastUpdated = resp.last_updated
                standingsRows = resp.standings ?? []
                recentForm    = resp.recent_form
                if let row = resp.standings?.first(where: { $0.team_id == lahmanCode }) {
                    self.teamStreakCode = row.streak_code
                    self.teamLastTenW   = row.last_ten_w
                    self.teamLastTenL   = row.last_ten_l
                }
                // ⚠️ THE FEED'S L10 WINS WHERE IT EXISTS. The row above comes
                // from a table the nightly writes once a day, so its L10 lags
                // by up to that long — and it looks correct roughly half the
                // time by luck, because L10 only moves when the game leaving
                // the window differs in result from the one entering. The feed
                // counted it from the games themselves.
                //
                // Nothing adjusts L10 the way the record and the streak are
                // adjusted; there is no delta to apply, because a rolling
                // window needs the game LEAVING it as well as the one joining,
                // and only the feed has that sequence.
                if let f = resp.recent_form?.teams[String(bdlTeamId)],
                   f.last_ten_games > 0 {
                    self.teamLastTenW = f.last_ten_w
                    self.teamLastTenL = f.last_ten_l
                }
            }
        }

        // Last season's record is finished: this spring's games must not be added to it.
        guard recordSeason == year else {
            isLoading = false
            didLoad = true
            return
        }

        // Fold today's not-yet-official finals into the record so the hero card
        // matches the Standings tab. Uses the ±5-day team window already in
        // `recentAndUpcoming`.
        //
        // ANCHORED, and it must be. The base here is BDL's standings, which
        // carry no timestamp; `standingsLastUpdated` belongs to our backend.
        // Gating one service's numbers on another's clock is what made the
        // record climb by one on every return to Home: once BDL absorbed a
        // final its base already held the win, but the backend's clock still
        // said the game was new. The anchor replaces that inference with a
        // count — the backend's own `G` at its own `last_updated` — so
        // "already absorbed" is measured rather than guessed.
        let anchorGamesPlayed: [Int: Int] = standingsRows.reduce(into: [:]) { acc, row in
            guard let code = row.team_id, let g = row.G,
                  let bdlId = lahmanToBDLTeamId[code] else { return }
            acc[bdlId] = g
        }
        // Captured BEFORE `apply` mutates `teamRecords`. Both `deltas` and
        // `recalculateGB` must measure absorption against the SAME records —
        // hand the streak the post-apply dict and it would count this tick's
        // own additions as already absorbed and drop them, leaving the pill a
        // game behind the record beside it.
        // ⚠️⚠️ THE ABSORPTION ANCHOR MUST BE THE SAME VINTAGE AS THE FIELD IT
        // ADJUSTS. Absorption answers "does the base already contain this
        // game?", which can only be asked about ONE base. Home displays two of
        // different ages — the RECORD is BDL's live standings, the STREAK is
        // our nightly table's `streak_code` — so a single answer applied to
        // both is wrong for whichever it was not computed against.
        //
        // ⚠️ THE RULE HAS BEEN BROKEN THREE TIMES, LOOKING DIFFERENT EACH TIME:
        //   1. The original cutoff asked "did we FETCH after this game
        //      started?" and applied it to BDL's numbers — a clock standing in
        //      for a count, about a base it did not describe.
        //   2. `.anchored` on the Standings tab compared our table against our
        //      table, so the difference was always zero: a guard that could not
        //      be seen failing because it never fired.
        //   3. Home measured against BDL's record and applied the answer to our
        //      table's streak. Once BDL caught up, the record needed nothing,
        //      the shared gate went false, and the streak was never walked —
        //      showing its raw base. A correct record beside a stale pill,
        //      which reads as a computation gone wrong rather than one that
        //      never ran.
        //
        // Hence TWO absorptions, one per vintage, each field taking its own.
        // Do not collapse them back "because they are usually equal" — they are
        // equal only while BDL and the nightly agree, which is exactly when
        // neither of them matters.
        func absorption(against current: [Int: TeamRecord])
            -> TodayRecordAdjustments.Absorption {
            if let feed = recentForm?.gamesPlayedByBDLId, !feed.isEmpty {
                return .counted(feedGamesPlayed: feed, current: current)
            }
            return .anchored(gamesPlayed: anchorGamesPlayed, current: current)
        }

        // Our nightly table's W-L, keyed by BDL id — the vintage the streak's
        // base comes from. The table is a SNAPSHOT of BDL taken at the nightly,
        // so it can trail BDL but never lead it; this delta set is therefore
        // always a superset of the BDL one, never smaller.
        let tableRecords: [Int: TeamRecord] = standingsRows.reduce(into: [:]) { acc, row in
            guard let code = row.team_id, let bdlId = lahmanToBDLTeamId[code],
                  let w = row.W, let l = row.L else { return }
            acc[bdlId] = TeamRecord(wins: w, losses: l, pct: nil)
        }

        // Captured BEFORE `apply` mutates `teamRecords`, or this tick's own
        // additions would read as already-absorbed.
        let bdlDeltas = TodayRecordAdjustments.deltas(
            from: recentAndUpcoming,
            lastUpdated: standingsLastUpdated,
            absorption: absorption(against: self.teamRecords),
        )
        let tableDeltas = TodayRecordAdjustments.deltas(
            from: recentAndUpcoming,
            lastUpdated: standingsLastUpdated,
            absorption: absorption(against: tableRecords),
        )

        // ⚠️ EACH BRANCH ON ITS OWN GATE. Sharing one was the bug above.
        if !bdlDeltas.isEmpty {
            self.teamRecords = TodayRecordAdjustments.apply(bdlDeltas, to: self.teamRecords)
            self.teamRecord  = self.teamRecords[bdlTeamId]
            // Re-derive the division rank from the ADJUSTED records, so the
            // position beside the record cannot contradict it. Recomputed from
            // the original BDL entries rather than the already-bumped dict —
            // `apply` returns records, not standings entries, and re-sorting a
            // partially-adjusted set would rank some clubs on today and others
            // on yesterday.
            if let entries = standingsResult {
                // BDL's deltas, because both the entries and the records
                // they sort are BDL's.
                self.teamStandings = Self.standingsByBDLTeamId(
                    entries, adjustments: bdlDeltas)
                self.teamStanding = self.teamStandings[bdlTeamId]
            }
        }

        // The streak, on its OWN gate and its own vintage: rolled forward
        // across the games our TABLE has not absorbed, which is the set that
        // matters for a field our table supplies.
        if !tableDeltas.isEmpty {
            let adjusted = TodayRecordAdjustments.recalculateGB(
                standings: standingsRows,
                games: recentAndUpcoming,
                adjustments: tableDeltas,
                lastUpdated: standingsLastUpdated,
                absorption: absorption(against: tableRecords),
            )
            if let code = favLahmanCode,
               let favEntry = adjusted[code],
               let strk = favEntry.strk {
                self.teamStreakCode = strk
            }
        }

        isLoading = false
        didLoad = true
    }

    /// Up to 7-card strip: last 3 finals (oldest-first) + first
    /// 4 from the live/upcoming slice. Bias toward upcoming when
    /// the team has more in front of them than behind (cold start
    /// in March / preseason).
    /// The season whose record, division place and streak the page shows: this year's once a
    /// regular-season game is final, else the app's current season. Read by the calendar alone,
    /// every team's record became "—" from Jan 1 until Opening Day.
    nonisolated static func recordSeason(calendarYear: Int, games: [BDLGame], current: Int) -> Int {
        if games.contains(where: { $0.isRegularSeason && $0.status == "STATUS_FINAL" }) { return calendarYear }
        return min(calendarYear, current)
    }

    /// The season's last finished game.
    nonisolated static func lastFinal(_ games: [BDLGame]) -> Game? {
        Game.numberingDoubleheaders(games.filter { $0.status == "STATUS_FINAL" }.map { $0.toGame() })
            .max { ($0.startDate ?? .distantPast) < ($1.startDate ?? .distantPast) }
    }

    /// The season's next game still to be played: not finished, not postponed
    /// or cancelled for good, not yet started.
    nonisolated static func nextToPlay(_ games: [BDLGame], now: Date = Date()) -> Game? {
        games.filter { $0.status == "STATUS_SCHEDULED" && ($0.startDate ?? .distantPast) > now }
            .min { ($0.startDate ?? .distantFuture) < ($1.startDate ?? .distantFuture) }?
            .toGame()
    }

    nonisolated static func firstRegularGame(_ games: [BDLGame]) -> BDLGame? {
        games.filter(\.isRegularSeason)
            .min { ($0.startDate ?? .distantFuture) < ($1.startDate ?? .distantFuture) }
    }

    private static func buildStrip(
        finals: [Game], liveOrPreview: [Game],
    ) -> [Game] {
        let recents  = finals.suffix(3)
        let upcoming = liveOrPreview.prefix(4)
        return Array(recents) + Array(upcoming)
    }

    /// Fold the shared `LiveGameStore`'s live-games list into the hero strip —
    /// the SAME merge the old self-fetched loop did, minus the fetch:
    /// `LiveGameStore` now owns the single `/live/games` poll (Phase 2, step 3),
    /// and the view feeds its `liveList` in here on every store update. Only the
    /// favorite's in-progress game (matched by gamePk) gets its score / inning
    /// refreshed; when it ends (drops out of the live set) do one full `load` to
    /// capture its final state + records.
    func applyLiveList(_ liveById: [Int: LiveGameSummary], bdlTeamId: Int) async {
        guard hasLiveGame else { return }
        let wereLive = Set(recentAndUpcoming.filter { $0.phase == .live }.map(\.gamePk))

        recentAndUpcoming = recentAndUpcoming.map { g in
            liveById[g.gamePk].map { g.merging(live: $0) } ?? g
        }
        if let ng = nextGame, let live = liveById[ng.gamePk] {
            nextGame = ng.merging(live: live)
        }

        // Rendering authority — recorded before the chase, which may never make
        // the slate agree. Only a game seen IN the list can leave it.
        let leftTheList = previouslyInLiveList.subtracting(liveById.keys)
        if !leftTheList.isEmpty {
            endedLocally.formUnion(leftTheList)
        }
        previouslyInLiveList = Set(liveById.keys)

        // The chase trigger stays phase-based: a spurious re-read is cheap and
        // self-limiting, and narrowing it would lose the app-opened-mid-game case.
        let ended = wereLive.subtracting(liveById.keys)
        if !ended.isEmpty {
            finalize(ended, bdlTeamId: bdlTeamId)   // a game finished — chase its final state
        }
    }

    /// FAST PATH for a game the app watched end — see the twin comment on
    /// `ScoresViewModel.finalize`. The periodic refresh wired in `HomeView` is
    /// what actually guarantees convergence now, and unlike this it also covers
    /// a game that went live and finished while Home sat idle. This stays for
    /// latency: the favourite's last out reads final in seconds rather than up
    /// to 90.
    ///
    /// Re-read the team's games until the just-ended ones are no longer `.live`.
    ///
    /// Was a single `await load(bdlTeamId:)`, which had two problems. It ran on
    /// the one tick where the game left `liveList` and never again (the list then
    /// settles, so `.onChange` stops firing), and it read `getGames(date:)`
    /// through a 30-second cache that live-polling had just filled with the
    /// pre-final slate. One attempt, usually against stale data — the hero card
    /// then showed the last live inning until relaunch.
    private func finalize(_ ended: Set<Int>, bdlTeamId: Int) {
        finalizeTask?.cancel()
        finalizeTask = Task { @MainActor [weak self] in
            for delay in finalizeDelays {
                if delay > 0 {
                    try? await Task.sleep(nanoseconds: delay * 1_000_000_000)
                }
                guard !Task.isCancelled, let self else { return }
                await self.load(bdlTeamId: bdlTeamId, bypassCache: true)
                guard !Task.isCancelled else { return }
                let stillLive = Set(self.recentAndUpcoming
                    .filter { $0.phase == .live }.map(\.gamePk))
                if ended.isDisjoint(with: stillLive) { return }   // all resolved
            }
        }
    }

    // MARK: - Standings projection (duplicated from ScoresViewModel)

    private static func recordsByBDLTeamId(
        _ standings: [BDLStandingsEntry],
    ) -> [Int: TeamRecord] {
        var dict: [Int: TeamRecord] = [:]
        for s in standings {
            dict[s.team.id] = TeamRecord(wins: s.wins, losses: s.losses, pct: nil)
        }
        return dict
    }

    /// Division rank per BDL team id.
    ///
    /// ⚠️ `adjustments` MATTERS AND IS EASY TO MISS. This rank is not read from
    /// a field — it is derived by sorting each division and taking the
    /// position, so it is only as correct as the records it sorts on. Sorting
    /// BDL's raw wins/losses while the card beside it shows a record with
    /// today's finals folded in puts the two out of step: the hero card can
    /// read "79-54, 2nd in AL East" while 79-54 is the best record in the
    /// division. Standings has the same bug in a different shape — a STORED
    /// rank contradicting an adjusted row — and both are the two-sources
    /// pattern this app keeps meeting.
    private static func standingsByBDLTeamId(
        _ standings: [BDLStandingsEntry],
        adjustments: [Int: (wDelta: Int, lDelta: Int)] = [:],
    ) -> [Int: TeamStandingInfo] {
        var buckets: [String: [BDLStandingsEntry]] = [:]
        for s in standings {
            guard let lg  = leagueCode(s.team.league),
                  let div = divisionCode(s.team.division) else { continue }
            buckets["\(lg) \(div)", default: []].append(s)
        }
        var out: [Int: TeamStandingInfo] = [:]
        for (divisionLabel, entries) in buckets {
            // Sort on the ADJUSTED record, falling back to the raw one for
            // any club without a delta — which is most of them on any given
            // evening.
            func adjusted(_ e: BDLStandingsEntry) -> (w: Int, l: Int) {
                let d = adjustments[e.team.id]
                return (e.wins + (d?.wDelta ?? 0), e.losses + (d?.lDelta ?? 0))
            }
            let sorted = entries.sorted {
                let a = adjusted($0), b = adjusted($1)
                if a.w != b.w { return a.w > b.w }
                return a.l < b.l
            }
            for (i, e) in sorted.enumerated() {
                out[e.team.id] = TeamStandingInfo(
                    rank: i + 1, divisionLabel: divisionLabel,
                )
            }
        }
        return out
    }

    private static func leagueCode(_ s: String?) -> String? {
        switch s {
        case "American": return "AL"
        case "National": return "NL"
        default:         return nil
        }
    }

    private static func divisionCode(_ s: String?) -> String? {
        switch s {
        case "East", "Central", "West": return s
        default: return nil
        }
    }

    // MARK: - Team Leaders

    /// Stats surfaced on the Home tab's compact leader card. Order
    /// drives the on-screen section order. Only four per role —
    /// the See-All Stats sheet (`TeamLeadersSheet.battingStats`/
    /// `pitchingStats`) carries the longer list for users who want
    /// the deeper breakdown.
    private static let battingLeaderStats:  [String] = ["WAR", "AVG", "HR", "OPS"]
    private static let pitchingLeaderStats: [String] = ["WAR", "ERA", "SO", "WHIP"]

    /// Fetch the top-3 rows for each of the four batting + four
    /// pitching stats, scoped to the favorite team. Each call is a
    /// single `/leaderboards?team=<Lahman>&limit=3` hit; fans out
    /// in parallel via task group and preserves input order so the
    /// compact card lays the sections out under their declared
    /// header order.
    func loadTeamLeaders(bdlTeamId: Int) async {
        guard let lahmanCode = bdlToLahmanTeamId[bdlTeamId] else { return }
        let year = CurrentSeason.year
        isLoadingLeaders = true
        async let batting  = Self.fetchLeaderGroups(
            stats: Self.battingLeaderStats, year: year,
            playerType: "batter", team: lahmanCode, api: api,
        )
        async let pitching = Self.fetchLeaderGroups(
            stats: Self.pitchingLeaderStats, year: year,
            playerType: "pitcher", team: lahmanCode, api: api,
        )
        let (b, p) = await (batting, pitching)
        guard isShowing(bdlTeamId) else { return }
        // A failed refresh keeps the leaders already on screen.
        teamLeaders = TeamLeaders(batting: b ?? teamLeaders?.batting, pitching: p ?? teamLeaders?.pitching)
        isLoadingLeaders = false
    }

    /// Both feeds at once. Until they answer, Home holds the card's place.
    func loadAllNews(bdlTeamId: Int) async {
        async let team: Void = loadNews(bdlTeamId: bdlTeamId)
        async let league: Void = loadLeagueNews()
        _ = await (team, league)
        if isShowing(bdlTeamId) { newsAnswered = true }
    }

    /// "Try Again" on the card: everything on the page that has nothing to show.
    func retry(bdlTeamId: Int) async {
        retries += 1
        async let games: Void = load(bdlTeamId: bdlTeamId, quiet: true)
        async let headlines: Void = retryNews(bdlTeamId)
        async let leaders: Void = retryLeaders(bdlTeamId)
        async let sheets: Void = retrySheets(bdlTeamId)
        _ = await (games, headlines, leaders, sheets)
    }

    private func retryNews(_ id: Int) async {
        if newsFailed { await loadAllNews(bdlTeamId: id) }
    }

    private func retryLeaders(_ id: Int) async {
        if teamLeaders?.batting == nil || teamLeaders?.pitching == nil { await loadTeamLeaders(bdlTeamId: id) }
    }

    private func retrySheets(_ id: Int) async {
        if historyPhase == .failed { await loadTeamHistory(bdlTeamId: id) }
        if rosterPhase == .failed {
            await loadInjuries(bdlTeamId: id)
            await loadRoster(bdlTeamId: id)
        }
    }

    /// Fetch the favorite team's latest news. An empty answer leaves `news` empty
    /// and the Home section hidden; a failed one says so (`newsFailed`).
    func loadNews(bdlTeamId: Int) async {
        guard let lahmanCode = bdlToLahmanTeamId[bdlTeamId] else {
            news = []
            return
        }
        isLoadingNews = true
        // The card is a top-headlines teaser; the full set is behind "See All"
        // (TeamNewsListView, limit 25).
        let articles = try? await api.getNews(team: lahmanCode, limit: 10)
        guard isShowing(bdlTeamId) else { return }
        // A failed refresh keeps the headlines already on screen.
        if let articles { news = articles }
        newsFailed = articles == nil && news.isEmpty
        isLoadingNews = false
    }

    /// Fetch the league-wide news teaser (team omitted). Fail-silent like
    /// `loadNews`. The league feed is heavily syndicated — a single wire
    /// story is stored once per team, so the newest ~25 can be 20+ copies of
    /// one article. Pull the endpoint max (50) so dedup leaves enough DISTINCT
    /// stories.
    func loadLeagueNews() async {
        let raw = (try? await api.getNews(team: nil, limit: 50)) ?? []
        leagueNews = Array(NewsArticle.deduplicated(raw).prefix(10))
    }

    /// nil when no stat has rows and at least one request failed.
    nonisolated private static func fetchLeaderGroups(
        stats: [String], year: Int, playerType: String,
        team: String, api: APIClient,
    ) async -> [StatLeaderGroup]? {
        await withTaskGroup(of: (Int, [LeaderCard]?).self) { group in
            for (i, stat) in stats.enumerated() {
                let capturedStat = stat
                let capturedIdx  = i
                group.addTask {
                    let cards = try? await fetchTop3(
                        stat:       capturedStat,
                        year:       year,
                        playerType: playerType,
                        team:       team,
                        api:        api,
                    )
                    return (capturedIdx, cards)
                }
            }
            var pairs: [(Int, StatLeaderGroup)] = []
            var failed = false
            for await (i, cards) in group {
                guard let cards else { failed = true; continue }
                pairs.append((i, StatLeaderGroup(stat: stats[i], cards: cards)))
            }
            // Not one name anywhere: "No leaders yet", or a failure if any stat didn't answer.
            if pairs.allSatisfy({ $0.1.cards.isEmpty }) { return failed ? nil : [] }
            return pairs.sorted { $0.0 < $1.0 }.map { $0.1 }
        }
    }

    nonisolated private static func fetchTop3(
        stat: String, year: Int, playerType: String,
        team: String, api: APIClient,
    ) async throws -> [LeaderCard] {
        // No ERA IP-floor walk in the top-3 path: surfacing three
        // candidates with their actual values lets the user spot
        // tiny-sample outliers themselves. The backend's pro-rated
        // qualifier still applies; this is just a different shape.
        let candidates = try await api.getLeaderboard(
            stat: stat, year: year, playerType: playerType,
            team: team, limit: 3,
        )?.leaders ?? []
        return candidates.map {
            LeaderCard(stat: stat, value: $0.value, player: $0.player)
        }
    }

    /// Fetch the top-10 leaderboard rows for a single stat, scoped to
    /// `bdlTeamId` — the page's team, which on Home is the favourite (same
    /// Lahman code resolution the hero-card team-leaders fetch uses). Used
    /// by the See-All sheet — returns an empty list when the Lahman code
    /// can't be resolved or the backend ships no qualifying rows, and nil when
    /// the request failed. It read
    /// the favourite itself until every team had a page. ERA does NOT get the special IP-floor walk
    /// the top-1 card path uses; a 10-row list surfaces the leaders
    /// at a glance and the user can judge minimums in-context.
    func loadTeamLeaderboard(
        bdlTeamId: Int, stat: String, playerType: String, mode: String = "season",
        year: Int? = nil, yearFrom: Int? = nil, yearTo: Int? = nil,
    ) async -> [LeaderCard]? {
        guard let lahmanCode = bdlToLahmanTeamId[bdlTeamId] else {
            return []
        }
        // `year` only matters in season mode (a specific season's team
        // leaders). All-time / career aggregate across seasons, so the
        // backend ignores `year` there; the optional `yearFrom`/`yearTo`
        // window those modes instead (nil = full franchise history).
        let resolvedYear: Int? = mode == "season"
            ? (year ?? CurrentSeason.year)
            : nil
        let answer = await answered { try await self.api.getLeaderboard(
            stat: stat, year: resolvedYear,
            playerType: playerType,
            mode: mode,
            team: lahmanCode,
            yearFrom: yearFrom, yearTo: yearTo,
            limit: 10,
        )?.leaders ?? [] }
        return answer?.map {
            LeaderCard(stat: stat, value: $0.value, player: $0.player, year: $0.year)
        }
    }

    // MARK: - Team history

    /// Fetch the favorite franchise's full season history + every
    /// postseason series in parallel, then surface them on
    /// `teamHistory` / `teamPostseason`. Both endpoints key on the
    /// Lahman teamID (resolved from `bdlTeamId` via the existing
    /// map). The history list is reversed at the API client side
    /// (year asc) so we sort year desc here, and pre-1900 rows are
    /// filtered out — those Old NL / AA / NA rows are noise for a
    /// modern Home-tab card.
    func loadTeamHistory(bdlTeamId: Int) async {
        guard let lahmanCode = bdlToLahmanTeamId[bdlTeamId] else {
            historyPhase = .loaded
            awardsPhase = .loaded
            return
        }
        if historyPhase == .failed { historyPhase = .pending }
        // nil only when the request failed; a 404 is a loaded "none".
        async let historyTask    = answered { try await self.api.getTeamHistory(teamId: lahmanCode)?.history ?? [] }
        async let postseasonTask = (try? await api.getTeamPostseason(teamId: lahmanCode)) ?? nil
        // Awards load alongside history — same Lahman code, same
        // trigger, fetched concurrently with the two above.
        async let awardsTask: Void = loadTeamAwards(teamId: lahmanCode)
        let (historyResp, postResp, _) = await (historyTask, postseasonTask, awardsTask)
        guard isShowing(bdlTeamId) else { return }

        if let historyResp {
            teamHistory = historyResp
                .filter { ($0.year ?? 0) >= 1900 }
                .sorted { ($0.year ?? 0) > ($1.year ?? 0) }
            historyPhase = .loaded
        } else if historyPhase != .loaded {
            historyPhase = .failed
        }
        if let postResp { teamPostseason = postResp.postseason ?? [] }
    }

    /// Fetch the franchise's major-award winners (grouped by award
    /// type, year-desc within each group) and surface them on
    /// `teamAwards`. `teamId` is the Lahman code (e.g. "LAN"). A 404 leaves
    /// the list empty; a failed request says so (`awardsPhase`).
    func loadTeamAwards(teamId: String) async {
        if awardsPhase == .failed { awardsPhase = .pending }
        let awards = await answered { try await self.api.getTeamAwards(teamId: teamId)?.awards ?? [] }
        // Keyed by Lahman code; dropped if the page has moved to another team meanwhile.
        if let shown = shownTeamId, bdlToLahmanTeamId[shown] != teamId { return }
        if let awards {
            teamAwards = awards
            awardsPhase = .loaded
        } else if awardsPhase != .loaded {
            awardsPhase = .failed
        }
    }

    /// The answer, or nil when the request failed.
    private func answered<T>(_ fetch: () async throws -> T) async -> T? {
        do { return try await fetch() } catch { return nil }
    }

    // MARK: - Injuries

    /// The team's injury list from `/teams/{id}/roster`, each player already
    /// resolved to our id, sorted by severity. Severity order is least-severe
    /// first: Day-To-Day → 10-Day IL → 15-Day IL → 60-Day IL. The list reads
    /// bottom-up — heaviest IL stints sit at the bottom of the sheet's scroll.
    func loadInjuries(bdlTeamId: Int) async {
        isLoadingInjuries = true
        let (players, resolved) = Self.injuries(await teamRoster(bdlTeamId)?.injuries ?? [])
        guard isShowing(bdlTeamId) else { return }
        self.injuredPlayers = players
        self.injuredPlayersResolved = resolved
        self.isLoadingInjuries = false
    }

    /// The injury list, least severe first, and our player for each id the
    /// server resolved — a player it couldn't map has no entry, and the UI
    /// renders his row without a tap target.
    nonisolated static func injuries(_ entries: [TeamInjuryEntry])
        -> ([InjuredPlayer], [Int: PlayerSearchResult]) {
        let players = entries.compactMap { e -> InjuredPlayer? in
            guard let id = e.bdl_id else { return nil }
            return InjuredPlayer(bdl_id: id, name: e.name ?? e.player?.name ?? "",
                                 position: e.position, status: e.status ?? "Day-To-Day")
        }
        var resolved: [Int: PlayerSearchResult] = [:]
        for e in entries {
            if let id = e.bdl_id, let player = e.player { resolved[id] = player }
        }
        return (players.sorted { severityRank($0.status) < severityRank($1.status) }, resolved)
    }

    /// `/teams/{id}/roster` serves both the roster and the injury list, and
    /// Home loads the two one after the other, so the response is kept for a
    /// minute rather than fetched twice.
    private var rosterCache: (teamId: Int, at: Date, response: TeamRosterResponse)?

    private func teamRoster(_ bdlTeamId: Int) async -> TeamRosterResponse? {
        if let c = rosterCache, c.teamId == bdlTeamId, Date().timeIntervalSince(c.at) < 60 {
            return c.response
        }
        guard let response = try? await api.getTeamRoster(bdlTeamId: bdlTeamId) else { return nil }
        rosterCache = (bdlTeamId, Date(), response)
        return response
    }

    /// Sort key — lower number = less severe so the list reads
    /// least → most severe (Day-To-Day at top, 60-Day-IL at
    /// bottom). Anything unrecognized gets the trailing bucket so
    /// it falls to the end rather than crashing the sort with a
    /// fatal default. Match keys are BDL's hyphenated wire format
    /// ("60-Day-IL", etc.).
    nonisolated private static func severityRank(_ status: String) -> Int {
        switch status {
        case "Day-To-Day": return 1
        case "10-Day-IL":  return 2
        case "15-Day-IL":  return 3
        case "60-Day-IL":  return 4
        default:           return 5
        }
    }

    // MARK: - Roster

    /// The team's active roster from `/teams/{id}/roster`: each player
    /// resolved to our id, with his line for this team (or his whole season,
    /// labelled, where that can't be trusted). Players whose balldontlie id
    /// doesn't map still appear, with an empty stat line — the UI shows them
    /// as "—" rather than dropping them.
    func loadRoster(bdlTeamId: Int) async {
        if rosterPhase == .failed { rosterPhase = .pending }
        let response = await teamRoster(bdlTeamId)
        guard isShowing(bdlTeamId) else { return }
        // A failed refresh keeps the roster already on screen.
        if let response {
            roster = Self.rosterPlayers(response.players ?? [])
            rosterPhase = .loaded
        } else if rosterPhase != .loaded {
            rosterPhase = .failed
        }
    }

    nonisolated static func rosterPlayers(_ entries: [TeamRosterEntry]) -> [RosterPlayer] {
        entries.map { e in
            RosterPlayer(
                player_id:    e.player?.player_id ?? 0,
                name:         e.player?.name ?? e.name ?? "",
                bdl_id:       e.bdl_id,
                position:     e.position ?? "",
                jersey:       e.jersey,
                resolved:     e.player,
                currentStats: e.stats.map {
                    PlayerStatLine(avg: $0.avg, hr: $0.hr, rbi: $0.rbi, ops: $0.ops,
                                   era: $0.era, w: $0.w, so: $0.so, whip: $0.whip,
                                   g: $0.g, war: $0.war)
                },
                scope:        e.scope,
            )
        }
    }

    // MARK: - Favorite Players

    /// Hydrate every id in `ids` in parallel. Each pid spawns two
    /// fetches — bio + current-side stats — so the strip can render
    /// name/team/position alongside a per-side stat summary. Order
    /// is preserved via index pairs; missing pids (404 / network)
    /// are silently dropped so one stale id doesn't blank the strip.
    func loadFavoritePlayers(ids: [Int]) async {
        guard !ids.isEmpty else {
            favoritePlayers = []
            return
        }
        isLoadingFavorites = true
        let displays = await withTaskGroup(
            of: (Int, FavoritePlayerDisplay?).self,
        ) { group in
            for (i, id) in ids.enumerated() {
                group.addTask { [api] in
                    guard let player = (try? await api.getPlayerByMlbId(id)) ?? nil
                    else { return (i, nil) }
                    let isPitcher = Self.deriveIsPitcher(player: player)
                    let stats = await Self.buildStats(
                        player: player, isPitcher: isPitcher, api: api,
                    )
                    return (i, FavoritePlayerDisplay(
                        player:    player,
                        isPitcher: isPitcher,
                        stats:     stats,
                    ))
                }
            }
            var pairs: [(Int, FavoritePlayerDisplay)] = []
            for await (i, d) in group {
                if let d { pairs.append((i, d)) }
            }
            return pairs.sorted { $0.0 < $1.0 }.map { $0.1 }
        }
        favoritePlayers = displays
        isLoadingFavorites = false
    }

    /// Two-way players (Ohtani) — we route them through the pitcher
    /// summary line. Most "two-way" entries are starters whose bio
    /// position field is "P" anyway; for the edge case where the
    /// bio explicitly carries `is_pitcher = true`, that flag wins.
    nonisolated private static func deriveIsPitcher(player: PlayerSearchResult) -> Bool {
        if let explicit = player.is_pitcher { return explicit }
        switch (player.position ?? "").uppercased() {
        case "P", "SP", "RP": return true
        default: return false
        }
    }

    nonisolated private static func buildStats(
        player: PlayerSearchResult, isPitcher: Bool, api: APIClient,
    ) async -> [FavoritePlayerDisplay.Stat] {
        if isPitcher {
            let stats = (try? await api.getPitcherCurrentStats(
                playerId: player.player_id,
            )) ?? nil
            let s = stats?.standard
            return favoriteStats([("ERA", s?.ERA), ("W", s?.W.map(Double.init)), ("SO", s?.SO.map(Double.init))])
        } else {
            let stats = (try? await api.getPlayerCurrentStats(
                playerId: player.player_id,
            )) ?? nil
            let s = stats?.standard
            return favoriteStats([("AVG", s?.BA), ("HR", s?.HR.map(Double.init)), ("RBI", s?.RBI.map(Double.init))])
        }
    }

    /// Formatted the way every other stat in the app is: ".275", not "0.275".
    nonisolated static func favoriteStats(_ raw: [(String, Double?)]) -> [FavoritePlayerDisplay.Stat] {
        raw.map { .init(label: $0.0, value: formatLeaderValue($0.1, stat: $0.0)) }
    }
}

// MARK: - Display types

struct LeaderCard: Identifiable, Hashable {
    let stat: String          // "AVG" / "HR" / "ERA" / "WHIP" / …
    let value: Double?
    let player: PlayerSearchResult
    /// Season the value occurred in. Set for season / all-time entries,
    /// nil for career aggregates. Used by the All-Time team-leaders rows
    /// to show e.g. "1961" under the name.
    var year: Int? = nil
    var id: String { "\(stat)-\(player.player_id)-\(year ?? 0)" }
}

/// Three leaders for a single stat. Used by the compact home-card
/// section so each stat's section can render its own ordered rows.
struct StatLeaderGroup: Identifiable, Hashable {
    let stat: String
    /// Up to three cards in rank order. May be empty if the backend
    /// returned no qualifying rows for this stat (cold-start, low
    /// PA / IP threshold, etc.).
    let cards: [LeaderCard]
    var id: String { stat }

    /// What an empty stat says. A club can finish a season with nobody at the
    /// innings or plate appearances a rate asks for: the 2026 Rockies' ERA and WHIP.
    var emptyNote: String {
        switch stat {
        case "ERA", "WHIP": return "No qualifying pitchers"
        case "AVG", "OPS":  return "No qualifying hitters"
        default:            return "No leaders yet"
        }
    }
}

struct TeamLeaders: Hashable {
    /// nil when there is nothing to show because a request failed.
    let batting:  [StatLeaderGroup]?
    let pitching: [StatLeaderGroup]?
}

struct FavoritePlayerDisplay: Identifiable, Hashable {
    let player: PlayerSearchResult
    let isPitcher: Bool
    /// AVG / HR / RBI for a hitter, ERA / W / SO for a pitcher, formatted.
    let stats: [Stat]

    struct Stat: Hashable {
        let label: String
        let value: String
    }
    var id: Int { player.player_id }
}

/// Current-season stat snapshot for a roster player. Only one side
/// (batter or pitcher) is populated for each entry — the empty side
/// stays nil. The UI picks the right side off `position`.
struct PlayerStatLine: Hashable {
    // Batters
    let avg: Double?
    let hr:  Int?
    let rbi: Int?
    let ops: Double?
    // Pitchers
    let era:  Double?
    let w:    Int?
    let so:   Int?
    let whip: Double?
    /// Games (appearances). Populated for pitchers — used by the
    /// roster sheet to sort relievers by usage. nil for batters.
    let g:    Int?
    /// bref WAR — populated for both sides from the `advanced` block
    /// on the current-stats response. Surfaced as the leading column
    /// on the Roster sheet's tables.
    let war: Double?
}

/// One row in the roster strip / sheet. Keeps both the BDL id (for
/// the source row) and the resolved MLBAM id (for navigation into
/// the existing profile view). `currentStats` is nil until the
/// hydrate task completes; the UI renders "—" placeholders while
/// it's missing.
struct RosterPlayer: Identifiable, Hashable {
    /// Resolved MLBAM id. 0 means the BDL → MLBAM resolution didn't
    /// succeed — UI should disable the tap-into-profile gesture for
    /// these rows.
    let player_id: Int
    let name: String
    let bdl_id: Int
    /// Raw BDL position string ("SP" / "RP" / "P" / "1B" / "OF" /
    /// "DH" / etc.). Pass through `RosterPositionGroup.from(_:)` to
    /// bucket for the segmented picker.
    let position: String
    /// Uniform number from BDL (`BDLPlayer.jersey`); nil/blank when BDL
    /// doesn't carry one. Rendered as the leading anchor on each row.
    let jersey: String?
    /// Our `PlayerSearchResult` for him, from the server —
    /// needed to push the profile destination on tap (the existing
    /// nav route takes a `PlayerSearchResult`). nil when resolution
    /// failed.
    let resolved: PlayerSearchResult?
    let currentStats: PlayerStatLine?
    /// "team": `currentStats` is his line for this team. "all_teams": his
    /// whole season, because his line for this team couldn't be trusted (his
    /// stints don't add up to his season). The server decides; see
    /// `team_page.roster_stats`.
    var scope: String? = nil
    var id: Int { bdl_id }

    var isAllTeams: Bool { scope == "all_teams" }
}

/// Canonical short form of a position string, whichever way BDL spelled it.
///
/// ⚠️ ONE TABLE, and it needs to stay one. BDL ships BOTH vocabularies —
/// measured 2026-09-07 over 1200 players, 24 distinct strings of which twelve
/// are spelled out, covering about forty per cent of them. Active rosters are
/// almost entirely abbreviated (1 of 940), which is why a single reliever was
/// the only visible symptom.
///
/// This lived as `InjuryReportSheet.abbreviatePosition` and two screens used
/// it; the Roster sheet did not, which is how "Relief Pitcher" reached a
/// reader's eyes in a column of RP and SP, and how `RosterPositionGroup.from`
/// came to need a second copy of the same knowledge. Moved here so display
/// and bucketing read the same table.
enum PositionAbbreviation {
    /// The short form, or the input unchanged when we don't recognise it —
    /// an unfamiliar value still renders legibly, and `RosterPositionGroup`
    /// surfaces it as `.other` rather than filing it somewhere plausible.
    /// Empty string for nil.
    static func canonical(_ pos: String?) -> String {
        guard let pos else { return "" }
        switch pos.lowercased() {
        case "starting pitcher", "starter":      return "SP"
        case "relief pitcher", "reliever":       return "RP"
        case "closing pitcher", "closer":        return "CL"
        case "pitcher":                          return "P"
        case "catcher":                          return "C"
        case "first base", "first baseman":      return "1B"
        case "second base", "second baseman":    return "2B"
        case "third base", "third baseman":      return "3B"
        case "shortstop":                        return "SS"
        case "infielder":                        return "IF"
        case "left field", "left fielder":       return "LF"
        case "center field", "center fielder":   return "CF"
        case "right field", "right fielder":     return "RF"
        case "outfield", "outfielder":           return "OF"
        case "designated hitter":                return "DH"
        default:                                 return pos
        }
    }
}

/// Coarse-grained position bucket used by the Roster sheet's
/// segmented picker and to group the compact home-tab strip.
enum RosterPositionGroup: String, CaseIterable, Hashable {
    case sp = "SP"   // Starting pitchers
    case rp = "RP"   // Relief pitchers
    case c  = "C"    // Catchers
    case infield  = "IF"   // 1B / 2B / 3B / SS
    case outfield = "OF"   // LF / CF / RF / OF
    case dh = "DH"   // Designated hitter
    /// A position string we don't recognise. Its own bucket so it is SEEN.
    case other = "??"

    var displayName: String {
        switch self {
        case .sp: return "SP"
        case .rp: return "RP"
        case .c:  return "C"
        case .infield:  return "IF"
        case .outfield: return "OF"
        case .dh: return "DH"
        case .other: return "?"
        }
    }

    /// Map a raw BDL position string to its bucket, or nil when the string
    /// isn't one we know.
    ///
    /// ⚠️ RETURNS AN OPTIONAL ON PURPOSE. This used to end
    /// `default: return .infield`, which guaranteed a plausible-looking wrong
    /// answer: Seth Halvorsen, a reliever, sat among the Dodgers' HITTERS for
    /// weeks because BDL called him "Relief Pitcher" and the default filed
    /// anything unrecognised with the infielders. A nil forces the caller to
    /// decide, and the Roster sheet's `.other` section makes the next one
    /// visible on the day it arrives instead of hiding it in a plausible spot.
    ///
    /// ⚠️ BDL SHIPS BOTH VOCABULARIES, and this is not a rare edge. Measured
    /// 2026-09-07 over 1200 players: 24 distinct position strings, of which
    /// twelve are spelled out, covering 493 players — about FORTY PER CENT.
    /// Active rosters happen to be almost entirely abbreviated (1 of 940),
    /// which is the only reason a single reliever was the visible symptom.
    static func from(_ raw: String) -> RosterPositionGroup? {
        // Both vocabularies collapse to one here, so this switch only has to
        // know the short forms. See `PositionAbbreviation`.
        switch PositionAbbreviation.canonical(raw).uppercased() {
        case "SP":                                 return .sp
        // "P" without an SP/RP qualifier: most roster pitchers carrying it
        // are relievers on a modern staff.
        case "RP", "CL", "P":                      return .rp
        case "C":                                  return .c
        case "1B", "2B", "3B", "SS", "IF":         return .infield
        case "LF", "CF", "RF", "OF":               return .outfield
        case "DH":                                 return .dh
        default:                                   return nil
        }
    }
}
