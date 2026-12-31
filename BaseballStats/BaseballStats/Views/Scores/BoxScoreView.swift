//
//  BoxScoreView.swift
//  BaseballStats
//
//  Detail view pushed from a Scores tab game card. Surfaces the
//  game header (logos + score + status), inning-by-inning
//  linescore, and per-team batting + pitching lineups.
//
//  Player rows are tappable: the row's MLB id maps to our DB via
//  `APIClient.getPlayerByMlbId`, then we push the existing
//  `PlayerProfileView`. Lookups that miss (player not in our DB)
//  show a brief inline error and stay on this screen.
//

import Combine
import SwiftUI

@MainActor
final class BoxScoreViewModel: ObservableObject {
    /// Mutable so the end-transition can replace it with a coherent `.final`
    /// game (see `beginFinalize`). Every display path reads `game` as its
    /// not-live fallback, so swapping in a final game — together with clearing
    /// `live` — flips the whole view to final at once (single source, no
    /// per-path suppression).
    @Published private(set) var game: Game

    @Published var boxScore: BoxScoreResponse?
    /// Cumulative W-L-SV through this game's date for each decision
    /// pitcher, keyed by MLBAM id (per the contextual record endpoint).
    /// Populated by `loadPitcherRecords` after the box score lands.
    @Published var pitcherRecords: [Int: PitcherRecord] = [:]
    /// Same records, keyed by BDL player id — convenience for the
    /// view layer, which only has `BoxPlayer.person.id` (BDL) on hand
    /// and would otherwise need to walk the bdl→mlbam mapping per
    /// render.
    @Published var pitcherRecordsByBDL: [Int: PitcherRecord] = [:]
    /// BDL ids already asked about, so a live game only resolves pitchers who
    /// have NEWLY earned a decision rather than re-fetching the whole set each
    /// snapshot. Holds ids whose lookup failed too — a miss is not worth
    /// retrying every 15 seconds for the life of a game. Sister to
    /// `batterStatsRequested`.
    private var pitcherRecordsRequested: Set<Int> = []
    /// Point-in-time HR / 2B / 3B totals for every batter with a
    /// notable hit in this game, keyed by BDL player id. Mirrors
    /// the pitcher-record dict; populated by `loadBatterStatsAtDate`
    /// after the box score lands and the notable batters can be
    /// identified.
    @Published var batterStatsAtDate: [Int: BatterStatsAtDate] = [:]
    /// BDL ids already asked about, so a live game only resolves batters who
    /// have NEWLY become notable rather than re-fetching the whole set each
    /// snapshot. Holds ids whose lookup failed too — a miss is not worth
    /// retrying every 15 seconds for the life of a game.
    private var batterStatsRequested: Set<Int> = []
    /// Live situation snapshot. For LIVE games `applyLiveDetail` sets this from
    /// the shared `LiveGameStore`'s `LiveGameDetail` (Phase 2, step 5); for
    /// final / pre-game it stays nil and the view falls back to `game`.
    @Published var live: LiveFeedResponse?
    /// Full play stream. Used by the `playsSection` to render the "Scoring" and
    /// "All" modes. For LIVE games `applyLiveDetail` writes it from the store's
    /// snapshot; for final games `loadPlays` does a one-shot fetch.
    @Published var plays: [BDLPlay] = []
    /// Plate appearances for this game, kept so the plays list can
    /// join batted-ball metrics onto its at-bats. The box score's own
    /// substitute placement consumes them inline; this holds the same
    /// slice rather than fetching it a second time.
    @Published var plateAppearances: [BDLPlateAppearance] = []
    /// The server's live Game Leaders board (top 3 per category), from the
    /// snapshot. Read only while the game is live; the final builds its own.
    @Published var liveLeaders: LiveGameLeaders?
    /// Each team's Team Stats (AVG, xBA, XBH and the rest), from the backend: the
    /// live snapshot while the game is on, `/games/{id}/team-contact` once it's
    /// final. nil for a historical (Retrosheet-boxed) game before 2015 and on
    /// any failure — the block then simply isn't drawn.
    @Published var teamContact: TeamContact?
    /// A Retrosheet-boxed game's balldontlie player rows, kept only to name the
    /// players its plate-appearance feed mentions (the Game Leaders card). The
    /// box score itself is ours, keyed by MLBAM ids, so it can't. Empty for
    /// every game balldontlie boxes.
    @Published var providerStats: [BDLPlayerStat] = []
    /// Set only for a historical game — how its batters are sorted. The view
    /// shows it rather than letting a reader read a lineup into the order.
    @Published var batterOrdering: String?
    @Published var isLoading = false
    @Published var error: String?

    private let bdl: BallDontLieClient
    private let api: APIClient

    init(game: Game, bdl: BallDontLieClient = .shared, api: APIClient = .shared) {
        self.game = game
        self.bdl  = bdl
        self.api  = api
    }

    // MARK: - Display source (live payload when live, frozen `game` otherwise)
    //
    // One place decides where the header + linescore read from — matching the
    // backend's "single source per field" principle. While the game is LIVE and
    // a polled snapshot is present, the banner score / inning label / linescore
    // come from `live` (the SAME object, refreshed every poll, that the
    // situation card and plays list already use), so all four surfaces agree.
    // For FINAL / PRE-GAME there is no `live`, so they fall back to the initial
    // `game` object (which the live poll never updates).

    /// Live linescore from the applied store snapshot — non-nil ONLY once a
    /// live snapshot has been applied (via `applyLiveDetail`). Keys off the
    /// SNAPSHOT, not the frozen `game.phase`, so a game opened pre-game that
    /// goes live switches to live values; for final / pre-game `live` stays nil
    /// and callers fall back to `game`.
    private var liveLinescore: LiveLinescore? {
        live?.liveData.linescore
    }

    /// Banner score: play-derived from the live snapshot when live, else the
    /// frozen game score (finished / scheduled games).
    var displayAwayScore: Int? { liveLinescore?.teams?.away?.runs ?? game.teams.away.score }
    var displayHomeScore: Int? { liveLinescore?.teams?.home?.runs ?? game.teams.home.score }

    /// Banner inning/status ordinal ("Bot 6th"): fresh from the live snapshot
    /// when live, else the frozen game's.
    var displayInningOrdinal: String? {
        liveLinescore?.currentInningOrdinal ?? game.linescore?.currentInningOrdinal
    }

    /// Linescore card source: rebuilt from the live snapshot when live (grid +
    /// R/H/E + inning state), else the frozen game linescore. Same `Inning` /
    /// `LinescoreTeamsTotals` types either way, so the view renders unchanged.
    var displayLinescore: Linescore? {
        guard let ll = liveLinescore else { return game.linescore }
        return Linescore(
            currentInning:        ll.currentInning,
            currentInningOrdinal: ll.currentInningOrdinal,
            inningState:          ll.inningState,
            innings:              ll.innings,
            teams:                ll.teams,
            scheduledInnings:     ll.scheduledInnings,
            isTopInning:          ll.isTopInning,
            balls:                ll.balls,
            strikes:              ll.strikes,
            outs:                 ll.outs,
        )
    }

    /// - Parameter liveExpected: whether the live store will stream this game. A game whose
    ///   schedule still says live but which the (fresh) live list doesn't hold gets no stream —
    ///   waiting for one left the box score on an endless spinner — so it loads like a final.
    func load(liveExpected: Bool = true) async {
        isLoading = true
        error = nil
        // LIVE games: `LiveGameStore` owns the /live/games/{id} detail now
        // (Phase 2, step 5). The view subscribes and feeds `applyLiveDetail`,
        // which populates boxScore / live / plays (and, once, the derived stats)
        // and clears `isLoading`. So there's nothing to fetch here for a live
        // game — leaving `isLoading` true until the first snapshot lands.
        guard !(game.phase == .live && liveExpected) else { return }

        // RETROSHEET BOX SCORE — every season through 2025, not merely the
        // pre-2000 ones. Both point-in-time helpers resolve through BDL player
        // ids and are skipped: the response already carries the decision flags
        // and the pre-game season line, so `pitcherDecisionTag` falls through
        // to its `seasonStats` branch and reads what those calls would have
        // fetched.
        //
        // PLAYS ARE NOT SKIPPED WITH THEM. They are BDL's, they reach back to
        // 2002, and they are addressed by `bdlGameId` — attached at slate load
        // — rather than by `gamePk`. So a 2005 game is boxed from our tables
        // and still gets its play-by-play; only a game before 2002, or one the
        // slate could not match, goes without.
        if game.usesRetrosheetBoxScore {
            async let contactTask: Void = loadTrackedContact()
            await loadHistoricalBoxScore()
            if game.hasPlays { await loadPlays() }
            await contactTask
            isLoading = false
            return
        }

        // Final / preview: stats + plays are independent fetches — run them in
        // parallel so the box score + plays section land together.
        async let boxTask   = loadBoxScore()
        async let playsTask = loadPlays()
        _ = await boxTask
        _ = await playsTask
        // Pitcher records + batter point-in-time totals both depend on the box
        // score (need decisions / notable hits) and are independent of each
        // other, so fan them out in parallel.
        async let pitcherRecordsTask = loadPitcherRecords(force: true)
        async let batterStatsTask    = loadBatterStatsAtDate()
        _ = await pitcherRecordsTask
        _ = await batterStatsTask
        isLoading = false
    }

    /// Apply a live snapshot from `LiveGameStore` (Phase 2, step 5). Populates
    /// boxScore / live / plays from ONE consistent `LiveGameDetail` — the same
    /// source the situation card and plays list read — so every box-score
    /// element stays mutually consistent (the score-vs-plays skew fix). On the
    /// FIRST snapshot it also kicks the derived point-in-time stats once,
    /// mirroring the old flow (which loaded them once after the initial live
    /// fetch and did NOT refresh them each poll tick).
    func applyLiveDetail(_ detail: LiveGameDetail) {
        plays     = detail.playsAsBDL
        // Batted-ball metrics for a game in progress. The finals path
        // fetches `/plate_appearances` itself; live, `load()` returns
        // early and never does, so these arrive on the snapshot instead
        // — in the same shape, so everything downstream is unchanged.
        plateAppearances = detail.contactPlateAppearances
        teamContact = detail.teamContact
        liveLeaders = detail.gameLeaders
        live      = detail.toLiveFeedResponse()
        boxScore  = detail.toBoxScoreResponse()
        error     = nil
        isLoading = false
        // Pitcher records on EVERY snapshot, for the same reason as the batters
        // below: decisions are ASSIGNED as the game unfolds. This used to run
        // once, on the first live snapshot, where the decision set is normally
        // still empty — `loadPitcherRecords` early-returned on it and the flag
        // meant it never ran again, so a live game showed no records at all.
        // `loadPitcherRecords` skips anyone it has already asked about, so the
        // usual tick resolves to a set difference and no network call.
        Task { await self.loadPitcherRecords() }
        // Batter totals on EVERY snapshot, because which batters need one
        // changes as the game goes on: a double in the 7th makes that batter
        // notable for the first time. `loadBatterStatsAtDate` skips anyone it
        // has already asked about, so the usual tick resolves to a set
        // difference and no network call at all.
        Task { await self.loadBatterStatsAtDate() }
    }

    /// SYNCHRONOUS first half of the end-transition. Folds the last live
    /// snapshot into a coherent `.final` `game` — capturing the on-screen
    /// near-final score/linescore via the existing display accessors (which read
    /// `live`) BEFORE clearing `live`, so the provisional final equals exactly
    /// what was on screen — then drops `live`. Runs in the same actor turn as the
    /// membership `onChange`, so the next frame already reads final everywhere:
    /// no stale-mid-game flash. Idempotent: once `live` is nil this early-returns.
    func beginFinalize() {
        guard live != nil else { return }
        game = game.asFinal(
            awayScore: displayAwayScore,
            homeScore: displayHomeScore,
            linescore: displayLinescore,
        )
        live = nil
    }

    /// ASYNC second half. Refetches the AUTHORITATIVE final box score / plays /
    /// decision records (the same fetches a game opened after it ended runs),
    /// then reconciles the final `game`'s SCORE from the box score — team runs =
    /// sum of that side's batters' runs — catching a walk-off run that scored
    /// after the last live poll, or an official scoring change. The BDL box score
    /// carries no team linescore grid, so the grid stays on the near-final
    /// snapshot values from `beginFinalize` (acceptable). Best-effort: on fetch
    /// failure the provisional final stands, so the view is still coherently
    /// FINAL. `load()` can't be reused (its `guard game.phase != .live` — and
    /// `game` is now `.final` — would short-circuit).
    func completeFinalize() async {
        async let boxTask   = loadBoxScore(keepOnFailure: true)
        async let playsTask = loadPlays()
        _ = await boxTask
        _ = await playsTask
        if let bs = boxScore {
            game = game.asFinal(
                awayScore: Self.teamRuns(bs.teams.away) ?? game.teams.away.score,
                homeScore: Self.teamRuns(bs.teams.home) ?? game.teams.home.score,
                linescore: game.linescore,   // grid stays on the near-final snapshot
            )
        }
        async let pitcherRecordsTask = loadPitcherRecords(force: true)
        async let batterStatsTask    = loadBatterStatsAtDate()
        _ = await pitcherRecordsTask
        _ = await batterStatsTask
        isLoading = false
    }

    /// A team's total runs from the box score = the sum of its batters' runs
    /// scored. Returns nil if no batter carries a `runs` value (incomplete box
    /// score) so the caller keeps the provisional near-final score.
    private static func teamRuns(_ team: BoxScoreTeam) -> Int? {
        let runs = team.players.values.compactMap { $0.stats?.batting?.runs }
        return runs.isEmpty ? nil : runs.reduce(0, +)
    }

