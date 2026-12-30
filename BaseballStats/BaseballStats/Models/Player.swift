//
//  Player.swift
//  BaseballStats
//
//  Codable models matching the FastAPI backend at
//  https://baseball-stats-app-production-0ef1.up.railway.app
//
//  Property names mirror the JSON keys exactly (BA, HR, OPS_plus, ...) so
//  Codable's default keyed decoding works without a CodingKeys map. This is
//  a deliberate departure from Swift naming conventions — baseball stats
//  have canonical capitalization and matching it keeps the API contract
//  readable.
//

import SwiftUI

// MARK: - Search

/// One row from `GET /players/search?name=...` — a player matched by name.
/// Carries the same bio block as the player-stats responses so a search
/// result can render a rich row (position, debut year) without a follow-up
/// call.
struct PlayerSearchResult: Codable, Identifiable, Hashable {
    let player_id: Int
    let name: String
    let bbref_id: String?
    let mlb_debut: Int?
    let mlb_last_season: Int?
    /// Year of the most recent season row the backend holds for this player.
    ///
    /// ⚠️ THIS, NOT `mlb_last_season`, ANSWERS "IS HE STILL PLAYING". That
    /// column is only cleared when a man turns up on BDL's ACTIVE roster, and
    /// BDL leaves players off it for a spell after an injury or a demotion —
    /// so it can read 2025 for someone with twenty-one appearances in 2026.
    /// This is the year of a row we actually have, so it cannot lag.
    /// Optional because older payloads (and any offline fixture) won't carry
    /// it; `isRetired` falls back to `mlb_last_season` when it's absent.
    let latest_season: Int?
    /// Team from the player's most recent season row in the DB. The raw
    /// stored value — may be a Lahman code, a bref code, or a city display
    /// name depending on which loader wrote the row. Use `teamCode` for
    /// reliable client-side lookups.
    let currentTeam: String?
    /// Lahman-style 2–3 char team code, normalized server-side from
    /// `currentTeam` + league. nil when the team can't be resolved (very
    /// old or obscure franchises).
    let teamCode: String?

    // Bio fields (flattened into the search result by the backend)
    let position: String?
    let bats: String?
    /// Renamed from `throws` (a Swift reserved keyword). The JSON key is
    /// still `"throws"` — see CodingKeys below.
    let throwingArm: String?
    let height: Int?            // inches
    let weight: Int?            // pounds
    let birth_year: Int?
    let birth_month: Int?
    let birth_day: Int?
    let death_year: Int?
    let death_month: Int?
    let death_day: Int?
    let birth_city: String?
    let birth_state: String?
    let birth_country: String?
    let debut: String?          // ISO date "YYYY-MM-DD"
    let final_game: String?
    let birthdate: String?      // ISO date, derived
    /// ISO "YYYY-MM-DD" (or "YYYY" year-only) when deceased; nil if living.
    let deathdate: String?
    let is_hof: Bool?
    let hof_year: Int?
    /// Hot/cold "heat": signed, tanh-compressed form vs season baseline
    /// (~±0.32 range). `heat_tier` is the bucket ("red_hot" … "ice_cold" /
    /// "neutral"); both nil for unrated players. `heat_updated` is an ISO
    /// timestamp of the last nightly compute.
    let heat_score: Double?
    let heat_tier: String?
    let heat_updated: String?
    /// Set by the leaderboard endpoint per `player_type` so the
    /// profile screen can pick the right default role tab without
    /// waiting for the four parallel current/career fetches. Nil for
    /// search-result rows (where role is still inferred client-side
    /// from the fetched career thresholds).
    ///
    /// `var` so callers that know the side from context (e.g. the box
    /// score, which knows whether a row was tapped in the batting or
    /// pitching table) can override it via `withIsPitcher(_:)` before
    /// pushing the profile — mirroring how the leaderboard endpoint
    /// stamps it server-side.
    var is_pitcher: Bool?
    /// BallDontLie player id, stamped by the backend bootstrap walk.
    /// Used by the player-profile live-stats overlay to filter
    /// BDL `/stats?game_ids[]=` responses to a single player.
    /// Nil for historical players the mapping bootstrap hasn't
    /// reached yet — caller falls back to "no overlay" in that case.
    let bdl_id: Int?

