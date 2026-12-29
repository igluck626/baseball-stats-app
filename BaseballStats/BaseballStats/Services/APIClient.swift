//
//  APIClient.swift
//  BaseballStats
//
//  Networking layer for the Railway-hosted FastAPI backend. Plain
//  URLSession + async/await — no third-party dependencies.
//

import Foundation

// MARK: - Errors

/// Errors surfaced to ViewModels. The backend returns 404 with a
/// `{"detail": "..."}` body for missing data, which we translate to
/// `.notFound` so callers can render an empty state instead of a crash.
enum APIError: Error, LocalizedError {
    case invalidURL
    case invalidResponse
    case notFound(String)
    /// HTTP 429 — the per-device or global daily question quota on /ask was
    /// hit. Carries a friendly, already-user-ready message so callers can
    /// surface it verbatim instead of an alarming "error".
    case rateLimited(String)
    case http(status: Int, message: String?)
    case decoding(underlying: Error)
    case transport(underlying: Error)

    var errorDescription: String? {
        switch self {
        case .invalidURL:
            return "Invalid request URL."
        case .invalidResponse:
            return "Server returned an unexpected response."
        case .notFound(let detail):
            return detail
        case .rateLimited(let message):
            return message
        case .http(let status, let message):
            return message ?? "Server error (\(status))."
        case .decoding(let err):
            return "Could not parse server response: \(err.localizedDescription)"
        case .transport(let err):
            return "Network error: \(err.localizedDescription)"
        }
    }
}

// MARK: - Client

final class APIClient {
    /// Shared instance — most callers use this. Inject a custom one in tests.
    static let shared = APIClient()

    /// Production backend on Railway. Hardcoded for now; once we add a
    /// staging environment we'll wire this through Info.plist or a build
    /// config.
    static let baseURL = URL(string: "https://baseball-stats-app-production-0ef1.up.railway.app")!

    private let session: URLSession
    private let decoder: JSONDecoder
    /// For payloads that embed balldontlie's own rows (`/teams/{id}/schedule`),
    /// which `BDLGame` reads with snake_case conversion, as BallDontLieClient does.
    private let snakeCaseDecoder: JSONDecoder

    init(session: URLSession = .shared) {
        self.session = session
        self.decoder = JSONDecoder()
        self.snakeCaseDecoder = JSONDecoder()
        snakeCaseDecoder.keyDecodingStrategy = .convertFromSnakeCase
    }

    // MARK: Endpoints

    /// `GET /players/search?name=...`. Returns an empty array on 404
    /// (the backend's "no matches" signal) so callers can treat empty
    /// results as a UI state rather than an error.
    func searchPlayers(name: String) async throws -> [PlayerSearchResult] {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count >= 2 else { return [] }

        let url = try buildURL(
            path: "/players/search",
            query: [URLQueryItem(name: "name", value: trimmed)]
        )

        do {
            let response: SearchResponseEnvelope = try await get(url)
            return response.results
        } catch APIError.notFound {
            return []
        }
    }

    /// `GET /players/heat?limit=N`. League-wide hot/cold leaders for the
    /// Search-tab discovery shelves — six lists (hot/cold × hitters/
    /// starters/relievers). The backend always returns the keys (empty when
    /// no heat is computed yet), so this never 404s.
    func getHeatLeaders(limit: Int = 12) async throws -> HeatLeadersResponse {
        let url = try buildURL(
            path: "/players/heat",
            query: [URLQueryItem(name: "limit", value: String(limit))]
        )
        // The Search landing waits on this answer before it shows anything.
        return try await get(url, timeout: 10)
    }

    /// `GET /news?team={lahmanCode}&limit=N`. Newest-first team news. Pass a
    /// Lahman team code to scope to one team, or nil for league-wide. The
    /// backend wraps the list in `{"articles": [...]}`.
    func getNews(team: String?, limit: Int = 15) async throws -> [NewsArticle] {
        var query = [URLQueryItem(name: "limit", value: String(limit))]
        if let team {
            query.append(URLQueryItem(name: "team", value: team))
        }
        let url = try buildURL(path: "/news", query: query)
        let response: NewsResponse = try await get(url)
        return response.articles
    }

    /// `GET /meta/coverage`. The newest season our own tables serve, so the
    /// client does not have to carry that boundary as a constant someone must
    /// remember to move. Returns nil on any failure; the caller keeps its
    /// fallback.
    func getRetrosheetLastSeason() async throws -> Int? {
        struct Coverage: Codable { let retrosheet_last_season: Int? }
        let url = try buildURL(path: "/meta/coverage")
        let payload: Coverage? = try await getOptional(url)
        return payload?.retrosheet_last_season
    }