    /// Resolve each decision pitcher's MLBAM id (via the backend's
    /// bdl→mlbam endpoint) and fetch their cumulative record through
    /// the game's date. Stores both an MLBAM-keyed and a BDL-keyed
    /// view of the same records — the BDL key is what the view layer
    /// has on hand without walking the resolution map per render.
    /// Failures degrade silently to the `seasonStats` fallback in
    /// `pitcherDecisionTag`, which adds nothing to what it reads.
    /// - Parameter force: re-resolve every decision pitcher and REPLACE the
    ///   dicts, rather than fetching only the newly-decided ones and merging.
    ///   The non-live paths (`load`, `completeFinalize`) pass true so their
    ///   behaviour is exactly what it was before the live path became
    ///   incremental; live snapshots pass false.
    func loadPitcherRecords(force: Bool = false) async {
        guard let bs = boxScore else { return }
        guard let gameDate = Self.etDateString(from: game.startDate) else { return }
        var decisionBdlIds: Set<Int> = []
        for team in [bs.teams.away, bs.teams.home] {
            for (_, p) in team.players {
                guard let g = p.stats?.pitching else { continue }
                if (g.wins ?? 0) > 0 || (g.losses ?? 0) > 0 || (g.saves ?? 0) > 0 {
                    decisionBdlIds.insert(p.person.id)
                }
            }
        }
        guard !decisionBdlIds.isEmpty else { return }
        if force { pitcherRecordsRequested.removeAll() }
        let unfetched = decisionBdlIds.subtracting(pitcherRecordsRequested)
        guard !unfetched.isEmpty else { return }
        pitcherRecordsRequested.formUnion(unfetched)
        let postseason = !game.isRegularSeason
        // A balldontlie game's start (a Retrosheet game's is midnight, and its rows carry none).
        let gameStart: Date? = game.gamePk > 0 ? game.startDate : nil
        let triples = await withTaskGroup(
            of: (bdlId: Int, mlbam: Int, record: PitcherRecord)?.self,
        ) { group in
            for bdlId in unfetched {
                group.addTask { [bdl, api] in
                    guard let player = try? await bdl.resolveBDLPlayerId(bdlId)
                    else { return nil }
                    let mlbam = player.player_id
                    let outer = try? await api.getPitcherRecordAtDate(
                        playerId: mlbam, gameDate: gameDate, postseason: postseason,
                        gameStart: gameStart,
                    )
                    guard let record = outer ?? nil else { return nil }
                    return (bdlId, mlbam, record)
                }
            }
            var out: [(Int, Int, PitcherRecord)] = []
            for await maybe in group {
                if let m = maybe { out.append(m) }
            }
            return out
        }
        // Merge, never replace: on a live tick `triples` holds only the pitchers
        // who just earned a decision, and the ones fetched earlier must survive.
        // A pitcher who LOSES his decision (a blown save reassigns the win) is
        // left in the dict harmlessly — `pitcherDecisionTag` gates on the live
        // box score's W/L/SV, so a record with no decision behind it renders
        // nothing. `force` starts from empty, reproducing the old replace.
        if force {
            self.pitcherRecords      = [:]
            self.pitcherRecordsByBDL = [:]
        }
        for (bdlId, mlbam, record) in triples {
            self.pitcherRecords[mlbam]    = record
            self.pitcherRecordsByBDL[bdlId] = record
        }
    }

    /// Sister to `loadPitcherRecords` — picks every batter with
    /// HR / 2B / 3B > 0 in this game and fetches their point-in-time
    /// totals from `/batter-stats-at-date`. Stored by BDL id so the
    /// view layer can read it without re-running the bdl→mlbam
    /// resolution per render.
    func loadBatterStatsAtDate() async {
        guard let bs = boxScore else { return }
        guard let gameDate = Self.etDateString(from: game.startDate) else { return }
        var notableBdlIds: Set<Int> = []
        for team in [bs.teams.away, bs.teams.home] {
            for (_, p) in team.players {
                guard let b = p.stats?.batting else { continue }
                if (b.homeRuns ?? 0) > 0
                    || (b.doubles  ?? 0) > 0
                    || (b.triples  ?? 0) > 0 {
                    notableBdlIds.insert(p.person.id)
                }
            }
        }
        // Fetch only players we haven't already resolved. This used to run ONCE,
        // on the first live snapshot, which was survivable while home runs were
        // the only thing on this line and mostly wrong even then: a batter who
        // homered in the 7th was never fetched, so his total rendered bare. Now
        // that doubles and triples reach the line too, the notable set grows
        // through the game, and a once-only fetch would leave most of them
        // without a total. Re-running per snapshot is cheap because this
        // difference is almost always empty.
        let unfetched = notableBdlIds.subtracting(batterStatsRequested)
        guard !unfetched.isEmpty else { return }
        batterStatsRequested.formUnion(unfetched)
        let postseason = !game.isRegularSeason
        // A balldontlie game's start (a Retrosheet game's is midnight, and its rows carry none).
        let gameStart: Date? = game.gamePk > 0 ? game.startDate : nil
        let pairs = await withTaskGroup(
            of: (Int, BatterStatsAtDate)?.self,
        ) { group in
            for bdlId in unfetched {
                group.addTask { [bdl, api] in
                    guard let player = try? await bdl.resolveBDLPlayerId(bdlId)
                    else { return nil }
                    let outer = try? await api.getBatterStatsAtDate(
                        playerId: player.player_id, gameDate: gameDate, postseason: postseason,
                        gameStart: gameStart,
                    )
                    guard let stats = outer ?? nil else { return nil }
                    return (bdlId, stats)
                }
            }
            var out: [(Int, BatterStatsAtDate)] = []
            for await maybe in group {
                if let p = maybe { out.append(p) }
            }
            return out
        }
        // MERGE, not replace — each pass now carries only the newly-notable
        // players, so overwriting would drop everyone resolved earlier.
        for (bdlId, stats) in pairs { self.batterStatsAtDate[bdlId] = stats }
    }

    /// ET-anchored `yyyy-MM-dd` for the pitcher-record endpoint's
    /// `game_date` param. MLB schedules off Eastern, so a 10pm PT
    /// game has to file under its ET date or the gamelog scan
    /// returns the wrong day's games.
    private static func etDateString(from date: Date?) -> String? {
        guard let date else { return nil }
        return etDateFormatter.string(from: date)
    }

    private static let etDateFormatter: DateFormatter = {
        let f = DateFormatter()
        f.calendar = .init(identifier: .gregorian)
        f.timeZone = TimeZone(identifier: "America/New_York") ?? .current
        f.locale   = .init(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd"
        return f
    }()

    /// One-shot plays fetch for non-live games. Final games don't
    /// poll; the play stream is frozen, so a single call covers it.
    private func loadPlays() async {
        // `bdlGameId`, NOT `gamePk`. For a Retrosheet-served game the pk is a
        // synthetic negative id that BDL has never heard of; the provider id
        // is the one the slate attached by matching the two lists. For a
        // BDL-served game the two are the same number.
        if let providerId = game.bdlGameId,
           let p = try? await bdl.getPlays(gameId: providerId), !p.isEmpty {
            self.plays = p
            return
        }
        // The provider has none (before 2002, or the 2010-2014 postseasons it
        // never published): a past postseason game's plays from Retrosheet.
        if game.hasRetrosheetPlays,
           let p = try? await api.getHistoricalPlays(gamePk: game.gamePk) {
            self.plays = p
        }
    }

    /// The first season balldontlie's plate appearances carry tracked pitches
    /// and batted balls. Its feed for any earlier game is empty.
    static let firstTrackedSeason = 2015

    /// Batted-ball metrics for a Retrosheet-boxed game from the tracking era
    /// (Isaac, 2026-10-30). balldontlie has them for every game from 2015 — 53
    /// tracked balls on 2016 World Series Game 7, 34 in its first week — but
    /// this path never asked, so a past game's plays opened with no exit
    /// velocity and the Game Leaders and Team Stats blocks never drew. The
    /// same three fetches the modern path makes, by the provider id the slate
    /// attached; a game it couldn't match goes without, as before.
    private func loadTrackedContact() async {
        guard let providerId = game.bdlGameId,
              (game.seasonYear ?? 0) >= Self.firstTrackedSeason else { return }
        async let paTask      = bdl.getGamePlateAppearances(gameId: providerId)
        async let statsTask   = bdl.getGameStats(gameId: providerId)
        async let contactTask = api.getTeamContact(bdlGameId: providerId)
        plateAppearances = (try? await paTask) ?? []
        providerStats    = (try? await statsTask) ?? []
        teamContact      = try? await contactTask
    }

    /// The historical path: our own game logs, shaped server-side into exactly
    /// what `BoxScoreView` already renders. No lineup, no positions, no
    /// linescore. Decisions and season-to-date lines DO come through, on the
    /// same `stats.pitching.wins` / `seasonStats` slots the modern path uses,
    /// so the W-L-SV tags and the AVG / OPS / ERA columns need no branch here.
    private func loadHistoricalBoxScore() async {
        do {
            guard let hist = try await api.getHistoricalBoxScore(gamePk: game.gamePk) else {
                error = "No game logs for this game."
                boxScore = nil
                return
            }
            boxScore = hist.asBoxScore
            batterOrdering = hist.batterOrdering
            error = nil
        } catch {
            self.error = error.localizedDescription
            boxScore = nil
        }
    }

    /// - Parameter keepOnFailure: leave the tables already on screen when the stats request fails.
    ///   Set by the end-of-game reload: at the final out, a failed request used to swap the live box
    ///   score the user was watching for an error message (pre-release audit, 2026-12-01).
    private func loadBoxScore(keepOnFailure: Bool = false) async {
        // Lineup and stats fetched in parallel via `async let` so a
        // slow lineup doesn't extend total latency. Lineup is
        // best-effort: `try?` collapses any failure to an empty
        // slice and the synthesizer falls back to BDL-response order
        // for the batting table. Stats is critical: without it we
        // have no rows to render, so a failure flips `error` (which
        // the view renders with a Retry button) and skips the rest.
        async let statsTask  = bdl.getGameStats(gameId: game.gamePk)
        async let lineupTask = bdl.getGameLineup(gameId: game.gamePk)
        // Plate appearances place substitutes in their batting slot.
        // Best-effort like the lineup: an empty slice just means the
        // box score appends substitutes at the bottom as it always
        // did, so this never blocks a render.
        async let paTask     = bdl.getGamePlateAppearances(gameId: game.gamePk)
        // Team contact, for a finished game only (live, it rides the snapshot).
        // Its own task, so it never holds up the box score; a failure just
        // leaves the block off.
        if game.phase == .final {
            let gamePk = game.gamePk
            Task { [weak self, api] in
                let contact = try? await api.getTeamContact(bdlGameId: gamePk)
                self?.teamContact = contact
            }
        }
        let lineup = (try? await lineupTask) ?? []
        let plateAppearances = (try? await paTask) ?? []
        self.plateAppearances = plateAppearances

        let stats: [BDLPlayerStat]
        do {
            stats = try await statsTask
        } catch {
            if keepOnFailure && boxScore != nil { return }
            self.error = error.localizedDescription
            boxScore = nil
            return
        }

        // Season-stats fetch covers BOTH lineup ids AND any player
        // who shows up in the stats payload (relievers / pinch
        // hitters not in the lineup). Without the stats-side pids,
        // a reliever who earned today's decision shows "(W)" with
        // no record because their season W/L isn't fetched.
        // Failures degrade to "—" placeholders rather than
        // blocking the box score.
        let seasonStatsByPid = await loadSeasonStats(
            lineup: lineup, stats: stats,
        )

        // Resolve which BDL team object pairs with each side of
        // the game. When resolution fails (BDL team id not in our
        // hardcoded map, or stats payload lacks a usable nested
        // team — both happen periodically as BDL adds new ids),
        // we build stub BDLTeam objects from the Game's existing
        // TeamInfo so the box score still renders. Logos may
        // degrade but the batting/pitching tables work fine.
        let (awayBDL, homeBDL) = bdlTeams(forGame: game, fromStats: stats)
        boxScore = stats.toBoxScoreResponse(
            awayTeam:         awayBDL,
            homeTeam:         homeBDL,
            awayBDLTeamId:    game.bdlAwayTeamId,
            homeBDLTeamId:    game.bdlHomeTeamId,
            lineup:           lineup,
            seasonStatsByPid: seasonStatsByPid,
            plateAppearances: plateAppearances,
            isFinal:          game.phase == .final,
        )
        self.error = nil
    }

    /// Bulk-fetch season AVG / OPS / ERA / W-L-SV for every player
    /// who could appear in the box score: union of the starting
    /// lineup and every pid from the per-game stats payload. The
    /// stats-side union catches relievers and pinch hitters who
    /// aren't in the lineup but need their season W-L-SV to render
    /// a complete decision tag. Returns an empty dict on failure
    /// (placeholders fall back to "—" via the synthesizer's
    /// nil-coalesce).
    private func loadSeasonStats(
        lineup: [BDLGameLineup],
        stats:  [BDLPlayerStat],
    ) async -> [Int: BDLSeasonStat] {
        let ids = Array(Set(lineup.map(\.player.id))
                              .union(stats.map(\.player.id)))
        guard !ids.isEmpty else { return [:] }
        // BDL standings / season stats are season-keyed; use the
        // year the game was actually played in (game.startDate falls
        // back to "now" when BDL ships an unparseable date).
        let season = Calendar.current.component(.year, from: game.startDate ?? Date())
        do {
            let rows = try await bdl.getSeasonStats(playerIds: ids, season: season)
            return Dictionary(
                rows.map { ($0.player.id, $0) },
                uniquingKeysWith: { a, _ in a },
            )
        } catch {
            return [:]
        }
    }

    /// Re-derive `BDLTeam` objects for the two sides from the stats
    /// payload (each row carries its team's `BDLTeam` via the player
    /// nesting). When resolution fails for either side, falls back
    /// to a stub built from the game's existing `TeamInfo` so the
    /// synthesizer always has inputs and the box-score view never
    /// blocks on a team-lookup miss. Stubs lose the BDL `id` (set
    /// to 0) — logos go through the MLBAM bridge instead, so they
    /// still resolve via `Game.teams.{home,away}.team`.
    func bdlTeams(
        forGame game: Game, fromStats stats: [BDLPlayerStat],
    ) -> (away: BDLTeam, home: BDLTeam) {
        // Each row carries its side as a full team object. This used to
        // read `s.player.team`, which is never populated on `/stats`
        // (it is on `/players`, `/season_stats` and `/lineups` — the
        // shape is per-endpoint), so the lookup was always empty and
        // every game fell through to `stubBDLTeam` below. The stub
        // hardcodes `id: 0`, which meant the real BDL team ids reached
        // the box score ONLY via the caller's `awayBDLTeamId` /
        // `homeBDLTeamId`; if those were ever nil, both join ids
        // collapsed to zero together and the lineup split matched
        // nothing on either side. Reading the row-level `team` restores
        // the primary path and removes that dependency.
        let byName: [String: BDLTeam] = Dictionary(
            stats.compactMap { s -> (String, BDLTeam)? in
                guard let t = s.team else { return nil }
                return (t.name, t)
            },
            uniquingKeysWith: { a, _ in a },
        )

        let awayName = game.teams.away.team.abbreviation ?? game.teams.away.team.name
        let homeName = game.teams.home.team.abbreviation ?? game.teams.home.team.name

        // Names ship differently depending on path — try a few
        // shapes (BDL `name` is the short franchise, `abbreviation`
        // is "NYY" etc., `displayName` is "New York Yankees").
        func resolve(_ ref: String, mlbId: Int) -> BDLTeam? {
            if let t = byName[ref] { return t }
            return byName.values.first { t in
                t.abbreviation == ref || t.displayName == ref || t.name == ref
            } ?? byName.values.first { t in
                mlbTeamId(forBDLId: t.id) == mlbId
            }
        }

        let away = resolve(awayName, mlbId: game.teams.away.team.id)
                   ?? Self.stubBDLTeam(from: game.teams.away.team)
        let home = resolve(homeName, mlbId: game.teams.home.team.id)
                   ?? Self.stubBDLTeam(from: game.teams.home.team)
        return (away, home)
    }

    /// Synthesize a minimal `BDLTeam` from a legacy `TeamInfo` for
    /// the fallback path above. The id is left at 0 (BDL doesn't
    /// know about this stub, by construction) — every other
    /// downstream consumer reads `name`/`displayName`/`abbreviation`,
    /// which we have, or hops through the MLBAM bridge for logos.
    ///
    /// ⚠️ `id: 0` is the sharp edge. Both sides stub to the SAME id, so
    /// a caller that also lacks `awayBDLTeamId`/`homeBDLTeamId` gets
    /// two join keys of zero and the lineup split matches nothing on
    /// either side — no batting order, and no substitute placement.
    /// Until the resolver above was fixed this was the path every game
    /// took, and it only held up because the BDL-sourced `Game` always
    /// carries those ids. Reaching this stub now means resolution
    /// genuinely failed, so treat it as degraded rather than normal.
    private static func stubBDLTeam(from info: TeamInfo) -> BDLTeam {
        let abbr = info.abbreviation ?? String(info.name.prefix(3)).uppercased()
        return BDLTeam(
            id:                0,
            slug:              nil,
            abbreviation:      abbr,
            displayName:       info.name,
            shortDisplayName:  nil,
            name:              info.name,
            location:          "",
            league:            nil,
            division:          nil,
        )
    }

    /// Resolve a BDL-id-keyed player → our backend's PlayerSearchResult.
    /// Returns nil if the player isn't BDL-mapped in our DB (the
    /// bootstrap walk is still adding bdl_ids to historical rows);
    /// caller surfaces that as "Profile not available."
    func playerProfile(bdlId: Int) async -> PlayerSearchResult? {
        (try? await bdl.resolveBDLPlayerId(bdlId)) ?? nil
    }

    /// Resolve a tapped player when the box score came from our own tables.
    ///
    /// A Retrosheet box score names players by their MLBAM id — the ingest
    /// mapped them through the Chadwick bridge — so the BDL hop the modern
    /// path uses is not merely unnecessary here, it is impossible: NO player
    /// before 2000 has a `bdl_id` at all, and only 4,712 of 17,767 historical
    /// players have one in any era. That hop is why these names were not
    /// tappable.
    ///
    /// The profile itself was never the obstacle. Every historical batter has
    /// a season row — 297 of 297 in 1898, 572 of 572 in 1912 — so an 1898
    /// batter opens to a real profile, not an empty one.
    func playerProfile(mlbId: Int) async -> PlayerSearchResult? {
        (try? await api.getPlayerByMlbId(mlbId)) ?? nil
    }
}

struct BoxScoreView: View {
    @StateObject private var vm: BoxScoreViewModel
    /// BDL team id → `(rank, "AL East")` snapshot passed through
    /// from `ScoresView` so the header card can render the per-team
    /// "1st AL East" sub-label under each scoreboard cell. Plumbing
    /// the dict here keeps the box-score view's data flow obvious
    /// (no `@EnvironmentObject` indirection through the standings).
    let teamStandings: [Int: TeamStandingInfo]
    /// This game's entry from `/games/records`, loaded by the view itself so
    /// the header's "(W-L)" is the record as of THIS game whichever stack
    /// pushed it (most hold no standings at all). nil until it lands, or on a
    /// miss — the line is then omitted.
    @State private var gameRecord: GameRecordEntry?
    /// Parent (`ScoresView`) owns the NavigationStack path; we append
    /// to it when the user taps a player so the existing
    /// `.navigationDestination(for: PlayerSearchResult.self)` on
    /// ScoresView fires and pushes the profile view.
    @Binding var path: NavigationPath
    /// The tab this box score was pushed from. Live polling is gated on
    /// `navigation.shouldPoll(on: owningTab)` so it pauses when the user
    /// switches tabs or backgrounds the app, and resumes on return. Passed
    /// explicitly (with `navigation` below) rather than read from the
    /// environment so it survives the ScheduleSheet sheet boundary.
    let owningTab: AppNavigation.Tab
    /// Shared lifecycle/tab coordinator, injected explicitly (NOT via
    /// `@EnvironmentObject`) so it reaches this view identically whether it's
    /// pushed on a tab's NavigationStack or presented inside a sheet.
    @ObservedObject var navigation: AppNavigation
    /// Shared live-game store, also injected explicitly for the same sheet-
    /// boundary reason as `navigation`. For LIVE games the box score subscribes
    /// to `liveStore.detail[gamePk]` instead of running its own poll loop.
    @ObservedObject var liveStore: LiveGameStore
    /// Stable per-view identity for the store's refcounted detail subscription
    /// (Phase 2, step 5). Opening a box score OVER its Scores/Home card takes
    /// that game's refcount 1→2, sharing the existing loop.
    @State private var subscriberID = LiveGameStore.SubscriberID()
    /// Whether THIS view holds a detail subscription. The store evicts a game's snapshot both on a
    /// 404 (the game ended) and when its last subscriber leaves; only while we're subscribed does a
    /// vanished snapshot mean "over".
    @State private var detailSubscribed = false
    /// Whether this view holds the live-LIST poll. It's only polled while Home or Scores is on
    /// screen otherwise, so a box score opened from Standings, a team page or a schedule never
    /// learned that its game had ended (and one that had ended before it opened spun forever).
    @State private var listHeld = false
    @State private var pendingPlayerLookup: Int?
    @State private var navigationError: String?
    /// User override for the team-selector segmented control. nil
    /// → use `defaultSide` (home for final, offensive team for
    /// live). The actual rendered side is `currentSide`.
    @State private var selectedSide: TeamSide?
    /// The team card's inner width, which decides the name column (see
    /// `nameColumnWidth(forCardInner:)`). 0 until first measured: 110pt.
    @State private var teamCardInner: CGFloat = 0
    /// The linescore card's inner width, which its stretched cells fill.
    @State private var linescoreInner: CGFloat = 0
    /// The scroll content's width, inside the safe area: what decides the layout
    /// (`layoutMode`). 0 until first measured, which reads as compact.
    @State private var contentWidth: CGFloat = 0
    /// The card at the top of the screen when scrolling last came to rest
    /// (`BoxScoreLayout.Block` ids, plus "header" and "situation"); nil at the
    /// very top. What a resize scrolls back to.
    @State private var topCard: String?
    /// Each card's top edge in the visible area, and the bars' inset above it.
    /// A plain reference, not state: it changes on every scrolled frame, and
    /// nothing should re-render for that.
    @State private var cardTops = CardTops()