    var id: Int { player_id }

    enum CodingKeys: String, CodingKey {
        case player_id, name, bbref_id, mlb_debut, mlb_last_season, latest_season
        case currentTeam = "current_team"
        case teamCode = "team_code"
        case position, bats
        case throwingArm = "throws"
        case height, weight
        case birth_year, birth_month, birth_day
        case death_year, death_month, death_day
        case birth_city, birth_state, birth_country
        case debut, final_game, birthdate, deathdate, is_hof, hof_year
        case heat_score, heat_tier, heat_updated
        case is_pitcher, bdl_id
    }
}

extension PlayerSearchResult {
    /// A copy with `is_pitcher` forced to `value`. Used when the caller
    /// knows the side from tap context (box-score batting vs pitching
    /// table) so the profile defaults to the right role tab for two-way
    /// players — the same effect the leaderboard endpoint achieves by
    /// stamping `is_pitcher` per `player_type`.
    func withIsPitcher(_ value: Bool) -> PlayerSearchResult {
        var copy = self
        copy.is_pitcher = value
        return copy
    }
}

// MARK: - Players who share a name

extension PlayerSearchResult {
    /// Years active. "2010–2024" if both sides known; "Debut 2010" if the
    /// player is still active and we don't have a final season yet.
    ///
    /// ⚠️ The closing year is `latest_season` — the most recent season row
    /// the backend holds — falling back to `mlb_last_season`. The stored
    /// column only clears when a man appears on BDL's ACTIVE roster, so this
    /// row read "2023–2025" for a pitcher with twenty-one appearances in
    /// 2026, asserting a career that had ended. For a genuinely retired
    /// player the two agree, so the fallback costs nothing.
    var careerYears: String? {
        switch (mlb_debut, latest_season ?? mlb_last_season) {
        case let (debut?, last?):
            return debut == last ? "\(debut)" : "\(debut)–\(last)"
        case let (debut?, nil):
            return "Debut \(debut)"
        default:
            return nil
        }
    }

    /// The names in a list that belong to more than one of its players — Ken
    /// Griffey, father and son. Our names carry no Jr. or Sr., so those rows
    /// print the years beside the name. Accents and case don't tell two apart.
    static func sharedNames(in players: [PlayerSearchResult]) -> Set<String> {
        Set(Dictionary(grouping: players, by: \.foldedName)
            .filter { Set($0.value.map(\.player_id)).count > 1 }.keys)
    }

    func sharesName(in shared: Set<String>) -> Bool { shared.contains(foldedName) }

    private var foldedName: String {
        name.folding(options: [.diacriticInsensitive, .caseInsensitive], locale: Locale(identifier: "en_US"))
    }

    /// "Ken Griffey (1989–2010)", the years lighter; one `Text`, so it scales as one.
    func nameText(withYears: Bool) -> Text {
        guard withYears, let careerYears else { return Text(name) }
        return Text("\(Text(name)) \(Text("(\(careerYears))").fontWeight(.regular).foregroundStyle(.secondary))")
    }
}

// MARK: - Heat leaders

/// One entry in a hot/cold heat-leaders list (`GET /players/heat`). A
/// lightweight card shape — tapping resolves to a full `PlayerSearchResult`
/// via `/players/by-mlb-id` for the profile.
struct HeatLeader: Codable, Identifiable, Hashable {
    let player_id: Int
    let name: String
    let team: String?
    let team_code: String?
    let position: String?
    let is_pitcher: Bool?
    let heat_score: Double?
    let heat_tier: String?
    /// "SP" / "RP" for pitchers, nil for hitters (and pitchers scored
    /// before the role backfill). The Search shelves already split by list,
    /// so this is mostly informational on the card side.
    let heat_role: String?

    var id: Int { player_id }
}