    /// `GET /players/by-mlb-id/{id}`. Direct lookup by MLB Stats API id.
    /// Returns nil on 404 (no player by that id in our DB). Used by the
    /// Scores tab when the user taps a player in a box score — the
    /// live-feed names players by MLBAM id and we need to resolve to a
    /// `PlayerSearchResult` to drive `PlayerProfileView`.
    func getPlayerByMlbId(_ mlbId: Int) async throws -> PlayerSearchResult? {
        let url = try buildURL(path: "/players/by-mlb-id/\(mlbId)")
        return try await getOptional(url)
    }

    /// `GET /players/{id}/stats/current`. Returns nil on 404 — the player
    /// has no current-season batting line (e.g. retired, or pitcher-only).
    func getPlayerCurrentStats(playerId: Int) async throws -> PlayerCurrentStats? {
        let url = try buildURL(path: "/players/\(playerId)/stats/current")
        return try await getOptional(url)
    }

    /// `GET /players/{id}/batter-stats-at-date?game_date=YYYY-MM-DD`.
    /// Returns the batter's cumulative HR / 2B / 3B through (and
    /// including) `gameDate`, plus an `includes_today` signal the
    /// caller can use to decide whether to add today's just-hit
    /// counts on top. Same shape and motivation as the pitcher
    /// endpoint — point-in-time totals from our own game logs so
    /// notable-plays lines stay accurate even when BDL's season-stats
    /// snapshot is stale.
    func getBatterStatsAtDate(
        playerId: Int, gameDate: String, postseason: Bool = false, gameStart: Date? = nil,
    ) async throws -> BatterStatsAtDate? {
        let url = try buildURL(
            path: "/players/\(playerId)/batter-stats-at-date",
            query: Self.atDateQuery(gameDate: gameDate, postseason: postseason, gameStart: gameStart),
        )
        guard let resp: BatterStatsAtDateResponse = try await getOptional(url) else {
            return nil
        }
        return Self.batterStatsAtDate(resp)
    }

    /// The record-at-date query: the date, and on a playoff game
    /// `postseason=true` so the server counts that October's games — "2B:
    /// Rice (3)" is his postseason total there, not the regular season's.
    static func atDateQuery(gameDate: String, postseason: Bool, gameStart: Date? = nil) -> [URLQueryItem] {
        [URLQueryItem(name: "game_date", value: gameDate)]
            + (postseason ? [URLQueryItem(name: "postseason", value: "true")] : [])
            // The displayed game's start: in a doubleheader the server then counts only games
            // up to this one, so game 1's "(N)" and W-L don't include game 2.
            + (gameStart.map { [URLQueryItem(name: "game_start", value: ISO8601DateFormatter().string(from: $0))] } ?? [])
    }

    /// The response bytes → `BatterStatsAtDate`, the step the fetch takes —
    /// exposed so tests can run a real server response through it.
    static func batterStatsAtDate(from data: Data) throws -> BatterStatsAtDate {
        batterStatsAtDate(try JSONDecoder().decode(BatterStatsAtDateResponse.self, from: data))
    }

    private static func batterStatsAtDate(_ resp: BatterStatsAtDateResponse) -> BatterStatsAtDate {
        BatterStatsAtDate(
            homeRuns:      resp.home_runs,
            doubles:       resp.doubles,
            triples:       resp.triples,
            includesToday: resp.includes_today,
            gamelogRows:   resp.gamelog_rows ?? resp.gamelog_games,
            doublesUnknown: resp.doubles_unknown ?? false,
            triplesUnknown: resp.triples_unknown ?? false,
        )
    }

    /// `GET /players/{id}/pitcher-record-at-date?game_date=YYYY-MM-DD`.
    /// Returns the pitcher's cumulative W/L/SV through (and including)
    /// `gameDate`, counted from `pitching_gamelogs` for the season
    /// the date falls in. Used by the box-score and score-card views
    /// to render an accurate AS-OF record next to a decision pitcher,
    /// independent of any later games that may have updated BDL's
    /// season-stats snapshot.
    func getPitcherRecordAtDate(
        playerId: Int, gameDate: String, postseason: Bool = false, gameStart: Date? = nil,
    ) async throws -> PitcherRecord? {
        let url = try buildURL(
            path: "/players/\(playerId)/pitcher-record-at-date",
            query: Self.atDateQuery(gameDate: gameDate, postseason: postseason, gameStart: gameStart),
        )
        guard let resp: PitcherRecordResponse = try await getOptional(url) else {
            return nil
        }
        return Self.pitcherRecord(resp)
    }

    /// The response bytes → `PitcherRecord`, the step the fetch takes —
    /// exposed so tests can run a real server response through it.
    static func pitcherRecord(from data: Data) throws -> PitcherRecord {
        pitcherRecord(try JSONDecoder().decode(PitcherRecordResponse.self, from: data))
    }