    final class CardTops {
        var y: [String: CGFloat] = [:]
        var inset: CGFloat = 0
        var settle: Task<Void, Never>?
        /// Set by a resize: the next rest is the box score's own scroll back to
        /// `topCard`, not the reader's, and mustn't replace it — a layout too
        /// short to bring that card to the top would otherwise hand the next
        /// resize a different card.
        var restoring = false
        /// Each top measured from the bottom of the bars, where reading starts.
        var relative: [String: CGFloat] { y.mapValues { $0 - inset } }
    }
    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(\.colorScheme) private var colorScheme

    /// Which team's batting + pitching table to render. The view
    /// shows one team at a time instead of stacking both — toggled
    /// via the segmented control at the top.
    enum TeamSide: String, Hashable, Identifiable, CaseIterable {
        case away, home
        var id: String { rawValue }
    }

    init(
        game: Game,
        teamStandings: [Int: TeamStandingInfo] = [:],
        path: Binding<NavigationPath>,
        owningTab: AppNavigation.Tab,
        navigation: AppNavigation,
        liveStore: LiveGameStore,
        rootTeamId: Int? = nil,
    ) {
        _vm = StateObject(wrappedValue: BoxScoreViewModel(game: game))
        self.teamStandings = teamStandings
        _path = path
        self.owningTab = owningTab
        self.navigation = navigation
        self.liveStore = liveStore
        self.rootTeamId = rootTeamId
    }

    /// See `BoxScoreContext.rootTeamId`.
    private let rootTeamId: Int?

    /// Whether the shared store currently considers this game live — the
    /// backend's definition (present in `liveList`), independent of the frozen
    /// initial `game.phase`. Drives the live subscription so a game opened
    /// pre-game that flips to live starts streaming (Option (b) of the fix).
    private var isLive: Bool {
        // Membership in `liveList` is the backend's definition of live, and it
        // is authoritative in BOTH directions — but only once the store has
        // actually answered.
        //
        // This used to be `liveList[pk] != nil || game.phase == .live`. The `||`
        // exists for a real case (a box score opened while the game is live but
        // before the store's first fetch lands), yet it also let a STALE phase
        // outvote a correct `liveList`: a game that had ended still read as live,
        // so the view subscribed to `/live/games/{id}`, got a 404, and never
        // loaded. The old comment claimed `beginFinalize` prevented that, but
        // that only runs for a box score already open when the game ends — not
        // one opened afterwards, which is the case that broke.
        //
        // Splitting on `listLoaded` keeps the pre-live case and drops the stale
        // one: before the first answer, trust the phase we were handed; after
        // it, trust the store and nothing else. The rule itself lives in
        // `LiveStatus` so it can be tested without standing up a view.
        LiveStatus.isLive(
            inLiveList:  liveStore.liveList[vm.game.gamePk] != nil,
            listLoaded:  liveStore.listLoaded,
            phaseIsLive: vm.game.phase == .live,
        )
    }

    /// Subscribe to the shared detail loop only while live AND this tab is
    /// visible / the app active.
    private var shouldSubscribeLive: Bool {
        isLive && navigation.shouldPoll(on: owningTab)
    }

    /// Render the live chrome (LIVE badge, inning label, situation card) once a
    /// real snapshot has been APPLIED (`vm.live != nil`) — not off the frozen
    /// `game.phase` — so the header / situation flip to live exactly when live
    /// data arrives, and fall back to `game` for final / pre-game.
    private var isLiveNow: Bool { vm.live != nil }

    private func subscribeDetail() {
        detailSubscribed = true
        liveStore.subscribeDetail(vm.game.gamePk, owner: subscriberID, immediate: true)
    }

    /// The flag goes first: the eviction this may cause must not read as the game ending.
    private func unsubscribeDetail() {
        detailSubscribed = false
        liveStore.unsubscribeDetail(vm.game.gamePk, owner: subscriberID)
    }

    /// Hold the live-list poll while this box score is on screen for a game the schedule calls
    /// live (on any tab — Standings, a team page, a schedule sheet), so it learns when the game ends.
    private func updateListHold() {
        let want = vm.game.phase == .live && navigation.shouldPoll(on: owningTab)
        if want, !listHeld {
            listHeld = true
            liveStore.subscribeList(owner: subscriberID)
        } else if !want {
            releaseList()
        }
    }

    private func releaseList() {
        guard listHeld else { return }
        listHeld = false
        liveStore.unsubscribeList(owner: subscriberID)
    }

    /// The game ended while we streamed it (it left the live list, or its snapshot came back 404):
    /// fold the last snapshot into a final at once, then refetch the authoritative final.
    private func endLiveGame() {
        unsubscribeDetail()
        vm.beginFinalize()
        Task { await vm.completeFinalize() }
    }

    /// Default-selected team when the user hasn't tapped the segmented control
    /// yet. Live → the batting side (top of inning → away is offense); else
    /// home (final / pre-game — a consistent, non-surprising default).
    private var defaultSide: TeamSide {
        if let ls = vm.live?.liveData.linescore {
            return (ls.isTopInning ?? false) ? .away : .home
        }
        return .home
    }

    private var currentSide: TeamSide {
        selectedSide ?? defaultSide
    }