/// `GET /players/heat` response — six parallel lists split by direction and
/// side, with pitchers further split into starters and relievers. Missing
/// keys (e.g. when the endpoint is filtered to one direction) decode as empty
/// so callers never crash on a partial body.
struct HeatLeadersResponse: Codable, Hashable {
    let hot_hitters: [HeatLeader]
    let hot_starters: [HeatLeader]
    let hot_relievers: [HeatLeader]
    let cold_hitters: [HeatLeader]
    let cold_starters: [HeatLeader]
    let cold_relievers: [HeatLeader]

    static let empty = HeatLeadersResponse(
        hot_hitters: [], hot_starters: [], hot_relievers: [],
        cold_hitters: [], cold_starters: [], cold_relievers: [],
    )

    /// True when any list carries entries — drives the "show heat vs fall
    /// back to Active Stars" branch on the Search landing.
    var isEmpty: Bool {
        hot_hitters.isEmpty && hot_starters.isEmpty && hot_relievers.isEmpty
            && cold_hitters.isEmpty && cold_starters.isEmpty && cold_relievers.isEmpty
    }

    init(
        hot_hitters: [HeatLeader], hot_starters: [HeatLeader], hot_relievers: [HeatLeader],
        cold_hitters: [HeatLeader], cold_starters: [HeatLeader], cold_relievers: [HeatLeader],
    ) {
        self.hot_hitters = hot_hitters
        self.hot_starters = hot_starters
        self.hot_relievers = hot_relievers
        self.cold_hitters = cold_hitters
        self.cold_starters = cold_starters
        self.cold_relievers = cold_relievers
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        hot_hitters    = try c.decodeIfPresent([HeatLeader].self, forKey: .hot_hitters)    ?? []
        hot_starters   = try c.decodeIfPresent([HeatLeader].self, forKey: .hot_starters)   ?? []
        hot_relievers  = try c.decodeIfPresent([HeatLeader].self, forKey: .hot_relievers)  ?? []
        cold_hitters   = try c.decodeIfPresent([HeatLeader].self, forKey: .cold_hitters)   ?? []
        cold_starters  = try c.decodeIfPresent([HeatLeader].self, forKey: .cold_starters)  ?? []
        cold_relievers = try c.decodeIfPresent([HeatLeader].self, forKey: .cold_relievers) ?? []
    }
}

// MARK: - Bio

/// The `bio` block returned inside player current/career stats responses.
/// Same fields as the search-result bio, minus the player_id/name/bbref_id
/// header that lives on the parent response.
struct PlayerBio: Codable, Hashable {
    let position: String?
    let bats: String?
    /// Renamed from `throws` (a Swift reserved keyword). The JSON key is
    /// still `"throws"` — see CodingKeys below.
    let throwingArm: String?
    let height: Int?
    let weight: Int?
    let birth_year: Int?
    let birth_month: Int?
    let birth_day: Int?
    let death_year: Int?
    let death_month: Int?
    let death_day: Int?
    let birth_city: String?
    let birth_state: String?
    let birth_country: String?
    let debut: String?
    let final_game: String?
    let birthdate: String?
    /// ISO "yyyy-MM-dd" (or "yyyy" year-only) when the player is deceased;
    /// nil for living players. Server-derived from death_year/month/day.
    let deathdate: String?
    let is_hof: Bool?
    let hof_year: Int?
    /// Per-side heat — see `PlayerSearchResult.heat_score`.
    let heat_score: Double?
    let heat_tier: String?
    let heat_updated: String?

    enum CodingKeys: String, CodingKey {
        case position, bats
        case throwingArm = "throws"
        case height, weight
        case birth_year, birth_month, birth_day
        case death_year, death_month, death_day
        case birth_city, birth_state, birth_country
        case debut, final_game, birthdate, deathdate, is_hof, hof_year
        case heat_score, heat_tier, heat_updated
    }
}

// MARK: - Current stats (batting)

/// Response from `GET /players/{id}/stats/current`.
struct PlayerCurrentStats: Codable {
    let player_id: Int
    let season: Int
    let bio: PlayerBio?
    let standard: BattingStandardStats?
    let advanced: BattingAdvancedStats?
    /// ISO-8601 UTC stamp of the nightly batch run that wrote the
    /// row. Used by the live-stats overlay to decide whether a
    /// recent game is already counted (game started before this
    /// stamp) or still needs folding in (started after). nil for
    /// historical seasons that pre-date the column.
    let stats_last_updated: String?
}