    private static func pitcherRecord(_ resp: PitcherRecordResponse) -> PitcherRecord {
        PitcherRecord(
            wins:          resp.wins,
            losses:        resp.losses,
            saves:         resp.saves,
            includesToday: resp.includes_today,
            gamelogRows:   resp.gamelog_rows ?? resp.gamelog_games,
            winsUnknown:   resp.wins_unknown ?? false,
            lossesUnknown: resp.losses_unknown ?? false,
            savesUnknown:  resp.saves_unknown ?? false,
        )
    }

    /// `GET /players/{id}/stats/career`. Returns nil on 404.
    func getPlayerCareerStats(playerId: Int) async throws -> PlayerCareerStats? {
        let url = try buildURL(path: "/players/\(playerId)/stats/career")
        return try await getOptional(url)
    }

    /// `GET /teams/season-stats?season=` — every club's season totals with MLB
    /// ranks, Run differential included, for the team page's Season Stats card.
    func getTeamSeasonStats(season: Int) async throws -> TeamSeasonStatsResponse {
        let url = try buildURL(path: "/teams/season-stats",
                               query: [URLQueryItem(name: "season", value: String(season))])
        return try await get(url, using: snakeCaseDecoder)
    }

    /// `GET /players/{id}/season-teams` — each traded season's clubs, for the
    /// career table's "All teams" row and the club rows under it. nil on 404
    /// (an older backend without the endpoint: the table reads as before).
    func getSeasonTeams(playerId: Int) async throws -> SeasonTeamsResponse? {
        let url = try buildURL(path: "/players/\(playerId)/season-teams")
        return try await getOptional(url)
    }

    /// `GET /players/{id}/pitching/current`. Returns nil on 404 — the
    /// player has no current-season pitching line (the common case for
    /// position players).
    func getPitcherCurrentStats(playerId: Int) async throws -> PitcherCurrentStats? {
        let url = try buildURL(path: "/players/\(playerId)/pitching/current")
        return try await getOptional(url)
    }

    /// `GET /players/{id}/pitching/career`. Returns nil on 404.
    func getPitcherCareerStats(playerId: Int) async throws -> PitcherCareerStats? {
        let url = try buildURL(path: "/players/\(playerId)/pitching/career")
        return try await getOptional(url)
    }

    /// `GET /games/by-date?date=yyyy-MM-dd` — the slate for a day BDL cannot
    /// serve, derived from our own game logs.
    ///
    /// BDL's game coverage floors at season 2000; our `batting_gamelogs` reach
    /// 1898. The payload is deliberately in `Game`'s own shape so it decodes
    /// with the plain `JSONDecoder` this client already uses — no parallel
    /// model, no mapping layer to drift.
    func getHistoricalGames(date: Date) async throws -> [Game] {
        let url = try buildURL(
            path: "/games/by-date",
            query: [URLQueryItem(name: "date", value: Self.ymd.string(from: date))]
        )
        struct Envelope: Codable { let games: [Game] }
        let envelope: Envelope? = try await getOptional(url)
        return envelope?.games ?? []
    }

    /// `GET /games/records?date=` — each side's record entering and after every
    /// regular-season game on `date`, keyed by the cards' `gamePk`. A failure is
    /// the caller's to absorb: the cards simply print no "(W-L)".
    func getGameRecords(date: Date) async throws -> [Int: GameRecordEntry] {
        let url = try buildURL(
            path: "/games/records",
            query: [URLQueryItem(name: "date", value: Self.ymd.string(from: date))]
        )
        let response: GameRecordsResponse = try await get(url)
        return Dictionary(response.games.map { ($0.gamePk, $0) }, uniquingKeysWith: { a, _ in a })
    }

    /// `GET /games/{pk}/historical-boxscore` — batting and pitching lines for a
    /// game older than BDL's coverage, assembled from our own game logs.
    ///
    /// Returns `BoxScoreResponse`'s exact shape plus two fields the live path
    /// has no need of: the Retrosheet key it decoded, and `batterOrdering`.
    /// That last one exists so the CLIENT can say how the batters are sorted
    /// rather than let a reader assume a lineup — the game logs record no
    /// batting order at all, so they come back alphabetically.
    func getHistoricalBoxScore(gamePk: Int) async throws -> HistoricalBoxScore? {
        let url = try buildURL(path: "/games/\(gamePk)/historical-boxscore")
        return try await getOptional(url)
    }

    /// `GET /games/{pk}/historical-plays` — a past postseason game's plays,
    /// translated from Retrosheet, in balldontlie's /plays shape (snake case,
    /// `{"data": [...]}`) so they decode as `BDLPlay`. nil on 404.
    func getHistoricalPlays(gamePk: Int) async throws -> [BDLPlay]? {
        let url = try buildURL(path: "/games/\(gamePk)/historical-plays")
        do {
            let envelope: BDLDataEnvelope<BDLPlay> = try await get(url, using: snakeCaseDecoder)
            return envelope.data
        } catch APIError.notFound {
            return nil
        }
    }