    var body: some View {
        ScrollViewReader { proxy in
        ScrollView {
            // Each card below applies its own `.glassEffect`. Grouping them in a
            // GlassEffectContainer renders the Liquid Glass in one pass so
            // adjacent cards don't independently sample the background and bleed
            // into each other at their facing edges (the header/situation
            // "overlap"). The 16pt container spacing matches the VStack spacing —
            // wider than any card gap, so distinct cards stay distinct rather
            // than morphing into one blob.
            GlassEffectContainer(spacing: 16) {
                VStack(spacing: 16) {
                    headerCard
                        .id("header")
                        .onGeometryChange(for: CGFloat.self) { $0.frame(in: .scrollView).minY } action: { noteTop("header", $0) }
                    if let live = vm.live?.liveData {
                        liveSituationCard(live)
                            .id("situation")
                            .onGeometryChange(for: CGFloat.self) { $0.frame(in: .scrollView).minY } action: { noteTop("situation", $0) }
                    }
                    if vm.game.phase == .postponed {
                        postponedNotice
                    } else if let bs = vm.boxScore {
                        // Computed once, for the block list and the cards.
                        let stats = TeamStats.card(for: vm.teamContact)
                        let leaders = leadersBoard(bs: bs)
                        let order = BoxScoreLayout.blocks(
                            linescore:      vm.displayLinescore != nil,
                            note:           vm.batterOrdering.map { $0 != "lineup" } ?? false,
                            statsOrLeaders: stats != nil || leaders != nil,
                        )
                        // One id per card, the same in every mode, so a card keeps
                        // its state through a resize and the scroll position can
                        // anchor to it (`topCard`). The order is the same in
                        // every mode (`BoxScoreLayout.blocks`).
                        ForEach(order.map(\.rawValue), id: \.self) { id in
                            Group {
                            switch BoxScoreLayout.Block(rawValue: id) {
                            case .linescore:
                                // The historical suppression is GONE, deliberately.
                                // It existed because neither game-log table carries
                                // per-inning runs, so the grid would have drawn empty
                                // columns under real headers. That was true of the
                                // daybyday files and never true of Retrosheet's GAME
                                // LOGS, which publish the linescore back to 1871 and
                                // now fill `game.linescore` for these games.
                                //
                                // No era check replaces it: the guard that matters is
                                // the data's own presence, and `linescoreCard` is only
                                // reached when `vm.boxScore` exists while the card
                                // itself reads a linescore that is null for any game
                                // the ingest has not covered.
                                linescoreCard
                            case .note:
                                // Only when the order is NOT the real one. "lineup"
                                // means the slots came through, and a note explaining
                                // how to read the rows would then be a disclaimer over
                                // data that needs none.
                                if let ordering = vm.batterOrdering {
                                    historicalOrderingNote(ordering)
                                }
                            case .teams:
                                teamsBlock(bs: bs)
                            case .statsAndLeaders:
                                statsAndLeadersBlock(bs: bs, stats: stats, leaders: leaders)
                            case nil:
                                EmptyView()
                            }
                            }
                            .onGeometryChange(for: CGFloat.self) { $0.frame(in: .scrollView).minY } action: { noteTop(id, $0) }
                        }
                        // Retrosheet's notice, one tap away, under a box score
                        // built from its data.
                        if vm.game.usesRetrosheetBoxScore {
                            RetrosheetCredit()
                        }
                    } else if vm.isLoading {
                        ProgressView().controlSize(.large)
                            .frame(maxWidth: .infinity, minHeight: 120)
                    } else if let error = vm.error {
                        VStack(spacing: 12) {
                            Text(error)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .multilineTextAlignment(.center)
                                .padding(.horizontal, 24)
                            Button("Try Again") {
                                Task { await vm.load() }
                            }
                            .buttonStyle(.borderedProminent)
                            .controlSize(.small)
                        }
                    }
                }
                .padding(.horizontal, BoxScoreLayout.columnPadding)
                .padding(.vertical, 16)
            }
            .readableContentWidth(BoxScoreLayout.columnCap(layoutMode))
            .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { contentWidth = $0 }
        }
        // KEEP THE READER'S PLACE THROUGH A FOLD, ROTATION OR RESIZE. Every card
        // below the one on screen reflows, so a kept pixel offset lands in some
        // other card. The top card is noted once scrolling has come to rest
        // (`noteTop`) — never in the middle of a resize, whose reflow would
        // report the wrong one — and scrolled back to the top once the new
        // width has laid out.
        //
        // ⚠️ NOT `.scrollPosition(id:)`, `.scrollTargetLayout()`,
        // `.onScrollGeometryChange` OR `.onScrollPhaseChange`, the obvious tools:
        // each shifted the Liquid Glass cards' edge pixels on an iPhone held
        // upright, and that layout must stay pixel-identical. Card geometry and
        // a ScrollViewReader don't.
        .onChange(of: contentWidth) { old, _ in
            guard old > 0, let id = topCard else { return }
            cardTops.restoring = true
            // Once now, and again when the new width's reflow has landed: the
            // first pass can still see the old layout's offsets.
            Task { @MainActor in
                proxy.scrollTo(id, anchor: .top)
                try? await Task.sleep(for: .milliseconds(150))
                proxy.scrollTo(id, anchor: .top)
            }
        }
        }
        // The bars' height over the scroll view, where reading starts. Read on
        // the reader, not the ScrollView: there it, too, moved the glass pixels.
        .onGeometryChange(for: CGFloat.self) { $0.safeAreaInsets.top } action: { cardTops.inset = $0 }
        .background(ScreenBackground())
        .navigationTitle(navigationTitle)
        .navigationBarTitleDisplayMode(.inline)
        .task(id: vm.game.gamePk) {
            guard let date = GameRecordDisplay.recordsDate(for: vm.game) else { return }
            gameRecord = (try? await APIClient.shared.getGameRecords(date: date))?[vm.game.gamePk]
        }
        .task {
            updateListHold()
            await vm.load(liveExpected: isLive)
            guard shouldSubscribeLive else { return }   // final / pre-game (not in live set): no subscription
            // Seed from whatever the store already has — a box score usually
            // opens OVER a Scores/Home card already subscribed to this game, so
            // detail is present and renders instantly (no wait for the next tick).
            if let detail = liveStore.detail[vm.game.gamePk] {
                vm.applyLiveDetail(detail)
            }
            // Subscribe (immediate: true). Over a card already watching this game
            // it's refcount 1→2 sharing one loop; a fresh open (e.g. ScheduleSheet)
            // is 0→1, which the store always leads with a fetch.
            subscribeDetail()
        }
        // Feed each fresh store snapshot into the view model (drives the banner /
        // linescore / situation / plays, all from one consistent LiveGameDetail).
        // This also catches the pre-game→live transition: when a card (or our own
        // subscribe below) first populates detail for this game, it applies here.
        .onChange(of: liveStore.detail[vm.game.gamePk]) { _, detail in
            if let detail {
                vm.applyLiveDetail(detail)
            } else if detailSubscribed, vm.live != nil {
                // The snapshot vanished while we were still subscribed: the server answered 404
                // — the game is over. (Ignored before, so a box score whose live list wasn't
                // being polled stayed "LIVE" on its last snapshot until it was closed.)
                endLiveGame()
            }
        }
        // Subscribe/unsubscribe as liveness + visibility change. A game that
        // flips to live while open (enters the store's live set) subscribes here;
        // hiding the tab / backgrounding unsubscribes. Idempotent + refcounted,
        // so it never stops a loop a card still needs.
        .onChange(of: shouldSubscribeLive) { _, canPoll in
            if canPoll {
                if let detail = liveStore.detail[vm.game.gamePk] {
                    vm.applyLiveDetail(detail)
                }
                subscribeDetail()
            } else {
                unsubscribeDetail()
            }
        }
        .onChange(of: navigation.shouldPoll(on: owningTab)) { _, _ in updateListHold() }
        // END transition: the game left the store's live set while we were
        // streaming it. `beginFinalize()` (SYNCHRONOUS, this same actor turn)
        // folds the last snapshot into a coherent `.final` game and clears
        // `vm.live`, so every display path resolves to final on the very next
        // frame — no stale-mid-game flash. `completeFinalize()` then refetches
        // the authoritative final box score / plays and reconciles the score.
        // Idempotent without a latch: after `beginFinalize` `vm.live` is nil so
        // this guard blocks re-entry, and a final game never re-enters `liveList`.
        .onChange(of: liveStore.liveList[vm.game.gamePk] != nil) { wasInList, isInList in
            if wasInList, !isInList, vm.live != nil {
                endLiveGame()
            }
        }
        .onDisappear {
            unsubscribeDetail()
            releaseList()
        }
        .overlay(alignment: .top) {
            VStack(spacing: 6) {
                if pendingPlayerLookup != nil {
                    ProgressView()
                        .controlSize(.small)
                        .padding(8)
                        .background(.ultraThinMaterial, in: Capsule())
                }
                if let navigationError {
                    Text(navigationError)
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.primary)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 8)
                        .background(.ultraThinMaterial, in: Capsule())
                        .overlay(
                            Capsule().stroke(Color(.separator).opacity(0.4), lineWidth: 0.5)
                        )
                        .shadow(color: .black.opacity(0.08), radius: 6, x: 0, y: 2)
                        .transition(.move(edge: .top).combined(with: .opacity))
                }
            }
            .padding(.top, 8)
            .animation(.easeInOut(duration: 0.2), value: navigationError)
        }
    }

    private var navigationTitle: String {
        let away = vm.game.shortCode(vm.game.teams.away.team)
        let home = vm.game.shortCode(vm.game.teams.home.team)
        return "\(away) @ \(home)"
    }

    // MARK: - Header

    private var headerCard: some View {
        VStack(spacing: 10) {
            // LIVE badge sits centered above the score row so it
            // owns the headline visual; the team-by-score row stays
            // symmetric below.
            if isLiveNow {
                LiveBadge()
            }
            SeriesLine(game: vm.game, alignment: .center)
            // At the accessibility sizes the clubs stack: side by side, "FINAL"
            // broke in two and the record lines were cut short.
            if typeSize.isAccessibilitySize {
                Text(centerStatus)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(isLiveNow ? Color.red : Color.secondary)
                    .multilineTextAlignment(.center)
                teamHeader(side: vm.game.teams.away, score: vm.displayAwayScore,
                           bdlTeamId: vm.game.bdlAwayTeamId, isHome: false)
                teamHeader(side: vm.game.teams.home, score: vm.displayHomeScore,
                           bdlTeamId: vm.game.bdlHomeTeamId, isHome: true)
            } else {
            HStack(spacing: 12) {
                teamHeader(
                    side:      vm.game.teams.away,
                    score:     vm.displayAwayScore,
                    bdlTeamId: vm.game.bdlAwayTeamId,
                    isHome:    false,
                )
                Spacer()
                Text(centerStatus)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(isLiveNow ? Color.red : Color.secondary)
                Spacer()
                teamHeader(
                    side:      vm.game.teams.home,
                    score:     vm.displayHomeScore,
                    bdlTeamId: vm.game.bdlHomeTeamId,
                    isHome:    true,
                )
            }
            }
            // "Oct 31, 2026 · American Family Field", one Text so it wraps whole.
            let dayAndPark = [vm.game.doubleheaderText, vm.game.dayText, vm.game.venue?.name].compactMap { $0 }.joined(separator: " · ")
            if !dayAndPark.isEmpty {
                Text(dayAndPark)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 14)
        .frame(maxWidth: .infinity)
        .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 16))
        .shadow(color: .black.opacity(0.06), radius: 8, x: 0, y: 3)
    }

    /// Live in-game card — surfaces the current matchup, base
    /// runners, and count. Only rendered while `phase == .live`
    /// (the view-body branch is already gated on that), so we can
    /// freely assume the linescore has live state.
    private func liveSituationCard(_ live: LiveData) -> some View {
        let ls = live.linescore
        let play = live.plays?.currentPlay
        let batter = play?.matchup?.batter ?? ls?.offense?.batter
        let pitcher = play?.matchup?.pitcher ?? ls?.defense?.pitcher
        let balls = play?.count?.balls ?? ls?.balls ?? 0
        let strikes = play?.count?.strikes ?? ls?.strikes ?? 0
        let outs = play?.count?.outs ?? ls?.outs ?? 0
        let inningArrow = (ls?.isTopInning).map { $0 ? "▲" : "▼" } ?? ""
        let inningOrd = ls?.currentInningOrdinal ?? "—"
        return VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 6) {
                Text("\(inningArrow) \(inningOrd)")
                    .font(.subheadline.weight(.bold))
                    .foregroundStyle(.red)
                    .monospacedDigit()
                Spacer()
                Text("\(balls)-\(strikes) · \(outs) out\(outs == 1 ? "" : "s")")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
            }
            HStack(alignment: .center, spacing: 16) {
                BaseRunnerView(
                    first:  ls?.offense?.first  != nil,
                    second: ls?.offense?.second != nil,
                    third:  ls?.offense?.third  != nil,
                    size: 44
                )
                VStack(alignment: .leading, spacing: 4) {
                    if let pitcher {
                        Text("Pitching: \(pitcher.fullName)")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                    if let batter {
                        Text("Batting: \(batter.fullName)")
                            .font(.caption.weight(.semibold))
                            .lineLimit(1)
                    }
                }
                Spacer(minLength: 0)
            }
            if let desc = lastPlayDescription(play) {
                Text(desc)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            Divider().opacity(0.4)
            PlaysView(
                plays:               vm.plays,
                plateAppearances:    vm.plateAppearances,
                awayAbbr:            teamAbbr(vm.game.teams.away.team),
                homeAbbr:            teamAbbr(vm.game.teams.home.team),
                awayColorCode:       lahmanCode(for: vm.game.teams.away.team, bdlTeamId: vm.game.bdlAwayTeamId),
                homeColorCode:       lahmanCode(for: vm.game.teams.home.team, bdlTeamId: vm.game.bdlHomeTeamId),
                autoExpandOnScoring: true,
                isEmbedded:          true,
            )
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 14)
        .frame(maxWidth: .infinity)
        .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 16))
        .shadow(color: .black.opacity(0.06), radius: 8, x: 0, y: 3)
    }

    /// Prefer the resolved PA description; fall back to the last
    /// individual pitch event's description for mid-PA states.
    private func lastPlayDescription(_ play: LivePlay?) -> String? {
        if let desc = play?.result?.description, !desc.isEmpty { return desc }
        return play?.playEvents?.compactMap(\.details?.description).last
    }

    /// The club whose colour to draw, for a box-score team.
    ///
    /// ⚠️ ZERO IS A MARKER, NOT A MISSING NUMBER. `TeamInfo.id` carries the
    /// MLBAM team id, and our Retrosheet endpoints set it to 0 because a
    /// Retrosheet club code does not resolve to one. Nothing else in the app
    /// ever produces 0: BDL team ids run 1-30 and MLBAM's run 109-158, and a
    /// modern game's id is one or the other (`BDLTeam.mlbStatsApiTeamId` is
    /// `mlbTeamId(forBDLId:) ?? id`). So testing for 0 cannot misfire on a
    /// current-season game.
    ///
    /// For a Retrosheet game the BDL team id is the second chance: the slate
    /// attaches it when it matches our game to the provider's, which happens
    /// from 2002. Before that the club is read from its abbreviation and the
    /// year (`Game.colorCode`). nil for a club with no colour — see the call
    /// sites, which then draw no bar at all rather than a grey one.
    private func lahmanCode(for team: TeamInfo, bdlTeamId: Int?) -> String? {
        if team.id != 0, let code = MLBTeamCatalog.lahmanCode(forMLBAMId: team.id) {
            return code
        }
        return vm.game.colorCode(for: team, bdlTeamId: bdlTeamId)
    }

    /// The team's mark and abbreviation open its page, when it is a club
    /// balldontlie knows (every current club; a historical game's departed
    /// clubs have no id and stay plain text).
    @ViewBuilder
    private func teamLink<Label: View>(bdlTeamId: Int?, name: String,
                                       @ViewBuilder label: () -> Label) -> some View {
        if let id = bdlTeamId, MLBTeamCatalog.entry(forBDLId: id) != nil {
            Button { TeamLink.open(id, path: $path, rootTeamId: rootTeamId) } label: { label() }
                .buttonStyle(.plain)
                .accessibilityHint("Opens the \(name) team page")
        } else {
            label()
        }
    }

    private func teamHeader(side: GameTeam, score: Int?, bdlTeamId: Int?, isHome: Bool) -> some View {
        // Two stacked sub-lines under the score:
        //   line 1: "(21-27)"  — the record as of this game (after it once
        //           final, entering it before then; none in the postseason)
        //   line 2: "3rd AL East" — division rank label
        // Each segment is independently optional; missing pieces
        // collapse without leaving an empty row.
        let isFinal = vm.game.phase == .final && !isLiveNow
        let won: Bool? = {
            guard isFinal, let a = vm.displayAwayScore, let h = vm.displayHomeScore, a != h else { return nil }
            return isHome ? h > a : a > h
        }()
        let recordText = GameRecordDisplay.text(GameRecordDisplay.record(
            gameRecord, home: isHome, cardIsFinal: isFinal, wonOnCard: won))
        let standingText: String? = bdlTeamId
            .flatMap { teamStandings[$0] }
            .map { $0.displayString }
        let large = typeSize.isAccessibilitySize
        let nameAndScore = large ? AnyLayout(HStackLayout()) : AnyLayout(VStackLayout(spacing: 2))
        return VStack(alignment: large ? .leading : .center, spacing: 2) {
            nameAndScore {
            // A 56pt circle used to head this column. The swatch does not
            // simply take its place — a 5pt bar alone in a stack under a
            // .title score reads as a stray tick — so it moves onto the
            // abbreviation's line and leads it, as everywhere else. 16pt to
            // match .subheadline.bold rather than the 18 used against larger text.
            teamLink(bdlTeamId: bdlTeamId, name: side.team.name) {
                HStack(spacing: 5) {
                    // ABSENT, NOT GREY. A club we hold no colour for used to draw
                    // the same grey bar the app shows when a modern club fails to
                    // resolve, so a 1912 card read as "the colours didn't load"
                    // rather than "there is no colour for this club". Same
                    // principle as the linescore that declines to draw itself.
                    if let code = lahmanCode(for: side.team, bdlTeamId: bdlTeamId) {
                        TeamColorSwatch(code: code, height: 16)
                    }
                    Text(vm.game.shortCode(side.team))
                        .font(.subheadline.weight(.bold))
                }
            }
            if large { Spacer(minLength: 8) }
            Text(score.map(String.init) ?? "—")
                .font(.title.weight(.bold))
                .monospacedDigit()
                .padding(.bottom, 2)
            }
            if let recordText {
                Text(recordText)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
                    .lineLimit(large ? nil : 1)
            }
            if let standingText {
                Text(standingText)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(large ? nil : 1)
            }
        }
    }

    private var centerStatus: String {
        // Live-now wins over the frozen schedule phase, so a game that flipped
        // to live while open shows "LIVE · <inning>" instead of its start time.
        if isLiveNow {
            return vm.displayInningOrdinal.map { "LIVE · \($0)" } ?? "LIVE"
        }
        switch vm.game.phase {
        case .final:     return "FINAL"
        case .live:      return vm.displayInningOrdinal.map { "LIVE · \($0)" } ?? "LIVE"
        case .postponed: return "POSTPONED"
        case .preview:   return vm.game.startDate.map { Self.timeFormatter.string(from: $0) } ?? "SCHEDULED"
        case .other:     return vm.game.status.detailedState.uppercased()
        }
    }

    /// Shown in place of the linescore / box-score tables when a game
    /// has been postponed — there are no stats to render, so a clear
    /// notice reads better than an empty "Retry" error state.
    private var postponedNotice: some View {
        VStack(spacing: 10) {
            Image(systemName: "calendar.badge.exclamationmark")
                .font(.largeTitle)
                .foregroundStyle(.orange)
            Text("Game Postponed")
                .font(.headline)
            Text("This game won't be played as scheduled. Check back for a makeup date.")
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 24)
        }
        .frame(maxWidth: .infinity, minHeight: 160)
    }

    // MARK: - Linescore

    /// Says how the batters are sorted, because for a historical game it is NOT
    /// the batting order and a reader would otherwise assume it was. The game
    /// logs record no lineup slot; sorting by plate appearances would look like
    /// one and be wrong through the middle of the order, which is the kind of
    /// small lie a reader checking against Baseball-Reference catches at once.
    private func historicalOrderingNote(_ ordering: String) -> some View {
        HStack(spacing: 6) {
            Image(systemName: "info.circle")
            Text(ordering == "alphabetical"
                 ? "Batters listed alphabetically — the batting order for this game hasn't been loaded yet."
                 : "Batters listed by \(ordering).")
        }
        .font(.caption)
        .foregroundStyle(.secondary)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 14)
    }

    private var linescoreCard: some View {
        let innings = vm.displayLinescore?.innings ?? []
        let totals = vm.displayLinescore?.teams
        let inningCount = max(innings.count, vm.displayLinescore?.scheduledInnings ?? 9)
        let cols = linescoreColumns(innings: inningCount)
        return VStack(alignment: .leading, spacing: 8) {
            Text("Linescore").font(.headline).accessibilityAddTraits(.isHeader)
            if typeSize.isAccessibilitySize {
                LargeTextLinescore(
                    innings: inningCount,
                    away: .init(label: vm.game.shortCode(vm.game.teams.away.team), club: vm.game.teams.away.team.name,
                                runs: (1...inningCount).map { i in cellValue(innings.first(where: { $0.num == i })?.away?.runs) },
                                totals: [cellValue(totals?.away?.runs), cellValue(totals?.away?.hits), cellValue(totals?.away?.errors)]),
                    home: .init(label: vm.game.shortCode(vm.game.teams.home.team), club: vm.game.teams.home.team.name,
                                runs: (1...inningCount).map { i in cellValue(innings.first(where: { $0.num == i })?.home?.runs) },
                                totals: [cellValue(totals?.home?.runs), cellValue(totals?.home?.hits), cellValue(totals?.home?.errors)]))
            } else {
            ScrollView(.horizontal, showsIndicators: false) {
                VStack(alignment: .leading, spacing: 4) {
                    linescoreRow(label: "", cells: (1...inningCount).map { String($0) },
                                 totals: ["R", "H", "E"], bold: true, secondary: true, cols: cols)
                        .accessibilityHidden(true)
                    Divider()
                    linescoreRow(
                        label: vm.game.shortCode(vm.game.teams.away.team),
                        cells: (1...inningCount).map { i in
                            cellValue(innings.first(where: { $0.num == i })?.away?.runs)
                        },
                        totals: [
                            cellValue(totals?.away?.runs),
                            cellValue(totals?.away?.hits),
                            cellValue(totals?.away?.errors),
                        ],
                        bold: false, secondary: false, cols: cols
                    )
                    .spokenRow(vm.game.teams.away.team.name,
                               spokenLinescore((1...inningCount).map { i in cellValue(innings.first(where: { $0.num == i })?.away?.runs) }, totals?.away))
                    linescoreRow(
                        label: vm.game.shortCode(vm.game.teams.home.team),
                        cells: (1...inningCount).map { i in
                            cellValue(innings.first(where: { $0.num == i })?.home?.runs)
                        },
                        totals: [
                            cellValue(totals?.home?.runs),
                            cellValue(totals?.home?.hits),
                            cellValue(totals?.home?.errors),
                        ],
                        bold: false, secondary: false, cols: cols
                    )
                    .spokenRow(vm.game.teams.home.team.name,
                               spokenLinescore((1...inningCount).map { i in cellValue(innings.first(where: { $0.num == i })?.home?.runs) }, totals?.home))
                }
                .padding(.horizontal, 4)
            }
            .onGeometryChange(for: CGFloat.self) { $0.size.width - 8 } action: { linescoreInner = $0 }
            }
            // Live games render the plays expander inside the situation card
            // above this one; final / preview games get it here so it's always
            // reachable. Keyed off `isLiveNow` (an applied snapshot), so a game
            // that transitioned to live doesn't render the plays list twice.
            // Play-by-play is a BDL feed that floors at season 2000, so for a
            // historical game there is nothing behind this — absent rather than
            // an empty list under a divider.
            // `hasPlays` rather than an era test: true for any season from 2002
            // that the slate managed to match, whichever source built the box
            // score above, and for every past postseason game, whose plays we
            // translate from Retrosheet when the provider has none.
            if !isLiveNow && vm.game.hasPlays {
                Divider().opacity(0.4)
                PlaysView(
                    plays:               vm.plays,
                    plateAppearances:    vm.plateAppearances,
                    awayAbbr:            teamAbbr(vm.game.teams.away.team),
                    homeAbbr:            teamAbbr(vm.game.teams.home.team),
                    awayColorCode:       lahmanCode(for: vm.game.teams.away.team, bdlTeamId: vm.game.bdlAwayTeamId),
                    homeColorCode:       lahmanCode(for: vm.game.teams.home.team, bdlTeamId: vm.game.bdlHomeTeamId),
                    autoExpandOnScoring: false,
                    isEmbedded:          true,
                    // From the box score, so the reconciliation compares two
                    // SOURCES rather than the play list against itself.
                    finalAwayScore:      vm.game.teams.away.score,
                    finalHomeScore:      vm.game.teams.home.score,
                )
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 16))
        .shadow(color: .black.opacity(0.06), radius: 8, x: 0, y: 3)
    }

    private func spokenLinescore(_ cells: [String], _ totals: InningTotals?) -> String {
        SpokenStats.linescore(runs: cells, totals: [cellValue(totals?.runs), cellValue(totals?.hits), cellValue(totals?.errors)])
    }

    private func linescoreRow(label: String, cells: [String], totals: [String],
                              bold: Bool, secondary: Bool, cols: LinescoreColumns) -> some View {
        HStack(spacing: 0) {
            Text(label)
                .font(.caption.weight(bold ? .bold : .semibold))
                .frame(width: cols.label, alignment: .leading)
            ForEach(cells.indices, id: \.self) { i in
                Text(cells[i])
                    .font(.caption.weight(bold ? .bold : .regular))
                    .frame(width: cols.cell, alignment: .trailing)
                    .monospacedDigit()
            }
            Spacer().frame(width: cols.gap)
            ForEach(totals.indices, id: \.self) { i in
                Text(totals[i])
                    .font(.caption.weight(.bold))
                    .frame(width: cols.cell, alignment: .trailing)
                    .monospacedDigit()
            }
        }
        .foregroundStyle(secondary ? Color.secondary : Color.primary)
    }

    private func cellValue(_ v: Int?) -> String {
        guard let v else { return "—" }
        return String(v)
    }

    // MARK: - Per-team batting + pitching

    /// Segmented control sitting above the per-team box-score
    /// tables. Labels show each team's full short name so the
    /// active side reads cleanly at a glance; the segmented style
    /// matches the Recent Games window picker on the player
    /// profile so the control feels like part of the same family.
    /// A card's top moved — scrolling, or a reflow. Once no card has moved for
    /// 0.3s at an unchanged width, scrolling has come to rest: note the top card.
    private func noteTop(_ id: String, _ y: CGFloat) {
        cardTops.y[id] = y
        cardTops.settle?.cancel()
        let width = contentWidth
        cardTops.settle = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(300))
            guard !Task.isCancelled, width == contentWidth else { return }
            if cardTops.restoring { cardTops.restoring = false; return }
            topCard = BoxScoreLayout.topCard(cardTops.relative)
        }
    }

    /// This window's layout (`BoxScoreLayout.Mode`): from the measured content
    /// width and the text size, nothing else.
    private var layoutMode: BoxScoreLayout.Mode {
        BoxScoreLayout.mode(contentWidth: contentWidth, typeSize: typeSize)
    }

    /// The team picker and one team's tables; or, wide, both teams side by side
    /// with no picker. The picked side is the view's state, not the picker's, so
    /// it survives a trip through wide and back.
    @ViewBuilder
    private func teamsBlock(bs: BoxScoreResponse) -> some View {
        if layoutMode == .wide {
            HStack(alignment: .top, spacing: BoxScoreLayout.cardSpacing) {
                // Away before home for VoiceOver: first in the tree, and by
                // sort priority, which no test reads (BoxScoreWidthUITests).
                teamSection(side: .away, bs: bs)
                    .accessibilityElement(children: .contain)
                    .accessibilitySortPriority(2)
                    .accessibilityIdentifier("boxscore.team.away")
                teamSection(side: .home, bs: bs)
                    .accessibilityElement(children: .contain)
                    .accessibilitySortPriority(1)
                    .accessibilityIdentifier("boxscore.team.home")
            }
            .accessibilityElement(children: .contain)
        } else {
            VStack(spacing: 16) {
                teamPicker(bs: bs)
                teamSection(side: currentSide, bs: bs)
            }
        }
    }

    /// Team Stats and Game Leaders after the tables: stacked, or side by side
    /// when wide. One layout whose axis changes (`AnyLayout`), so the
    /// cards keep their identity — and Game Leaders its expanded state — across
    /// the change.
    private func statsAndLeadersBlock(bs: BoxScoreResponse, stats: TeamStats?, leaders: GameLeaders?) -> some View {
        let wide = layoutMode == .wide
        let layout = wide
            ? AnyLayout(HStackLayout(alignment: .top, spacing: BoxScoreLayout.cardSpacing))
            : AnyLayout(VStackLayout(spacing: 16))
        return layout {
            // Team Stats, live and final. The server picks the rows (none before
            // the first plate appearance, so no card).
            if let stats {
                TeamStatsCard(stats: stats,
                              awayAbbr: teamAbbr(bs.teams.away.team),
                              homeAbbr: teamAbbr(bs.teams.home.team))
                    .frame(maxWidth: wide ? .infinity : nil, alignment: .top)
            }
            // A block rather than a column, so it competes for vertical room
            // only — the tables' widths are untouched. Absent, not empty,
            // whenever the feed carries no tracked measurements: every game
            // before 2015 (which ships no plate appearances at all) and any
            // modern game whose feed failed.
            if let leaders {
                let sides: (away: GameLeaders?, home: GameLeaders?) = isLiveNow ? (nil, nil) : gameLeadersByTeam(bs: bs)
                GameLeadersCard(
                    leaders:   leaders,
                    away:      sides.away,
                    home:      sides.home,
                    awayAbbr:  teamAbbr(bs.teams.away.team),
                    homeAbbr:  teamAbbr(bs.teams.home.team),
                    sentences: GameLeaders.sentences(
                        plays: vm.plays,
                        plateAppearances: vm.plateAppearances,
                    ),
                    pitchRows: GameLeaders.pitchRows(
                        plays: vm.plays,
                        plateAppearances: vm.plateAppearances,
                    ),
                    isLive:      isLiveNow,
                    streamPlays: isLiveNow ? vm.plays : [],
                )
                .frame(maxWidth: wide ? .infinity : nil, alignment: .top)
            }
        }
    }

    /// ⚠️ LIVE, THE SERVER'S TOP 3; AT THE FINAL, THE FULL TEN BUILT HERE.
    /// Live, the snapshot's contact blocks carry no pitch speeds, so the server
    /// ranks the board (`game_leaders_live.py`) from completed at-bats only,
    /// three rows per category, and never withdraws a row — an event leaves only
    /// when a better one passes it, never because its plate appearance is missing
    /// from a later feed. (The rows once read as the feed dropping one are
    /// automatic intentional walks, which balldontlie never writes and which carry
    /// no pitch.) Replayed on ten finished games that is ~17 changes a game
    /// after it fills; ten rows here, live, were ~30, the tenth turning over
    /// constantly (the 33 and 22 measured on 5059936 and 5059818). Both sides
    /// break ties to the earlier event, so the last live top 3 and the final's
    /// agree when nothing is missing.
    private func leadersBoard(bs: BoxScoreResponse) -> GameLeaders? {
        GameLeadersCard.board(
            isLive: isLiveNow,
            live:   { vm.liveLeaders.flatMap { GameLeaders.live($0, contactPAs: vm.plateAppearances) } },
            build:  { gameLeaders(bs: bs) },
        )
    }

    private func teamPicker(bs: BoxScoreResponse) -> some View {
        Picker(
            "Team",
            selection: Binding(
                get: { currentSide },
                set: { selectedSide = $0 }
            )
        ) {
            Text(bs.teams.away.team.name).tag(TeamSide.away)
            Text(bs.teams.home.team.name).tag(TeamSide.home)
        }
        .pickerStyle(.segmented)
    }

    /// Resolve a BDL player id to a display name and the team he
    /// appeared for, from the `/stats` rows already loaded. Every id the
    /// plate-appearance feed mentions is covered by that payload, so
    /// this needs no additional fetch.
    private func leaderIdentity(bs: BoxScoreResponse) -> (Int) -> (name: String, teamId: Int)? {
        var table: [Int: (name: String, teamId: Int)] = [:]
        // A Retrosheet-boxed game's players carry MLBAM ids and team id 0; the
        // feed's are balldontlie's, so name them from balldontlie's own rows.
        if !vm.providerStats.isEmpty {
            for s in vm.providerStats {
                if let teamId = s.team?.id { table[s.player.id] = (s.player.fullName, teamId) }
            }
            return { table[$0] }
        }
        for side in [bs.teams.away, bs.teams.home] {
            let teamId = side.team.id
            for p in side.players.values {
                table[p.person.id] = (p.person.fullName, teamId)
            }
        }
        return { table[$0] }
    }

    private func gameLeaders(bs: BoxScoreResponse) -> GameLeaders? {
        GameLeaders.build(
            plateAppearances: vm.plateAppearances,
            nameAndTeam: leaderIdentity(bs: bs),
        )
    }

    private func gameLeadersByTeam(bs: BoxScoreResponse) -> (away: GameLeaders?, home: GameLeaders?) {
        // balldontlie's team ids, which a Retrosheet-boxed game's box score
        // doesn't carry; the slate attached them with the provider id.
        let provider = !vm.providerStats.isEmpty
        return GameLeaders.byTeam(
            plateAppearances: vm.plateAppearances,
            awayTeamId: provider ? (vm.game.bdlAwayTeamId ?? 0) : bs.teams.away.team.id,
            homeTeamId: provider ? (vm.game.bdlHomeTeamId ?? 0) : bs.teams.home.team.id,
            nameAndTeam: leaderIdentity(bs: bs),
        )
    }

    private func teamSection(side: TeamSide, bs: BoxScoreResponse) -> some View {
        let team = side == .away ? bs.teams.away : bs.teams.home
        let cols = tableColumns
        return VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                // Leads the club's full name, so 18pt against .headline.
                // Omitted rather than greyed, for the reason in `teamHeader`.
                if let code = lahmanCode(
                    for: team.team,
                    bdlTeamId: side == .away ? vm.game.bdlAwayTeamId : vm.game.bdlHomeTeamId) {
                    TeamColorSwatch(code: code)
                }
                Text(team.team.name).font(.headline).accessibilityAddTraits(.isHeader)
            }
            battingTable(team: team, cols: cols)
            pitchingTable(team: team, cols: showsPitchCounts(bs) ? cols : cols.withoutPitchCount())
        }
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { teamCardInner = $0 }
        .padding(.horizontal, 14)
        .padding(.vertical, 14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 16))
        .shadow(color: .black.opacity(0.06), radius: 8, x: 0, y: 3)
    }

    @ViewBuilder
    private func battingTable(team: BoxScoreTeam, cols: BoxTableColumns) -> some View {
        let rows = team.batters.compactMap { id -> BoxPlayer? in
            team.players["ID\(id)"]
        }.filter { $0.stats?.batting?.atBats != nil || ($0.stats?.batting?.baseOnBalls ?? 0) > 0 }
        let tint = markerTint(for: team)
        // Live-feed batter id is BDL-keyed; lineup row ids
        // (`p.person.id`) are also BDL-keyed (see Scores.swift
        // synth), so a direct equality match in `battingRow` lands
        // on the active hitter. Only meaningful while the game is
        // live — when nil, every row falls through to the default
        // (non-highlighted) branch.
        let currentBatterId = vm.live?.liveData.linescore?.offense?.batter?.id

        // ASK AT THE TOP WHETHER TO DRAW THIS AT ALL.
        //
        // THE PATTERN, three times this week: a container is committed on the
        // assumption that its collection is non-empty, and the emptiness is
        // then handled one level too deep. A heading and a row of column names
        // over nothing does not read as "never recorded" — it reads as a screen
        // that failed to load. The same fault produced a silently empty rate, a
        // clipped awards chip, and the pitching table's bare header on a
        // pre-1910 game.
        //
        // The tell is visible in what this code used to be: the guard sat on
        // the TOTALS row at the foot. The author already knew `rows` could be
        // empty and asked the question a level below where the answer mattered.
        //
        // THE RIGHT SHAPE IS `notableBlock`, a few screens down: it guards the
        // whole block AND each line inside it, so a side with a double and no
        // triple prints one line and not an empty second. Read it beside this.
        if rows.isEmpty {
            VStack(alignment: .leading, spacing: 4) {
                Text("BATTING").font(.caption.weight(.bold)).foregroundStyle(.secondary).accessibilityAddTraits(.isHeader)
                Text("Not recorded for this game.")
                    .font(.caption).foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        } else {
        VStack(alignment: .leading, spacing: 4) {
            Text("BATTING").font(.caption.weight(.bold)).foregroundStyle(.secondary).accessibilityAddTraits(.isHeader)
            if typeSize.isAccessibilitySize {
                LargeTextStatTable(rows: rows.map { largeBattingRow($0, tint: tint, currentBatterId: currentBatterId) }
                                         + [largeBattingTotals(rows)])
            } else {
            ScrollView(.horizontal, showsIndicators: false) {
                VStack(alignment: .leading, spacing: 2) {
                    battingHeader(cols).accessibilityHidden(true)
                    Divider().opacity(0.4)
                    ForEach(rows, id: \.person.id) { player in
                        battingRow(
                            player, tint: tint, currentBatterId: currentBatterId, cols: cols,
                        )
                    }
                    Divider().opacity(0.6)
                    battingTotalsRow(rows: rows, cols: cols)
                        .spokenRow("Totals", largeBattingTotals(rows).spoken)
                }
            }
            }
            notableBlock(rows: rows)
        }
        }
    }

    /// The current-batter marker's colour for a `BoxScoreTeam`: the club's
    /// colour, moved just far enough to read against its row in this colour
    /// scheme (`TeamColors.marker`). Matches by team
    /// abbreviation against the game's away/home sides — the box-
    /// score's MLBAM `team.id` ships as 0 on the BDL-synthesized
    /// shape, so an id comparison would never resolve. Once a side
    /// is identified, we bridge through `bdl{Away,Home}TeamId` →
    /// Lahman → `TeamColors`. Falls back to `.accentColor` whenever
    /// any hop misses (no abbreviation on the payload, an unmapped
    /// BDL id, or a Lahman gap for a relocated franchise).
    private func markerTint(for team: BoxScoreTeam) -> Color {
        guard let abbr = team.team.abbreviation?.uppercased(),
              !abbr.isEmpty else {
            return .accentColor
        }
        let bdlId: Int?
        if vm.game.teams.away.team.abbreviation?.uppercased() == abbr {
            bdlId = vm.game.bdlAwayTeamId
        } else if vm.game.teams.home.team.abbreviation?.uppercased() == abbr {
            bdlId = vm.game.bdlHomeTeamId
        } else {
            bdlId = nil
        }
        guard let bdlId, let lahman = bdlToLahmanTeamId[bdlId] else {
            return .accentColor
        }
        return TeamColors.marker(for: lahman, dark: colorScheme == .dark) ?? .accentColor
    }

    /// Team totals row anchoring the bottom of the batting table.
    /// Counting-only — AVG and OPS are intentionally left "—".
    /// A "team AVG" from row totals is rarely the number you want
    /// (it weights the leadoff hitter's 5 PAs the same as the 9-hole
    /// hitter's 4), and team OPS needs OBP/SLG components the
    /// table's compact columns don't surface.
    private func battingTotalsRow(rows: [BoxPlayer], cols: BoxTableColumns) -> some View {
        let (AB, R, H, RBI, BB, SO) = Self.battingTotals(rows)
        return HStack(spacing: 0) {
            Text("Totals")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
                .frame(width: cols.name, alignment: .leading)
            totalsCell(AB,  width: cols.batting.ab)
            totalsCell(R,   width: cols.batting.r)
            totalsCell(H,   width: cols.batting.h)
            totalsCell(RBI, width: cols.batting.rbi)
            totalsCell(BB,  width: cols.batting.bb)
            totalsCell(SO,  width: cols.batting.so)
            // AVG / OPS deliberately blank — a row-sum team rate
            // weights every PA equally and rarely matches expectations.
            Text("")
                .frame(width: cols.batting.avg, alignment: .trailing)
            Text("")
                .frame(width: cols.batting.ops, alignment: .trailing)
        }
        .padding(.vertical, 2)
    }

    private static func battingTotals(_ rows: [BoxPlayer]) -> (Int, Int, Int, Int?, Int, Int?) {
        var AB = 0, R = 0, H = 0, BB = 0
        var RBI: Int? = 0, SO: Int? = 0     // nil when a line's wasn't recorded (many 1898-1915 games)
        for p in rows {
            guard let b = p.stats?.batting else { continue }
            AB  += b.atBats      ?? 0
            R   += b.runs        ?? 0
            H   += b.hits        ?? 0
            RBI = UnknownRule.plus(RBI, b.rbi)
            BB  += b.baseOnBalls ?? 0
            SO  = UnknownRule.plus(SO, b.strikeOuts)
        }
        return (AB, R, H, RBI, BB, SO)
    }

    private static func pitchingTotals(_ rows: [BoxPlayer]) -> (String, Int, Int, Int?, Int, Int, Int?) {
        var ipDec: Double = 0
        var H = 0, R = 0, BB = 0, SO = 0
        var ER: Int? = 0     // nil when a line's wasn't recorded (most 1903-1909 games)
        var pcTotal = 0
        var pcAny = false
        for p in rows {
            guard let pit = p.stats?.pitching else { continue }
            ipDec += Self.ipStringToDecimal(pit.inningsPitched)
            H  += pit.hits        ?? 0
            R  += pit.runs        ?? 0
            ER = UnknownRule.plus(ER, pit.earnedRuns)
            BB += pit.baseOnBalls ?? 0
            SO += pit.strikeOuts  ?? 0
            if let pc = pit.pitchCount { pcAny = true; pcTotal += pc }
        }
        return (decimalIPToBaseball(ipDec), H, R, ER, BB, SO, pcAny ? pcTotal : nil)
    }

    // MARK: The tables at the accessibility text sizes (`LargeTextStatTable`)

    private func largeBattingRow(_ p: BoxPlayer, tint: Color, currentBatterId: Int?) -> LargeTextStatTable.Row {
        let b = p.stats?.batting
        let current = currentBatterId != nil && p.person.id == currentBatterId
        return .init(id: p.person.id, name: shortName(p.person.fullName), detail: p.position?.abbreviation,
                     cells: [("AB", cellValue(b?.atBats)), ("R", cellValue(b?.runs)), ("H", cellValue(b?.hits)),
                             ("RBI", cellValue(b?.rbi)), ("BB", cellValue(b?.baseOnBalls)),
                             ("SO", cellValue(b?.strikeOuts)),
                             ("AVG", p.seasonStats?.batting?.avg ?? "—"), ("OPS", p.seasonStats?.batting?.ops ?? "—")],
                     indented: Self.substitutionDepth(p) > 0, highlight: current ? tint : nil,
                     onTap: { tapPlayer(id: p.person.id, name: p.person.fullName, isPitcher: false) })
    }

    private func largeBattingTotals(_ rows: [BoxPlayer]) -> LargeTextStatTable.Row {
        let (AB, R, H, RBI, BB, SO) = Self.battingTotals(rows)
        return .init(id: -1, name: "Totals", detail: nil,
                     cells: [("AB", "\(AB)"), ("R", "\(R)"), ("H", "\(H)"), ("RBI", cellValue(RBI)),
                             ("BB", "\(BB)"), ("SO", cellValue(SO))])
    }

    private func largePitchingRow(_ p: BoxPlayer, pitchCount: Bool) -> LargeTextStatTable.Row {
        let g = p.stats?.pitching
        return .init(id: p.person.id, name: shortName(p.person.fullName), detail: pitcherDecisionTag(for: p),
                     cells: [("IP", Self.formatPitcherIP(g?.inningsPitched)), ("H", cellValue(g?.hits)),
                             ("R", cellValue(g?.runs)), ("ER", cellValue(g?.earnedRuns)),
                             ("BB", cellValue(g?.baseOnBalls)), ("SO", cellValue(g?.strikeOuts)),
                             ("ERA", p.seasonStats?.pitching?.era ?? "—")]
                         + (pitchCount ? [("PC", cellValue(g?.pitchCount))] : []),
                     onTap: { tapPlayer(id: p.person.id, name: p.person.fullName, isPitcher: true) })
    }

    private func largePitchingTotals(_ rows: [BoxPlayer], pitchCount: Bool) -> LargeTextStatTable.Row {
        let (ip, H, R, ER, BB, SO, pitches) = Self.pitchingTotals(rows)
        return .init(id: -1, name: "Totals", detail: nil,
                     cells: [("IP", ip), ("H", "\(H)"), ("R", "\(R)"), ("ER", cellValue(ER)),
                             ("BB", "\(BB)"), ("SO", "\(SO)"), ("ERA", "")]
                         + (pitchCount ? [("PC", cellValue(pitches))] : []))
    }

    /// The batting and pitching name column (shared, so IP sits under AB). 110pt
    /// fits a short name with its position, but not with the current batter's
    /// marker beside it: "M. Murakami 1B" truncated on iPad on 2026-10-08, where
    /// text rounds to a 2x pixel grid, and a name like "J. Cronenworth 2B" would
    /// on any device. Where the card has room — 406pt inside, so not a phone held
    /// upright (iPhone 17: 342, Pro Max: 380) — it takes 30pt more. The compact
    /// layout's rule; the wider ones start from 140 (`BoxScoreLayout.nameColumn`).
    static func nameColumnWidth(forCardInner inner: CGFloat) -> CGFloat {
        inner >= 406 ? 140 : 110
    }

    /// The batting and pitching columns (`BoxScoreLayout.swift`). Kept in one
    /// place so header, rows and totals stay aligned. Compact — a phone held
    /// upright, or anything under `BoxScoreLayout.compactBelow` — the fixed
    /// widths that clear a phone's ~342pt card with OPS in view, exactly as
    /// before. Otherwise the same columns at the current text size, from a 140pt
    /// name, widened to fill the card. Only ever wider, in every mode.
    private var tableColumns: BoxTableColumns {
        guard layoutMode != .compact else {
            return BoxTableColumns(name: Self.nameColumnWidth(forCardInner: teamCardInner))
        }
        return .fitted(to: teamCardInner, name: BoxScoreLayout.nameColumn,
                       textScale: BoxScoreLayout.textScale(typeSize))
    }

    /// Whether the pitching tables have a PC column. Pitches weren't counted in
    /// most old games, and there it was a column of dashes. One answer for both
    /// clubs, so their tables match. A balldontlie game always has it: a live
    /// game's counts arrive after its names.
    private func showsPitchCounts(_ bs: BoxScoreResponse) -> Bool {
        guard vm.game.usesRetrosheetBoxScore else { return true }
        return [bs.teams.away, bs.teams.home].contains { team in
            team.players.values.contains { $0.stats?.pitching?.pitchCount != nil }
        }
    }

    /// The linescore's columns, on the same terms as `tableColumns`.
    private func linescoreColumns(innings: Int) -> LinescoreColumns {
        guard layoutMode != .compact else { return LinescoreColumns() }
        return .fitted(to: linescoreInner, innings: innings, textScale: BoxScoreLayout.textScale(typeSize))
    }

    /// What an empty pitching section says. Before the final it is simply too
    /// early — in the top of the 1st the batting side hasn't pitched — so it
    /// mustn't read as a gap in the record; a finished game with no pitching line
    /// (a few hundred before 1910) still says so.
    static func emptyPitchingNote(gameFinished: Bool) -> String {
        gameFinished ? "Not recorded for this game." : "No pitching yet."
    }

    private func battingHeader(_ cols: BoxTableColumns) -> some View {
        HStack(spacing: 0) {
            Text("").frame(width: cols.name, alignment: .leading)
            battingHeaderCell("AB",  width: cols.batting.ab)
            battingHeaderCell("R",   width: cols.batting.r)
            battingHeaderCell("H",   width: cols.batting.h)
            battingHeaderCell("RBI", width: cols.batting.rbi)
            battingHeaderCell("BB",  width: cols.batting.bb)
            battingHeaderCell("SO",  width: cols.batting.so)
            battingHeaderCell("AVG", width: cols.batting.avg)
            battingHeaderCell("OPS", width: cols.batting.ops)
        }
    }

    private func battingHeaderCell(_ label: String, width: CGFloat) -> some View {
        Text(label)
            .font(.caption2.weight(.bold))
            .foregroundStyle(.secondary)
            .frame(width: width, alignment: .trailing)
            .monospacedDigit()
    }

    private func battingRow(
        _ p: BoxPlayer, tint: Color, currentBatterId: Int?, cols: BoxTableColumns,
    ) -> some View {
        let b = p.stats?.batting
        let avg = p.seasonStats?.batting?.avg ?? "—"
        let ops = p.seasonStats?.batting?.ops ?? "—"
        let isCurrent = currentBatterId != nil && p.person.id == currentBatterId
        return Button { tapPlayer(id: p.person.id, name: p.person.fullName, isPitcher: false) } label: {
            HStack(spacing: 0) {
                HStack(spacing: 4) {
                    if isCurrent {
                        Image(systemName: "figure.baseball")
                            .font(.caption2)
                            .foregroundStyle(tint)
                    }
                    playerLabel(p, isPitcher: false)
                        .padding(.leading, Self.substitutionDepth(p) > 0 ? 12 : 0)
                }
                .frame(width: cols.name, alignment: .leading)
                cell(b?.atBats,      width: cols.batting.ab)
                cell(b?.runs,        width: cols.batting.r)
                cell(b?.hits,        width: cols.batting.h)
                cell(b?.rbi,         width: cols.batting.rbi)
                cell(b?.baseOnBalls, width: cols.batting.bb)
                cell(b?.strikeOuts,  width: cols.batting.so)
                Text(avg)
                    .font(.caption)
                    .monospacedDigit()
                    .lineLimit(1)
                    .frame(width: cols.batting.avg, alignment: .trailing)
                // AVG never exceeds .999 (".399" / ".305" — 4 chars
                // with the dropped leading zero), so no scaling. OPS
                // can break 1.000 (".850" → "1.023" — 5 chars), so
                // we shrink only the 1.xxx case — keeps sub-1.000
                // values rendering at full size next to AVG.
                Text(ops)
                    .font(.caption)
                    .monospacedDigit()
                    .lineLimit(1)
                    .minimumScaleFactor(ops.hasPrefix("1.") ? 0.85 : 1.0)
                    .frame(width: cols.batting.ops, alignment: .trailing)
            }
            .padding(.vertical, 2)
            .bold(isCurrent)
            .background(
                isCurrent ? tint.opacity(TeamColors.markerWash) : Color.clear,
                in: RoundedRectangle(cornerRadius: 6),
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .spokenLabel([p.person.fullName, p.position?.abbreviation, isCurrent ? "now batting" : nil].compactMap { $0 }.joined(separator: ", "),
                     largeBattingRow(p, tint: tint, currentBatterId: nil).spoken)
    }

    /// "Notable" highlights below the batting table — 2B / 3B / HR
    /// per category, only rendered when at least one batter on the
    /// team logged the outcome this game. Season totals come from
    /// `seasonStats.batting.{doubles,triples,homeRuns}` so the line
    /// reads as "Acuña Jr. (12)" — the parenthetical year-to-date
    /// count gives the user instant context without leaving the
    /// box score. Multiple players with the same outcome are
    /// comma-joined, ordered by their batting-order appearance.
    @ViewBuilder
    private func notableBlock(rows: [BoxPlayer]) -> some View {
        let doubles  = rows.filter { ($0.stats?.batting?.doubles  ?? 0) > 0 }
        let triples  = rows.filter { ($0.stats?.batting?.triples  ?? 0) > 0 }
        let homeRuns = rows.filter { ($0.stats?.batting?.homeRuns ?? 0) > 0 }
        if !doubles.isEmpty || !triples.isEmpty || !homeRuns.isEmpty {
            VStack(alignment: .leading, spacing: 2) {
                if !doubles.isEmpty {
                    notableLine(label: "2B", players: doubles, totalKey: \.doubles)
                }
                if !triples.isEmpty {
                    notableLine(label: "3B", players: triples, totalKey: \.triples)
                }
                if !homeRuns.isEmpty {
                    notableLine(label: "HR", players: homeRuns, totalKey: \.homeRuns)
                }
            }
            .padding(.top, 4)
        }
    }

    private func notableLine(
        label: String,
        players: [BoxPlayer],
        totalKey: KeyPath<BoxBatting, Int?>,
    ) -> some View {
        // Per-game `stats.batting.{…}` is just this game's count. It
        // doubles as a multi-occurrence prefix when > 1 ("Alvarez 2
        // (21)") so a 2-HR night stays visible at a glance — and it
        // is NOT added to any season figure below.
        //
        // The three branches mirror `ScoresView.hrSegments` exactly,
        // because the two lines render the same fact and disagreeing
        // is worse than either being briefly blank.
        let pieces: [String] = players.map { bp in
            let last = lastName(bp.person.fullName)
            let gameCount = bp.stats?.batting?[keyPath: totalKey] ?? 0
            let prefix = gameCount > 1 ? "\(last) \(gameCount)" : last
            // On a playoff game every total below is that POSTSEASON's —
            // the fetch asks for it, and a Retrosheet box score ships it.
            // Prefer the contextual total from
            // `/players/{id}/batter-stats-at-date` — counts gamelog
            // rows up to this game's date. Bump only when the game
            // is today AND the log hasn't absorbed today yet
            // (`includesToday=false`), mirroring the pitcher path.
            // "—" when the server flags the total unknown (`figure`).
            if let stats = vm.batterStatsAtDate[bp.person.id] {
                let total: BatterStatsAtDate.Total
                if      totalKey == \BoxBatting.homeRuns { total = .homeRuns }
                else if totalKey == \BoxBatting.doubles  { total = .doubles }
                else if totalKey == \BoxBatting.triples  { total = .triples }
                else                                     { return prefix }
                let bump = SeasonType.bump(gameCount, includesToday: stats.includesToday)
                return "\(prefix) (\(stats.figure(total, bump: bump)))"
            }
            // Historical: the contextual endpoint is never called for
            // these games — it resolves through BDL ids they never
            // had — so this branch is not a fallback here, it is the
            // only branch, and a dash would be permanent. The season
            // line our own service ships runs THROUGH this game, so
            // it already counts tonight's extra-base hits. Adding
            // them again said 22 for a man who had hit 21; that was
            // the fourth site making this mistake, and until the
            // service started shipping season `doubles` / `triples`
            // it only misread the HR line.
            if vm.game.usesRetrosheetBoxScore {
                guard let season = bp.seasonStats?.batting?[keyPath: totalKey] else {
                    return prefix
                }
                return "\(prefix) (\(season))"
            }
            // Modern: `batterStatsAtDate` is fetched and will land.
            // Show a dash rather than BDL's `/season_stats`
            // placeholder, which is a whole-season snapshot of
            // unknown cutoff — the flash of a wrong intermediate
            // value is worse than a brief dash.
            return "\(prefix) (—)"
        }
        return (Text("\(label): ").font(.caption2.weight(.bold))
                + Text(pieces.joined(separator: ", ")).font(.caption2))
            .foregroundStyle(.secondary)
            .lineLimit(typeSize.isAccessibilitySize ? nil : 2)
            .fixedSize(horizontal: false, vertical: true)
    }

    /// "Acuña Jr." — keep the last token of a hyphenated/multi-word
    /// surname (handles Vladimir Guerrero Jr., Ronald Acuña Jr.,
    /// J.D. Martinez). Mirrors the `lastName` helper used in the
    /// decisions row on Final game cards.
    private func lastName(_ full: String) -> String {
        full.split(separator: " ").last.map(String.init) ?? full
    }

    private func pitchingTable(team: BoxScoreTeam, cols: BoxTableColumns) -> some View {
        let rows = team.pitchers.compactMap { id -> BoxPlayer? in
            team.players["ID\(id)"]
        }
        return VStack(alignment: .leading, spacing: 4) {
            Text("PITCHING").font(.caption.weight(.bold)).foregroundStyle(.secondary).accessibilityAddTraits(.isHeader)
            if rows.isEmpty {
                // SAY IT, don't just stop. A few hundred games before 1910
                // record only one side's pitching, and rendering the column
                // headers over nothing reads as a failed load rather than as a
                // gap in the record — which is the blank-instead-of-absent
                // mistake this screen avoids everywhere else. Seen on
                // 1898-09-25 PIT @ CHN, where the home side has no pitching
                // line at all. Live or pre-game it is only too early.
                Text(Self.emptyPitchingNote(gameFinished: !isLiveNow && vm.game.phase == .final))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
            } else {
            if typeSize.isAccessibilitySize {
                let pc = cols.pitching.pc > 0
                LargeTextStatTable(rows: rows.map { largePitchingRow($0, pitchCount: pc) }
                                         + [largePitchingTotals(rows, pitchCount: pc)])
            } else {
            ScrollView(.horizontal, showsIndicators: false) {
                VStack(alignment: .leading, spacing: 2) {
                    pitchingHeader(cols).accessibilityHidden(true)
                    Divider().opacity(0.4)
                    ForEach(rows, id: \.person.id) { player in
                        pitchingRow(player, cols: cols)
                    }
                    Divider().opacity(0.6)
                    pitchingTotalsRow(rows: rows, cols: cols)
                        .spokenRow("Totals", largePitchingTotals(rows, pitchCount: cols.pitching.pc > 0).spoken)
                }
            }
            }
            }
        }
    }

    private func pitchingHeader(_ cols: BoxTableColumns) -> some View {
        HStack(spacing: 0) {
            Text("").frame(width: cols.name, alignment: .leading)
            pitchingHeaderCell("IP",  width: cols.pitching.ip)
            pitchingHeaderCell("H",   width: cols.pitching.h)
            pitchingHeaderCell("R",   width: cols.pitching.r)
            pitchingHeaderCell("ER",  width: cols.pitching.er)
            pitchingHeaderCell("BB",  width: cols.pitching.bb)
            pitchingHeaderCell("SO",  width: cols.pitching.so)
            pitchingHeaderCell("ERA", width: cols.pitching.era)
            if cols.pitching.pc > 0 { pitchingHeaderCell("PC", width: cols.pitching.pc) }
        }
    }

    private func pitchingHeaderCell(_ label: String, width: CGFloat) -> some View {
        Text(label)
            .font(.caption2.weight(.bold))
            .foregroundStyle(.secondary)
            .frame(width: width, alignment: .trailing)
            .monospacedDigit()
    }

    private func pitchingRow(_ p: BoxPlayer, cols: BoxTableColumns) -> some View {
        let pit = p.stats?.pitching
        let era = p.seasonStats?.pitching?.era ?? "—"
        let decisionTag = pitcherDecisionTag(for: p)
        return Button { tapPlayer(id: p.person.id, name: p.person.fullName, isPitcher: true) } label: {
            HStack(spacing: 0) {
                pitcherLabel(p, decisionTag: decisionTag)
                    .frame(width: cols.name, alignment: .leading)
                Text(Self.formatPitcherIP(pit?.inningsPitched))
                    .font(.caption).monospacedDigit()
                    .frame(width: cols.pitching.ip, alignment: .trailing)
                cell(pit?.hits,        width: cols.pitching.h)
                cell(pit?.runs,        width: cols.pitching.r)
                cell(pit?.earnedRuns,  width: cols.pitching.er)
                cell(pit?.baseOnBalls, width: cols.pitching.bb)
                cell(pit?.strikeOuts,  width: cols.pitching.so)
                Text(era).font(.caption).monospacedDigit()
                    .frame(width: cols.pitching.era, alignment: .trailing)
                if cols.pitching.pc > 0 { cell(pit?.pitchCount, width: cols.pitching.pc) }
            }
            .padding(.vertical, 2)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .spokenLabel([p.person.fullName, decisionTag.map(SpokenStats.decision)].compactMap { $0 }.joined(separator: ", "),
                     largePitchingRow(p, pitchCount: cols.pitching.pc > 0).spoken)
    }

    /// "5.2" → "5.2"; "1" → "1.0"; "" → "—". Box-score IPs lacking
    /// a decimal (zero-out outings, or BDL shipping a bare whole
    /// number) get a ".0" tacked on for visual consistency.
    private static func formatPitcherIP(_ s: String?) -> String {
        guard let s, !s.isEmpty else { return "—" }
        return s.contains(".") ? s : "\(s).0"
    }

    /// Pitcher name + position with the game decision tag inline:
    /// "C. Sale (W 8-3)" / "G. Cole (L 5-4)" / "K. Jansen (SV 12)".
    /// The decision flag (`stats.pitching.wins == 1` etc.) is on the
    /// per-game row; the season record (`seasonStats.pitching.wins`)
    /// rides along thanks to the field-aware merge in Scores.swift.
    private func pitcherLabel(_ p: BoxPlayer, decisionTag: String?) -> some View {
        HStack(spacing: 4) {
            Text(shortName(p.person.fullName))
                .font(.caption.weight(.medium))
                .lineLimit(1)
            if let tag = decisionTag {
                Text(tag)
                    .font(.caption2.weight(.bold))
                    .foregroundStyle(.secondary)
            }
        }
    }

    /// Returns "W 8-3" / "L 5-4" / "SV 12" when this pitcher earned
    /// today's decision; nil otherwise. Per-game decision flags
    /// (`stats.pitching.wins/losses/saves`) ship as 0/1 from BDL.
    ///
    /// `seasonStats.pitching` already includes this game's decision
    /// on both paths — our own service sums through the game, and
    /// BDL's per-game season line is post-game too — so the
    /// fallback below adds nothing to it. Only the contextual
    /// `pitcher-record-at-date` branch bumps, and only when that
    /// endpoint's scan has not yet absorbed today.
    private func pitcherDecisionTag(for p: BoxPlayer) -> String? {
        let game = p.stats?.pitching
        // On a playoff game the record is that POSTSEASON's, by both branches.
        // Prefer the contextual record from
        // `/players/{id}/pitcher-record-at-date` — that endpoint
        // counts gamelog rows up to and including this game's date,
        // so it always reflects the player's true post-game W-L-SV
        // regardless of whether BDL has absorbed today into its
        // season-stats snapshot. Falls through to the placeholder
        // when the resolve/fetch hasn't landed, which adds nothing.
        if let rec = vm.pitcherRecordsByBDL[p.person.id] {
            // Bump only when the game is today AND our log scan
            // didn't already absorb today's row. `includesToday`
            // tracks the latter; flip the bump off as soon as the
            // catch-up writes today's gamelog row so the displayed
            // record doesn't double-count this decision.
            // "—" in place of the record when the server flags it unknown.
            let bump = SeasonType.bump(1, includesToday: rec.includesToday)
            if (game?.wins ?? 0) > 0, let f = rec.figure(for: "W", bump: bump) {
                return "(W \(f))"
            }
            if (game?.losses ?? 0) > 0, let f = rec.figure(for: "L", bump: bump) {
                return "(L \(f))"
            }
            if (game?.saves ?? 0) > 0, let f = rec.figure(for: "SV", bump: bump) {
                return "(SV \(f))"
            }
            return nil
        }
        // NO BUMP. This branch reads `seasonStats`, and BOTH sources of it
        // already include the game being rendered: our own service sums
        // through it, and BDL's per-game season line is post-game too (a 2026
        // card shows .274/.808 — the figure through that date, not the
        // .270/.796 before it). Adding one printed the winner 13-4 where the
        // record was 12-4. The `pitcherRecordsByBDL` branch above still bumps,
        // because that endpoint is genuinely as-of-the-morning.
        // balldontlie's season line here is the REGULAR season's, so on its
        // playoff box score it would put "15-6" beside a postseason win: the
        // letter alone until the postseason record lands. A Retrosheet box
        // score's line is already that postseason's.
        let season = (vm.game.isRegularSeason || vm.game.usesRetrosheetBoxScore) ? p.seasonStats?.pitching : nil
        if (game?.wins ?? 0) > 0 {
            if let w = season?.wins, let l = season?.losses {
                return "(W \(w)-\(l))"
            }
            return "(W)"
        }
        if (game?.losses ?? 0) > 0 {
            if let w = season?.wins, let l = season?.losses {
                return "(L \(w)-\(l))"
            }
            return "(L)"
        }
        if (game?.saves ?? 0) > 0 {
            if let sv = season?.saves {
                return "(SV \(sv))"
            }
            return "(SV)"
        }
        return nil
    }

    /// Team totals row anchoring the bottom of the pitching table.
    /// Counting-only — ERA is intentionally left "—". A row-sum
    /// "team ERA" weights mop-up relief equally with the starter's
    /// 6 IP, which is misleading more often than it's useful.
    private func pitchingTotalsRow(rows: [BoxPlayer], cols: BoxTableColumns) -> some View {
        let (ip, H, R, ER, BB, SO, pitches) = Self.pitchingTotals(rows)
        return HStack(spacing: 0) {
            Text("Totals")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
                .frame(width: cols.name, alignment: .leading)
            Text(ip)
                .font(.caption.weight(.semibold))
                .monospacedDigit()
                .frame(width: cols.pitching.ip, alignment: .trailing)
            totalsCell(H,  width: cols.pitching.h)
            totalsCell(R,  width: cols.pitching.r)
            totalsCell(ER, width: cols.pitching.er)
            totalsCell(BB, width: cols.pitching.bb)
            totalsCell(SO, width: cols.pitching.so)
            // ERA deliberately blank — see batting-totals comment.
            Text("")
                .frame(width: cols.pitching.era, alignment: .trailing)
            if cols.pitching.pc > 0 {
                Text(pitches.map(String.init) ?? "—")
                    .font(.caption.weight(.semibold))
                    .monospacedDigit()
                    .frame(width: cols.pitching.pc, alignment: .trailing)
            }
        }
        .padding(.vertical, 2)
    }

    private func totalsCell(_ v: Int?, width: CGFloat) -> some View {
        Text(v.map(String.init) ?? "—")
            .font(.caption.weight(.semibold))
            .monospacedDigit()
            .frame(width: width, alignment: .trailing)
    }

    /// Parse baseball notation ("5.2" = 5⅔) to decimal (5.667).
    /// Empty / nil / unparseable → 0.
    private static func ipStringToDecimal(_ s: String?) -> Double {
        guard let s, !s.isEmpty else { return 0 }
        if let dot = s.firstIndex(of: ".") {
            let whole = Double(s[..<dot]) ?? 0
            let frac = Double(s[s.index(after: dot)...]) ?? 0
            return whole + frac / 3.0
        }
        return Double(s) ?? 0
    }

    /// Render a true-decimal IP back in baseball notation:
    /// 5.667 → "5.2", 9.0 → "9.0".
    private static func decimalIPToBaseball(_ d: Double) -> String {
        guard d > 0 else { return "0.0" }
        let whole = Int(d)
        let outs = Int(((d - Double(whole)) * 3).rounded())
        if outs >= 3 { return "\(whole + 1).0" }
        return "\(whole).\(outs)"
    }

    /// How deep in a batting slot's chain of substitutes this player sits —
    /// 0 for the man who started there, 1 for whoever replaced him, and so on.
    ///
    /// Read straight off `battingOrder`, which the service already ships in
    /// MLB's own form: slot * 100 + (seq - 1). So "300" is the third slot's
    /// starter and "301" the pinch hitter who batted for him. No new field and
    /// no schema change — the number was already there.
    ///
    /// This is the traditional box score's indent: a substitute is set in under
    /// the player he replaced rather than listed as a tenth and eleventh
    /// batter, so the nine slots stay readable as nine.
    static func substitutionDepth(_ p: BoxPlayer) -> Int {
        guard let raw = p.stats_battingOrder, let n = Int(raw), n > 0 else { return 0 }
        return n % 100
    }

    private func playerLabel(_ p: BoxPlayer, isPitcher: Bool) -> some View {
        HStack(spacing: 4) {
            Text(shortName(p.person.fullName))
                .font(.caption.weight(.medium))
                .lineLimit(1)
            if let pos = p.position?.abbreviation, !isPitcher {
                Text(pos)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
        }
    }

    private func cell(_ v: Int?, width: CGFloat = 28) -> some View {
        Text(v.map(String.init) ?? "—")
            .font(.caption)
            .monospacedDigit()
            .frame(width: width, alignment: .trailing)
    }

    /// Team abbreviation with a name-prefix fallback so the plays
    /// score line ("NYY 2, TOR 0") never reads "nil".
    private func teamAbbr(_ info: TeamInfo) -> String {
        vm.game.shortCode(info)
    }

    private func shortName(_ full: String) -> String {
        let parts = full.split(separator: " ")
        guard let first = parts.first, parts.count >= 2 else { return full }
        // `lastNameWithSuffix` handles the Jr./Sr./II/III/IV cases —
        // "Fernando Tatis Jr." → "Tatis Jr." rather than "Jr.".
        return "\(first.prefix(1)). \(lastNameWithSuffix(full))"
    }

    // MARK: - Navigation

    private func tapPlayer(id: Int, name: String, isPitcher: Bool) {
        // WHICH ID `id` IS DEPENDS ON WHO BUILT THE BOX SCORE, and that is the
        // whole of this branch. A BDL-synthesized `BoxScoreResponse` keys
        // players by BDL id, so it hops through `/players/by-bdl-id/{id}`. A
        // Retrosheet one keys them by MLBAM id, which the profile destination
        // wants anyway — so it goes straight to `/players/by-mlb-id/{id}` and
        // skips the hop.
        //
        // Sending a Retrosheet id down the BDL hop is what made these names
        // untappable: it either 404s or, worse, resolves whichever unrelated
        // player happens to hold that number in BDL's own id space.
        guard pendingPlayerLookup == nil else { return }
        pendingPlayerLookup = id
        navigationError = nil
        let fromOurTables = vm.game.usesRetrosheetBoxScore
        Task { @MainActor in
            let player = fromOurTables
                ? await vm.playerProfile(mlbId: id)
                : await vm.playerProfile(bdlId: id)
            pendingPlayerLookup = nil
            if let player {
                // Force the profile's default role to the table the
                // user tapped: a two-way player (Ohtani) tapped in the
                // batting lineup opens to batting, tapped in the
                // pitching table opens to pitching. by-bdl-id resolves
                // one canonical side per player, so without this every
                // tap would land on that single side. Mirrors how the
                // leaderboard path stamps `is_pitcher` per board.
                path.append(player.withIsPitcher(isPitcher))
                return
            }
            // 404 → player's bdl_id isn't mapped in our DB yet.
            // The mapping bootstrap walk is still extending into
            // historical rows; toast wording reflects that ("yet")
            // rather than implying permanent unavailability.
            navigationError = "\(name)'s profile isn't available yet."
            try? await Task.sleep(nanoseconds: 3_000_000_000)
            if navigationError != nil { navigationError = nil }
        }
    }

    private static let timeFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "h:mm a"
        return f
    }()
}