struct BattingStandardStats: Codable {
    let name: String?
    let team: String?
    let G: Int?
    let PA: Int?
    let AB: Int?
    let R: Int?
    let H: Int?
    let doubles: Int?
    let triples: Int?
    let HR: Int?
    let RBI: Int?
    let BB: Int?
    let IBB: Int?
    let HBP: Int?
    let SO: Int?
    let SB: Int?
    let CS: Int?
    let SH: Int?
    let SF: Int?
    let GIDP: Int?
    let BA: Double?
    let OBP: Double?
    let SLG: Double?
    let OPS: Double?
    let BABIP: Double?
    let ISO: Double?
    let BB_pct: Double?
    let K_pct: Double?
    let wOBA: Double?
}

struct BattingAdvancedStats: Codable {
    let WAR: Double?
    let WAR_off: Double?
    let WAR_def: Double?
    /// Which WAR this is: "v1" = our own calculation, nil = the stored Baseball-Reference figures (whose
    /// offense and defense don't add up to WAR, so the Offense · Defense line is hidden for them).
    let WAR_source: String?
    let WAA: Double?
    let OPS_plus: Double?
    let runs_above_avg: Double?
    let runs_above_rep: Double?
}

// MARK: - Career stats (batting)

/// Response from `GET /players/{id}/stats/career`.
struct PlayerCareerStats: Codable {
    let player_id: Int
    let name: String?
    let bio: PlayerBio?
    let seasons: [CareerSeason]?
    let career_totals: CareerTotals?
}

/// One row from the `seasons` array — a single year of a player's career.
/// Mirrors the `player_seasons` table; every stat field is optional because
/// older Lahman seasons are missing many of the modern columns.
struct CareerSeason: Codable, Identifiable, Hashable {
    let year: Int?
    let team: String?
    let league: String?

    let G: Int?
    let PA: Int?
    let AB: Int?
    let R: Int?
    let H: Int?
    let doubles: Int?
    let triples: Int?
    let HR: Int?
    let RBI: Int?
    let BB: Int?
    let IBB: Int?
    let HBP: Int?
    let SO: Int?
    let SB: Int?
    let CS: Int?
    let SH: Int?
    let SF: Int?
    let GIDP: Int?
    /// Total bases — H + 2·2B + 3·3B + 4·HR. Stored on player_seasons
    /// (backfilled by init_db for historical rows); older API
    /// responses that predate the column return nil and the view
    /// falls back to deriving the value on-device.
    let TB: Int?

    let BA: Double?
    let OBP: Double?
    let SLG: Double?
    let OPS: Double?
    let BABIP: Double?
    let ISO: Double?
    let BB_pct: Double?
    let K_pct: Double?
    let wOBA: Double?

    let WAR: Double?
    let WAR_off: Double?
    let WAR_def: Double?
    let WAA: Double?
    let OPS_plus: Double?
    let runs_above_avg: Double?
    let runs_above_rep: Double?
    /// "v1" = our own WAR, nil = the stored Baseball-Reference figures (see UnknownRule.warSum).
    var WAR_source: String? = nil
    /// oWAR / dWAR for display: our offense / defense (they add up to WAR); nil for the stored figures, whose
    /// WAR_off / WAR_def don't add up and aren't shown.
    var oWAR: Double? { WAR_source != nil ? WAR_off : nil }
    var dWAR: Double? { WAR_source != nil ? WAR_def : nil }

    /// Per-stat league/majors leadership flags computed by the backend.
    /// Keyed by user-facing stat label ("AVG", "HR", "2B", "WAR" …).
    /// Value is "league" if the player led their league that year and
    /// "majors" if they led both leagues combined. Empty dict for
    /// seasons without league info or seasons with no leading stats.
    let leaders: [String: String]?