    /// `yyyy-MM-dd` in the LOCAL timezone, matching
    /// `ScoresViewModel.scheduleDateFormatter` — because `selectedDate` is a
    /// LOCAL midnight and the whole date strip keys on local days.
    ///
    /// This read UTC when the historical slate first shipped, which was right
    /// only by accident: west of Greenwich, local midnight falls on the same
    /// UTC day, so a US user saw the right games. East of it the same instant
    /// is the PREVIOUS UTC day, so every historical date would have been
    /// fetched one day early. Caught by asking for 1986-07-04 in the simulator
    /// and being shown July 3.
    private static let ymd: DateFormatter = {
        let f = DateFormatter()
        f.calendar   = Calendar(identifier: .gregorian)
        f.locale     = Locale(identifier: "en_US_POSIX")
        f.timeZone   = .current
        f.dateFormat = "yyyy-MM-dd"
        return f
    }()

    /// `GET /players/{id}/gamelogs/batting?season=...`. Returns nil on
    /// 404 (no batting logs cached for that season). The backend
    /// auto-fetches from the MLB Stats API on cache miss, so the first
    /// call for a given (player, season) can be slow.
    func getBattingGameLogs(playerId: Int, season: Int) async throws -> GameLogResponse? {
        let url = try buildURL(
            path: "/players/\(playerId)/gamelogs/batting",
            query: [URLQueryItem(name: "season", value: String(season))]
        )
        return try await getOptional(url)
    }

    /// `GET /players/{id}/gamelogs/pitching?season=...`. Returns nil on
    /// 404. Same auto-fetch caveat as `getBattingGameLogs`.
    func getPitchingGameLogs(playerId: Int, season: Int) async throws -> GameLogResponse? {
        let url = try buildURL(
            path: "/players/\(playerId)/gamelogs/pitching",
            query: [URLQueryItem(name: "season", value: String(season))]
        )
        return try await getOptional(url)
    }

    /// `GET /players/{id}/awards`. Returns nil on 404 (player has
    /// no award rows, no All-Star selections, and no vote-share
    /// rows — common for players who never finished in a vote).
    /// `GET /players/{id}/postseason` — per side, each season with its
    /// rounds and the career line, plus the current-season flags. Always a
    /// body; a side is null when the player has no postseason on it.
    func getPlayerPostseason(playerId: Int) async throws -> PlayerPostseason {
        let url = try buildURL(path: "/players/\(playerId)/postseason")
        return try await get(url)
    }

    /// `GET /season/phase?season=` — the season's Opening Day and last
    /// regular-season day (Eastern dates; null until the schedule exists).
    func getSeasonPhase(season: Int) async throws -> SeasonPhase {
        let url = try buildURL(path: "/season/phase",
                               query: [URLQueryItem(name: "season", value: String(season))])
        return try await get(url)
    }

    /// `GET /season/current` — the season the app calls "this season" (the latest with
    /// games played, never the calendar year). See `CurrentSeason`.
    func getCurrentSeason() async throws -> Int {
        struct Body: Codable { let season: Int }
        let body: Body = try await get(try buildURL(path: "/season/current"))
        return body.season
    }

    /// `GET /season/countdown` — the offseason countdown's next milestone, or
    /// every field null while a season is on.
    func getSeasonCountdown() async throws -> SeasonCountdown {
        try await get(try buildURL(path: "/season/countdown"))
    }

    /// `GET /players/{id}/postseason/gamelogs?season=` — one postseason's
    /// game lines per side, oldest first. Always a body; a side is null when
    /// he has no games on it that postseason.
    func getPlayerPostseasonGameLogs(playerId: Int, season: Int) async throws -> PostseasonGameLogs {
        let url = try buildURL(path: "/players/\(playerId)/postseason/gamelogs",
                               query: [URLQueryItem(name: "season", value: String(season))])
        return try await get(url)
    }

    func getPlayerAwards(playerId: Int) async throws -> PlayerAwardsResponse? {
        let url = try buildURL(path: "/players/\(playerId)/awards")
        return try await getOptional(url)
    }

    /// `GET /awards/voting?award=&year=&league=`. Returns nil on
    /// 404 (no voting results for that triple — possible for
    /// pre-1956 years before Lahman's share file has data).
    func getAwardVoting(
        award: String,
        year: Int,
        league: String
    ) async throws -> AwardVotingResponse? {
        let url = try buildURL(
            path: "/awards/voting",
            query: [
                URLQueryItem(name: "award", value: award),
                URLQueryItem(name: "year",  value: String(year)),
                URLQueryItem(name: "league", value: league),
            ]
        )
        return try await getOptional(url)
    }

    /// `GET /awards/available`. Enumerates which (award, year, league) voting
    /// combinations exist, grouped per award (newest year first), so the
    /// picker offers only valid choices. No params; the backend always returns
    /// a body (empty `awards` if the DB has none), so this never 404s.
    func getAwardsAvailable() async throws -> AwardsAvailableResponse {
        let url = try buildURL(path: "/awards/available")
        return try await get(url)
    }