    /// Stable per-row id for SwiftUI lists. Year is unique within a player's
    /// career in the season-totals view, so it works as the identifier.
    var id: Int { year ?? 0 }
}

/// `career_totals` block. `G/H/HR/RBI` only appear when at least one season
/// has counting stats — the backend omits them otherwise. Slash-line rates
/// and OPS+ are computed off the summed counting stats (PA-weighted for
/// OPS+) so they match bref's career-page numbers.
struct CareerTotals: Codable, Equatable {
    let seasons: Int?
    let WAR: Double?
    let WAR_off: Double?
    let WAR_def: Double?
    /// Which WAR this is: "v1" = our own calculation, nil = the stored Baseball-Reference figures (whose
    /// offense and defense don't add up to WAR, so the Offense · Defense line is hidden for them).
    let WAR_source: String?
    let G: Int?
    let H: Int?
    let HR: Int?
    let RBI: Int?
    let AVG: Double?
    let OBP: Double?
    let SLG: Double?
    let OPS: Double?
    let OPS_plus: Double?
}

// MARK: - Pitching: current

/// Response from `GET /players/{id}/pitching/current`.
struct PitcherCurrentStats: Codable {
    let player_id: Int
    let season: Int
    let bio: PlayerBio?
    let standard: PitcherStandardStats?
    let advanced: PitcherAdvancedStats?
    /// See `PlayerCurrentStats.stats_last_updated` — same semantics
    /// for the pitcher side.
    let stats_last_updated: String?
}

struct PitcherStandardStats: Codable {
    let name: String?
    let team: String?
    let G: Int?
    let GS: Int?
    let CG: Int?
    let SHO: Int?
    let GF: Int?
    let W: Int?
    let L: Int?
    let SV: Int?
    let IP: Double?
    let BFP: Int?
    let H: Int?
    let R: Int?
    let ER: Int?
    let HR: Int?
    let BB: Int?
    let IBB: Int?
    let SO: Int?
    let HBP: Int?
    let WP: Int?
    let BK: Int?
    let SH: Int?
    let SF: Int?
    let GIDP: Int?
    let ERA: Double?
    let WHIP: Double?
    /// FIP lives in `standard` per the backend response shape, even though
    /// it's an advanced metric — keeping the struct aligned with the JSON.
    let FIP: Double?
    let BAOpp: Double?
    let BABIP: Double?
    let K_per9: Double?
    let BB_per9: Double?
    let HR_per9: Double?
}

struct PitcherAdvancedStats: Codable {
    let WAR: Double?
    /// Which WAR this is: "v1" = our own calculation, nil = the stored Baseball-Reference figures (whose
    /// offense and defense don't add up to WAR, so the Offense · Defense line is hidden for them).
    let WAR_source: String?
    let WAA: Double?
    let ERA_plus: Double?
    let runs_above_avg: Double?
    let runs_above_rep: Double?
}

// MARK: - Pitching: career

/// Response from `GET /players/{id}/pitching/career`.
struct PitcherCareerStats: Codable {
    let player_id: Int
    let name: String?
    let bio: PlayerBio?
    let seasons: [PitcherCareerSeason]?
    let career_totals: PitcherCareerTotals?
}

/// One row from the pitching `seasons` array — mirrors `pitcher_seasons`.
/// All fields optional because older Lahman seasons are missing many
/// modern columns (FIP, K/9, etc.).
struct PitcherCareerSeason: Codable, Identifiable, Hashable {
    let year: Int?
    let team: String?
    let league: String?

    let G: Int?
    let GS: Int?
    let CG: Int?
    let SHO: Int?
    let GF: Int?
    let W: Int?
    let L: Int?
    let SV: Int?
    let IP: Double?
    let BFP: Int?
    let H: Int?
    let R: Int?
    let ER: Int?
    let HR: Int?
    let BB: Int?
    let IBB: Int?
    let SO: Int?
    let HBP: Int?
    let WP: Int?
    let BK: Int?
    let SH: Int?
    let SF: Int?
    let GIDP: Int?
    let ERA: Double?
    let WHIP: Double?
    let FIP: Double?
    let BAOpp: Double?
    let BABIP: Double?
    let K_per9: Double?
    let BB_per9: Double?
    let HR_per9: Double?