    /// `GET /postseason/available`. Years that have postseason data, newest
    /// first — drives the Playoff History year picker. No params; always
    /// returns a body, so this never 404s.
    func getPostseasonAvailable() async throws -> PostseasonAvailableResponse {
        let url = try buildURL(path: "/postseason/available")
        return try await get(url)
    }

    /// `GET /postseason?year=YYYY`. Every postseason series that year, both
    /// leagues. Series come back sorted by `round_code` (not bracket order);
    /// the client assembles the bracket. An empty `series` is a valid response.
    func getPostseason(year: Int) async throws -> PostseasonYearResponse {
        let url = try buildURL(
            path: "/postseason",
            query: [URLQueryItem(name: "year", value: String(year))]
        )
        return try await get(url)
    }

    /// `GET /postseason/champions`. Every World Series result, newest year
    /// first, in one call — drives the Playoff History champions list. No
    /// params; always returns a body, so this never 404s.
    func getPostseasonChampions() async throws -> PostseasonChampionsResponse {
        let url = try buildURL(path: "/postseason/champions")
        return try await get(url)
    }

    /// `GET /live/games`. All currently-live MLB games as compact cards from
    /// the backend live proxy (shared cache, server-side BDL key). Empty list
    /// when nothing is live; always returns a body, so this never 404s.
    /// `GET /postseason/series?season=YYYY`. The current postseason's series
    /// state, one entry per series with each game's display line. A 503 means
    /// balldontlie was unavailable; callers hide the line.
    func getPostseasonSeries(season: Int) async throws -> PostseasonSeriesResponse {
        let url = try buildURL(
            path: "/postseason/series",
            query: [URLQueryItem(name: "season", value: String(season))]
        )
        return try await get(url)
    }

    /// `GET /postseason/bracket?season=YYYY` — the current format's bracket
    /// (2022 on) at any stage. 404 before 2022; 503 when balldontlie fails.
    func getPostseasonBracket(season: Int) async throws -> LiveBracket {
        let url = try buildURL(
            path: "/postseason/bracket",
            query: [URLQueryItem(name: "season", value: String(season))]
        )
        return try await get(url)
    }

    func getLiveGames() async throws -> LiveGamesResponse {
        let url = try buildURL(path: "/live/games")
        return try await get(url)
    }

    /// `GET /live/games/{id}`. The full unified live snapshot for one game —
    /// score, linescore, situation, plays, and per-player lines, all from ONE
    /// cached snapshot (consistency fix). Returns nil (404) when the game
    /// isn't currently live / not in the proxy cache.
    func getLiveGame(id gameId: Int) async throws -> LiveGameDetail? {
        let url = try buildURL(path: "/live/games/\(gameId)")
        return try await getOptional(url)
    }

    /// `GET /games/{bdl_id}/team-contact`. Each team's AVG, xBA and balls hit
    /// 95+ mph for a finished game, with the server's show decision. nil on 404
    /// (an older backend without the route).
    func getTeamContact(bdlGameId: Int) async throws -> TeamContact? {
        let url = try buildURL(path: "/games/\(bdlGameId)/team-contact")
        return try await getOptional(url)
    }

    /// `GET /teams/standings?year=...`. Returns nil on 404.
    func getStandings(year: Int) async throws -> StandingsResponse? {
        let url = try buildURL(
            path: "/teams/standings",
            query: [URLQueryItem(name: "year", value: String(year))]
        )
        return try await getOptional(url)
    }

    /// `GET /teams/{bdl_id}/schedule?season=` — a team's season of games, how
    /// the season stands and next season's opener (see `TeamScheduleResponse`).
    /// `fresh` skips a server copy older than ten seconds, for the live→final
    /// moment when the cached schedule still says "in progress".
    func getTeamSchedule(bdlTeamId: Int, season: Int, fresh: Bool = false) async throws -> TeamScheduleResponse {
        var query = [URLQueryItem(name: "season", value: String(season))]
        if fresh { query.append(URLQueryItem(name: "fresh", value: "true")) }
        let url = try buildURL(path: "/teams/\(bdlTeamId)/schedule", query: query)
        return try await get(url, using: snakeCaseDecoder)
    }

    /// `GET /teams/{bdl_id}/roster` — the active roster with each player's line
    /// for this team, and the injury list (see `TeamRosterResponse`).
    func getTeamRoster(bdlTeamId: Int) async throws -> TeamRosterResponse {
        let url = try buildURL(path: "/teams/\(bdlTeamId)/roster")
        return try await get(url)
    }

    /// `GET /teams/{team_id}/history`. Returns nil on 404 — happens
    /// only for codes the franchise-resolution can't map to any
    /// `team_seasons` row (extreme historical typos, etc.).
    func getTeamHistory(teamId: String) async throws -> TeamHistoryResponse? {
        let url = try buildURL(path: "/teams/\(teamId)/history")
        return try await getOptional(url)
    }

    /// `GET /teams/{team_id}/postseason`. Returns nil on 404. Empty
    /// `postseason` is a valid response for a franchise with no
    /// playoff appearances yet — the call still succeeds.
    func getTeamPostseason(teamId: String) async throws -> TeamPostseasonResponse? {
        let url = try buildURL(path: "/teams/\(teamId)/postseason")
        return try await getOptional(url)
    }

    /// `GET /teams/{team_id}/awards`. Returns nil on 404 (no franchise
    /// match). An empty `awards` array is a valid success response for
    /// a franchise with no major-award winners on record. Winners are
    /// grouped by award type (MVP / CY Young / ROY / Gold Glove /
    /// Silver Slugger), sorted year-desc within each group.
    func getTeamAwards(teamId: String) async throws -> TeamAwardsResponse? {
        let url = try buildURL(path: "/teams/\(teamId)/awards")
        return try await getOptional(url)
    }

    /// `GET /leaderboards?stat=&year=&player_type=&league=&team=`.
    /// Returns nil on 404 (e.g. a season with no qualifying rate-stat
    /// leaders). Sort order is decided server-side: ERA / WHIP
    /// ascending, everything else descending. Pass `league = nil` to
    /// combine both leagues; "AL" / "NL" filter server-side. Pass
    /// `team = nil` for all teams; otherwise a Lahman team code
    /// ("NYA" / "LAN" / "FLO" / …) — the backend expands historical
    /// variants ("FLO" → also "MIA", etc.).
    func getLeaderboard(
        stat: String,
        year: Int?,
        playerType: String,
        mode: String = "season",
        league: String? = nil,
        team: String? = nil,
        yearFrom: Int? = nil,
        yearTo: Int? = nil,
        limit: Int = 25
    ) async throws -> LeaderboardResponse? {
        var query: [URLQueryItem] = [
            URLQueryItem(name: "stat",        value: stat),
            URLQueryItem(name: "player_type", value: playerType),
            URLQueryItem(name: "mode",        value: mode),
            URLQueryItem(name: "limit",       value: String(limit)),
        ]
        // `year` is required only in season mode; we omit it in
        // all-time / career so the URL doesn't carry a value the
        // backend would silently ignore.
        if let year {
            query.append(URLQueryItem(name: "year", value: String(year)))
        }
        if let league {
            query.append(URLQueryItem(name: "league", value: league))
        }
        if let team {
            query.append(URLQueryItem(name: "team", value: team))
        }
        // Year-range floor + ceiling for the all-time / career
        // slider. Caller passes nil for either bound when it's at the
        // edge of the slider's bounds, keeping the URL clean.
        if let yearFrom {
            query.append(URLQueryItem(name: "year_from", value: String(yearFrom)))
        }
        if let yearTo {
            query.append(URLQueryItem(name: "year_to", value: String(yearTo)))
        }
        let url = try buildURL(path: "/leaderboards", query: query)
        return try await getOptional(url)
    }

    /// `POST /ask` — natural-language stats question. The question travels in
    /// the JSON body (`{"question": ...}`); every device sends a stable
    /// `X-Device-Id` header the backend uses for its per-device daily quota.
    ///
    /// The response is a single variable-shape object (`AskResponse`) with
    /// all-optional fields — declines, ambiguous names, and out-of-scope are
    /// returned as 200 with the relevant flag set, NOT as errors. Only
    /// transport failures, a 429 quota hit (`.rateLimited`), or a malformed
    /// body throw.
    ///
    /// `playerId` pins the question to a specific MLBAM id when the user taps
    /// a candidate from an ambiguous-name prompt. It's sent as a query param
    /// so the backend can honor it without changing the body contract; until
    /// the backend reads it, a re-ask simply resolves the name again.
    func ask(question: String, playerId: Int? = nil) async throws -> AskResponse {
        var query: [URLQueryItem] = []
        if let playerId {
            query.append(URLQueryItem(name: "player_id", value: String(playerId)))
        }
        let url = try buildURL(path: "/ask", query: query)
        return try await post(url, body: ["question": question])
    }

    // MARK: - Internals

    private func buildURL(path: String, query: [URLQueryItem] = []) throws -> URL {
        guard var components = URLComponents(
            url: APIClient.baseURL.appendingPathComponent(path),
            resolvingAgainstBaseURL: false
        ) else {
            throw APIError.invalidURL
        }
        if !query.isEmpty {
            components.queryItems = query
            // URLComponents leaves "+" literal in query values, but the
            // server decodes "+" as a space (form-urlencoded). Force it to
            // %2B so stats like "OPS+"/"ERA+" survive the round-trip. Safe:
            // real spaces are already encoded as %20 (never "+"), so any
            // remaining "+" is a literal plus from a value like "ERA+".
            components.percentEncodedQuery = components.percentEncodedQuery?
                .replacingOccurrences(of: "+", with: "%2B")
        }
        guard let url = components.url else { throw APIError.invalidURL }
        return url
    }