    let WAR: Double?
    /// "v1" = our own WAR, nil = the stored Baseball-Reference figures (see UnknownRule.warSum).
    var WAR_source: String? = nil
    let WAR_def: Double?
    let WAA: Double?
    let ERA_plus: Double?
    let runs_above_avg: Double?
    let runs_above_rep: Double?

    /// Per-stat league/majors leadership flags. Same shape and semantics
    /// as `CareerSeason.leaders` — keyed by user-facing label
    /// ("ERA", "SO", "W", "WHIP", "SV", "IP", "WAR").
    let leaders: [String: String]?

    var id: Int { year ?? 0 }
}

/// Pitching `career_totals` block. ERA / WHIP / ERA+ come off the
/// summed counting stats (IP-weighted for ERA+) so they line up with
/// bref's career-page numbers.
struct PitcherCareerTotals: Codable, Equatable {
    let seasons: Int?
    let WAR: Double?
    /// Which WAR this is: "v1" = our own calculation, nil = the stored Baseball-Reference figures (whose
    /// offense and defense don't add up to WAR, so the Offense · Defense line is hidden for them).
    let WAR_source: String?
    let IP: Double?
    let SO: Int?
    let BB: Int?
    let W: Int?
    let L: Int?
    let ERA: Double?
    let WHIP: Double?
    let ERA_plus: Double?
    /// Career FIP — IP-weighted average of season FIP, which is
    /// algebraically equivalent to applying an IP-weighted FIP
    /// constant to career-summed components.
    let FIP: Double?
}

// MARK: - Game logs

/// Response from `GET /players/{id}/gamelogs/batting?season=...`.
/// Backend returns games in reverse-chronological order plus a rolling
/// `splits` block (last 5 / 10 / 15 / 30 / season).
struct GameLogResponse: Codable {
    let player_id: Int
    let season: Int
    let games: [GameLog]?
    let splits: GameLogSplits?
}

/// A single game from the gamelog. Fields cover both batting and pitching
/// schemas — only the relevant subset is populated depending on which
/// gamelog endpoint produced this row.
struct GameLog: Codable, Identifiable, Hashable {
    let game_id: String?
    let game_date: String?      // ISO date "YYYY-MM-DD"
    let season: Int?
    let opponent: String?
    let home_away: String?      // "H" | "A"
    let result: String?         // batting: W/L/T  •  pitching: W/L/S/H/BS/ND
    let team_score: Int?
    let opp_score: Int?

    // Batting
    let AB: Int?
    let R: Int?
    let H: Int?
    let doubles: Int?
    let triples: Int?
    let HR: Int?
    let RBI: Int?
    let BB: Int?
    let IBB: Int?
    let SO: Int?
    let SB: Int?
    let CS: Int?
    let HBP: Int?
    let SF: Int?
    let LOB: Int?

    // Pitching
    let IP: Double?
    let ER: Int?
    let WP: Int?
    let pitches: Int?
    let strikes: Int?

    var id: String { game_id ?? UUID().uuidString }
}

/// Rolling-window aggregates returned alongside the game list.
struct GameLogSplits: Codable {
    let last_5: GameLogWindow?
    let last_10: GameLogWindow?
    let last_15: GameLogWindow?
    let last_30: GameLogWindow?
    let season: GameLogWindow?
}

/// One aggregate window. Same combined batting+pitching shape as `GameLog`
/// — only the relevant subset is non-nil.
struct GameLogWindow: Codable {
    let G: Int?

    // Batting
    let AB: Int?
    let R: Int?
    let H: Int?
    let HR: Int?
    let RBI: Int?
    let BB: Int?
    let SO: Int?
    let SB: Int?
    let BA: Double?
    let OBP: Double?
    let SLG: Double?
    let OPS: Double?

    // Pitching
    let IP: Double?
    let ER: Int?
    let ERA: Double?
    let WHIP: Double?
    let K_per9: Double?
    let BB_per9: Double?
}

// Standings models moved to Models/Standings.swift.