    /// Generic GET that decodes the response body into `T` or throws.
    private func get<T: Decodable>(_ url: URL, timeout: TimeInterval? = nil) async throws -> T {
        try await get(url, using: decoder, timeout: timeout)
    }

    private func get<T: Decodable>(
        _ url: URL, using decoder: JSONDecoder, timeout: TimeInterval? = nil,
    ) async throws -> T {
        let (data, response) = try await dataTask(for: url, timeout: timeout)

        guard let http = response as? HTTPURLResponse else {
            throw APIError.invalidResponse
        }

        switch http.statusCode {
        case 200..<300:
            do {
                return try decoder.decode(T.self, from: data)
            } catch {
                throw APIError.decoding(underlying: error)
            }
        case 404:
            throw APIError.notFound(decodeDetail(from: data) ?? "Not found.")
        default:
            throw APIError.http(status: http.statusCode, message: decodeDetail(from: data))
        }
    }

    /// Like `get`, but maps 404 to nil so callers can render empty states
    /// without a do/catch.
    private func getOptional<T: Decodable>(_ url: URL) async throws -> T? {
        do {
            let value: T = try await get(url)
            return value
        } catch APIError.notFound {
            return nil
        }
    }

    /// Generic POST that JSON-encodes `body`, attaches the device id header,
    /// and decodes the response into `T`. Uses a 30s timeout because /ask can
    /// run two LLM round-trips plus a DuckDB scan. Maps 429 to
    /// `.rateLimited` so the quota message can be shown verbatim.
    private func post<T: Decodable>(_ url: URL, body: [String: Any]) async throws -> T {
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(DeviceID.current, forHTTPHeaderField: "X-Device-Id")
        request.timeoutInterval = 30
        do {
            request.httpBody = try JSONSerialization.data(withJSONObject: body)
        } catch {
            throw APIError.decoding(underlying: error)
        }

        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await session.data(for: request)
        } catch {
            throw APIError.transport(underlying: error)
        }

        guard let http = response as? HTTPURLResponse else {
            throw APIError.invalidResponse
        }

        switch http.statusCode {
        case 200..<300:
            do {
                return try decoder.decode(T.self, from: data)
            } catch {
                throw APIError.decoding(underlying: error)
            }
        case 429:
            throw APIError.rateLimited(
                decodeDetail(from: data)
                    ?? "You've reached today's question limit. Try again tomorrow."
            )
        case 404:
            throw APIError.notFound(decodeDetail(from: data) ?? "Not found.")
        default:
            throw APIError.http(status: http.statusCode, message: decodeDetail(from: data))
        }
    }

    /// URLSession.data wrapper that translates transport-level failures
    /// (no network, DNS, TLS, ...) into APIError.transport.
    private func dataTask(for url: URL, timeout: TimeInterval? = nil) async throws -> (Data, URLResponse) {
        var request = URLRequest(url: url)
        if let timeout { request.timeoutInterval = timeout }
        do {
            return try await session.data(for: request)
        } catch {
            throw APIError.transport(underlying: error)
        }
    }

    /// Pull `detail` out of FastAPI's standard error body
    /// (`{"detail": "..."}`). Returns nil when the body isn't shaped that way.
    private func decodeDetail(from data: Data) -> String? {
        struct DetailEnvelope: Decodable { let detail: String }
        return (try? JSONDecoder().decode(DetailEnvelope.self, from: data))?.detail
    }
}

// MARK: - Envelopes

/// `GET /players/search` returns `{ "query": "...", "results": [...] }`.
/// We expose only `results` to callers.
private struct SearchResponseEnvelope: Decodable {
    let query: String
    let results: [PlayerSearchResult]
}

/// Pitcher's cumulative W/L/SV through a given date — three plain
/// counters extracted from a `pitching_gamelogs` row scan on the
/// backend, plus the `includesToday` signal callers use to decide
/// whether to manually fold today's just-decided game into the
/// record (true → already counted, false → caller should bump).
struct PitcherRecord: Codable, Hashable {
    let wins:          Int
    let losses:        Int
    let saves:         Int
    /// True iff at least one gamelog row in the response falls on
    /// today's Eastern-local calendar date. False means the
    /// nightly / catch-up hasn't reached today yet and the caller
    /// needs to manually add the pitcher's current-game decision.
    let includesToday: Bool
    /// How many gamelog ROWS the player has this season, up to and
    /// including `gameDate`.
    ///
    /// ⚠️ ROWS, NOT DATES. A doubleheader is two games on one date and
    /// the season row counts both; the deduped count this replaces made
    /// such a player read short of a row that was current. Absent on an
    /// older backend, hence optional; callers fall back to the boolean.
    let gamelogRows: Int?
    /// ⚠️ The count above is the KNOWN games' when this is true: a game
    /// whose decisions balldontlie didn't ship is unknown, not "no
    /// decision", so the record shows "—". Absent on an older backend
    /// (decoded as false).
    var winsUnknown:   Bool = false
    var lossesUnknown: Bool = false
    var savesUnknown:  Bool = false
}

/// Raw shape `GET /players/{id}/pitcher-record-at-date` returns.
/// `player_id` and `game_date` are passed-through echoes from the
/// query; we extract just the counters + `includes_today` into
/// `PitcherRecord` at the API-client boundary so call sites don't
/// depend on the round-trip metadata.
private struct PitcherRecordResponse: Decodable {
    let player_id:      Int
    let game_date:      String
    let wins:           Int
    let losses:         Int
    let saves:          Int
    let includes_today: Bool
    /// Optional: an older backend doesn't send it.
    let gamelog_games:  Int?
    let gamelog_rows:   Int?
    /// Optional: an older backend doesn't send them.
    let wins_unknown:   Bool?
    let losses_unknown: Bool?
    let saves_unknown:  Bool?
}

/// Sister to `PitcherRecord` — batter's cumulative HR / 2B / 3B
/// through a given date, plus the `includesToday` signal callers
/// use to decide whether to add today's per-game counts on top
/// (true → already counted, false → caller should add).
struct BatterStatsAtDate: Codable, Hashable {
    let homeRuns:      Int
    let doubles:       Int
    let triples:       Int
    /// True iff at least one gamelog row in the response falls on
    /// today's Eastern-local calendar date. Same semantics as
    /// `PitcherRecord.includesToday`.
    let includesToday: Bool
    /// How many gamelog ROWS the player has this season, up to and
    /// including `gameDate`.
    ///
    /// ⚠️ ROWS, NOT DATES. A doubleheader is two games on one date and
    /// the season row counts both; the deduped count this replaces made
    /// such a player read short of a row that was current. Absent on an
    /// older backend, hence optional; callers fall back to the boolean.
    let gamelogRows: Int?
    /// ⚠️ The count above is the KNOWN games' when this is true: a NULL
    /// double (triple) on a game with AB or BB makes the season figure
    /// unknown, and the line shows "—". Absent on an older backend
    /// (decoded as false).
    var doublesUnknown: Bool = false
    var triplesUnknown: Bool = false
}

/// Raw shape `GET /players/{id}/batter-stats-at-date` returns.
/// snake_case mirrors the wire format (the shared decoder doesn't
/// apply `convertFromSnakeCase`).
private struct BatterStatsAtDateResponse: Decodable {
    let player_id:      Int
    let game_date:      String
    let home_runs:      Int
    let doubles:        Int
    let triples:        Int
    let includes_today: Bool
    /// Optional: an older backend doesn't send it.
    let gamelog_games:  Int?
    let gamelog_rows:   Int?
    /// Optional: an older backend doesn't send them.
    let doubles_unknown: Bool?
    let triples_unknown: Bool?
}

/// Response from `GET /teams/{team_id}/postseason` — every series
/// involving any historical teamID under the franchise (winner or
/// loser side), sorted year desc / round.
struct TeamPostseasonResponse: Codable {
    let team_id: String
    let postseason: [TeamPostseasonSeries]
}

/// One row of postseason-series outcome. Round names are already in
/// display form ("World Series", "ALDS", "AL Wild Card", …) — the
/// backend's `_POSTSEASON_ROUND_DISPLAY` map normalizes Lahman's
/// ALDS1/ALDS2/etc. variants down to their bare round name.
struct TeamPostseasonSeries: Codable, Identifiable, Hashable {
    var id: String { "\(year)-\(round)" }
    let year: Int
    let round: String
    let won: Bool
    let opponent: String
    let wins: Int
    let losses: Int
}

/// Response from `GET /teams/{team_id}/awards` — every major-award
/// winner across the franchise's history, grouped by award type and
/// sorted year-desc within each group.
struct TeamAwardsResponse: Codable {
    let team_id: String
    let awards: [TeamAwardGroup]
}

/// One award type ("MVP", "CY Young", "Rookie of the Year",
/// "Gold Glove", "Silver Slugger") and its franchise winners.
struct TeamAwardGroup: Codable, Identifiable {
    var id: String { award }
    let award: String
    let winners: [TeamAwardWinner]
}

/// One franchise award winner. `player_id` is the MLBAM id — resolve
/// it to a `PlayerSearchResult` via `getPlayerByMlbId` to push the
/// player profile on tap. `league` is nil for pre-1969 single-league
/// votes.
struct TeamAwardWinner: Codable, Identifiable {
    var id: String { "\(year)-\(player_id)" }
    let year: Int
    let player_id: Int
    let name: String
    let league: String?
}
