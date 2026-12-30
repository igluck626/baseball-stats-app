//
//  LiveGame.swift
//  BaseballStats
//
//  Codable models for our backend's live-game proxy (Phase 1) and adapters
//  that project them into the app's EXISTING view-facing types — so the live
//  surfaces render unchanged but now read ONE consistent snapshot per game
//  from our backend (O(games), shared across users) instead of polling
//  balldontlie directly (O(users), score-vs-plays skew).
//
//    GET /live/games        → LiveGamesResponse  → [Game] merges (Scores/Home)
//    GET /live/games/{id}   → LiveGameDetail     → BoxScoreResponse + LiveFeedResponse + [BDLPlay]
//
//  The backend uses the server-side BDL key. The iOS BallDontLieClient + its
//  embedded key are still used for NON-LIVE paths (finished-game box scores,
//  the whole-date scores list, standings, lineups, schedules, season stats);
//  removing that key is a future phase.
//

import Foundation

// MARK: - GET /live/games (compact list)

struct LiveGamesResponse: Codable, Hashable {
    let fetchedAt: String
    let count: Int
    let games: [LiveGameSummary]

    enum CodingKeys: String, CodingKey {
        case fetchedAt = "fetched_at"
        case count, games
    }
}

struct LiveGameSummary: Codable, Hashable, Identifiable {
    let gameId: Int
    let fetchedAt: String
    let status: String           // "in_progress" / "final" / "scheduled"
    let isLive: Bool
    let inning: Int?
    let inningHalf: String?       // "top" / "bottom" / "middle" / "end"
    let outs: Int?
    let away: LiveTeamLite
    let home: LiveTeamLite

    var id: Int { gameId }

    enum CodingKeys: String, CodingKey {
        case gameId = "game_id"
        case fetchedAt = "fetched_at"
        case status
        case isLive = "is_live"
        case inning
        case inningHalf = "inning_half"
        case outs, away, home
    }
}

struct LiveTeamLite: Codable, Hashable {
    let teamCode: String?
    let abbreviation: String?
    let name: String?
    let runs: Int?

    enum CodingKeys: String, CodingKey {
        case teamCode = "team_code"
        case abbreviation, name, runs
    }
}

// MARK: - GET /live/games/{id} (full unified snapshot)

struct LiveGameDetail: Codable, Hashable {
    let gameId: Int
    let fetchedAt: String
    let status: String
    let season: Int?
    let seasonType: String?
    let summary: LiveSummaryBlock
    let linescore: LiveLinescoreBlock
    let situation: LiveSituationBlock
    let plays: [LivePlayRow]
    let scoringPlays: [LivePlayRow]
    /// Batted-ball metrics for the plays list. Absent on an older
    /// payload. Converted to `[BDLPlateAppearance]` by `contactPlateAppearances`
    /// so everything downstream is unchanged.
    let contactPAs: [LiveContactPA]?
    /// Team AVG / xBA / hard-hit with the server's show decision. Absent on an
    /// older backend, hence optional — the block then doesn't render.
    let teamContact: TeamContact?
    /// The game's hardest-hit balls and fastest pitches so far, top 3 each,
    /// ranked by the server (`game_leaders_live.py`). Absent on an older
    /// backend, before the first tracked at-bat completes, and at the final
    /// (which builds its own ten) — hence optional; the card then doesn't render.
    let gameLeaders: LiveGameLeaders?
    let batting: LiveSidePlayers<LiveBatterRow>
    let pitching: LiveSidePlayers<LivePitcherRow>

    enum CodingKeys: String, CodingKey {
        case gameId = "game_id"
        case fetchedAt = "fetched_at"
        case status, season
        case seasonType = "season_type"
        case summary, linescore, situation, plays
        case scoringPlays = "scoring_plays"
        case contactPAs = "contact_pas"
        case teamContact = "team_contact"
        case gameLeaders = "game_leaders"
        case batting, pitching
    }
}

/// The live Game Leaders board: per category, the top 3 events of the
/// completed at-bats so far, never withdrawn (see `game_leaders_live.py`).
/// Decoded by `APIClient`'s plain decoder, so every key is spelled out — see
/// `LiveContactPA` for what happens otherwise.
struct LiveGameLeaders: Codable, Hashable {
    struct Entry: Codable, Hashable {
        let playerId: Int
        let name: String
        /// The side's BDL team id: the batter's for a hit, the pitcher's for a pitch.
        let teamId: Int?
        let value: Double
        /// The outcome for a hit ("Double"), the pitch type for a pitch.
        let detail: String?
        /// The at-bat's outcome, which titles the detail sheet.
        let result: String?
        let inning: Int
        /// "top" / "bottom".
        let half: String
        let paNumber: Int
        /// Which pitch of the at-bat.
        let pitchIndex: Int
        /// How many pitches the at-bat had in the plate-appearance feed.
        let paPitches: Int?
        /// The pitch's row in the play stream, where the two feeds agree on the
        /// at-bat — what lets a tapped row open the sheet with its pitch marked.
        let playOrder: Int?

        enum CodingKeys: String, CodingKey {
            case playerId = "player_id"
            case name
            case teamId = "team_id"
            case value, detail, result, inning, half
            case paNumber = "pa_number"
            case pitchIndex = "pitch_index"
            case paPitches = "pa_pitches"
            case playOrder = "play_order"
        }
    }

    let rows: Int?
    let hardestHit: [Entry]
    let fastestPitches: [Entry]

    enum CodingKeys: String, CodingKey {
        case rows
        case hardestHit = "hardest_hit"
        case fastestPitches = "fastest_pitches"
    }
}

struct LiveSummaryBlock: Codable, Hashable {
    let away: LiveTeamFull
    let home: LiveTeamFull
    let inning: Int?
    let inningHalf: String?
    let outs: Int?
    let balls: Int?
    let strikes: Int?
    let isLive: Bool

    enum CodingKeys: String, CodingKey {
        case away, home, inning
        case inningHalf = "inning_half"
        case outs, balls, strikes
        case isLive = "is_live"
    }
}

struct LiveTeamFull: Codable, Hashable {
    let bdlId: Int?
    let teamCode: String?
    let abbreviation: String?
    let name: String?
    let location: String?
    let league: String?
    let division: String?
    let runs: Int?
    let hits: Int?
    let errors: Int?

    enum CodingKeys: String, CodingKey {
        case bdlId = "bdl_id"
        case teamCode = "team_code"
        case abbreviation, name, location, league, division, runs, hits, errors
    }
}

struct LiveLinescoreBlock: Codable, Hashable {
    let innings: [LiveInningRow]
    let awayRuns: Int?
    let homeRuns: Int?
    let awayHits: Int?
    let homeHits: Int?
    let awayErrors: Int?
    let homeErrors: Int?
    let scheduledInnings: Int?

    enum CodingKeys: String, CodingKey {
        case innings
        case awayRuns = "away_runs"
        case homeRuns = "home_runs"
        case awayHits = "away_hits"
        case homeHits = "home_hits"
        case awayErrors = "away_errors"
        case homeErrors = "home_errors"
        case scheduledInnings = "scheduled_innings"
    }
}

/// ⚠️ Spelled keys even though every field is one word and the plain
/// decoder would match them anyway. This type and `LivePerson` were the
/// only two on this path relying on that luck, and the luck lasts
/// exactly until someone adds a field with two words in it — at which
/// point the whole `LiveGameDetail` fails to decode and live box scores
/// stop loading, which is precisely how this was found. See
/// `LiveContactPA` for the full account.
struct LiveInningRow: Codable, Hashable {
    let num: Int
    let away: Int?
    let home: Int?

    enum CodingKeys: String, CodingKey { case num, away, home }
}

struct LiveSituationBlock: Codable, Hashable {
    let batter: LivePerson?
    let pitcher: LivePerson?
    let onFirst: Bool
    let onSecond: Bool
    let onThird: Bool

    enum CodingKeys: String, CodingKey {
        case batter, pitcher
        case onFirst = "on_first"
        case onSecond = "on_second"
        case onThird = "on_third"
    }
}

/// Spelled keys for the same reason as `LiveInningRow`.
struct LivePerson: Codable, Hashable {
    let id: Int?
    let name: String?

    enum CodingKeys: String, CodingKey { case id, name }
}

/// Batted-ball metrics for one plate appearance, as OUR BACKEND ships them.
///
/// ⚠️ WHY THIS EXISTS RATHER THAN DECODING `BDLPlateAppearance` DIRECTLY —
/// the two clients decode with different key strategies, and a model
/// belongs to exactly one of them:
///
///   • `BallDontLieClient` sets `.convertFromSnakeCase`, so its models
///     declare NO `CodingKeys` and let the strategy map `pa_number` onto
///     `paNumber`.
///   • `APIClient` (our backend) uses a PLAIN `JSONDecoder`, so every
///     model on that path spells its keys itself — as every other type
///     in this file does.
///
/// Decoding `BDLPlateAppearance` here therefore threw `keyNotFound` on
/// `paNumber` (non-optional, and the payload says `pa_number`), which
/// fails the WHOLE `LiveGameDetail` and took live box scores down while
/// finished games carried on working.
///
/// ⚠️ AND THE OBVIOUS FIX IS THE WRONG ONE. Do not add `CodingKeys` to
/// `BDLPlateAppearance` to "fix" a failure seen here: it has none BY
/// DESIGN, and `convertFromSnakeCase` rewrites a key BEFORE matching it
/// against the raw values, so snake_case `CodingKeys` would stop
/// matching on the path that currently works. Two strategies, two
/// models, converted at the boundary.
struct LiveContactPA: Codable, Hashable {
    let batterId: Int?
    let inning: Int?
    let halfInning: String?
    let paNumber: Int?
    let result: String?
    let pitches: [LiveContactPitch]?

    enum CodingKeys: String, CodingKey {
        case batterId = "batter_id"
        case inning
        case halfInning = "half_inning"
        case paNumber = "pa_number"
        case result, pitches
    }

    /// `inning` and `paNumber` are non-optional on `BDLPlateAppearance`
    /// because BDL always ships them; a snapshot that somehow omits one
    /// falls back to 0 rather than failing the response, since a single
    /// odd row must not cost a reader the whole box score again.
    var asPlateAppearance: BDLPlateAppearance {
        BDLPlateAppearance(
            batterId:    batterId,
            inning:      inning ?? 0,
            halfInning:  halfInning,
            paNumber:    paNumber ?? 0,
            pitcherId:   nil,
            result:      result,
            pitches:     pitches?.map(\.asPitchDetail),
            // Only the in-play pitch: its metrics count, its list does not.
            sequenceComplete: false,
        )
    }
}

/// The one pitch of a plate appearance that was put in play. Same
/// reasoning as `LiveContactPA` — spelled keys, converted at the boundary.
struct LiveContactPitch: Codable, Hashable {
    let exitVelocity: Double?
    let launchAngle: Double?
    let hitDistance: Double?
    let expectedBattingAverage: Double?
    let isBarrel: Bool?

    enum CodingKeys: String, CodingKey {
        case exitVelocity = "exit_velocity"
        case launchAngle = "launch_angle"
        case hitDistance = "hit_distance"
        case expectedBattingAverage = "expected_batting_average"
        case isBarrel = "is_barrel"
    }

    var asPitchDetail: BDLPitchDetail {
        BDLPitchDetail(
            exitVelocity:           exitVelocity,
            launchAngle:            launchAngle,
            hitDistance:            hitDistance,
            expectedBattingAverage: expectedBattingAverage,
            isBarrel:               isBarrel,
            releaseSpeed:           nil,
            pitchType:              nil,
            callName:               nil,
            description:            nil,
        )
    }
}

struct LivePlayRow: Codable, Hashable {
    let order: Int?
    let inning: Int?
    let half: String?
    let outs: Int?
    let awayScore: Int?
    let homeScore: Int?
    let scoring: Bool?
    let scoreValue: Int?
    let batterId: Int?
    let pitcherId: Int?
    let text: String?
    let type: String?
    /// Pitch identity, for the detail sheet's pitch list.
    ///
    /// ⚠️ The play stream TRUNCATES a speed — 94 where the
    /// plate-appearance feed has 94.7 — so a live game reads a decimal
    /// low against the same pitch after the final, when the client
    /// fetches the PA feed itself. Taken anyway, because a speed that
    /// rides the play row survives whatever the row survives, where the
    /// exact value can vanish with a dropped plate appearance.
    let pitchType: String?
    let pitchVelocity: Double?

    enum CodingKeys: String, CodingKey {
        case order, inning, half, outs
        case awayScore = "away_score"
        case homeScore = "home_score"
        case scoring
        case scoreValue = "score_value"
        case batterId = "batter_id"
        case pitcherId = "pitcher_id"
        case text, type
        case pitchType = "pitch_type"
        case pitchVelocity = "pitch_velocity"
    }
}

struct LiveSidePlayers<Row: Codable & Hashable>: Codable, Hashable {
    let away: [Row]
    let home: [Row]
}

struct LiveBatterRow: Codable, Hashable {
    let id: Int?
    let name: String?
    let position: String?
    let ab: Int?
    let r: Int?
    let h: Int?
    let rbi: Int?
    let hr: Int?
    let bb: Int?
    let k: Int?
    let avg: Double?
    let obp: Double?
    let slg: Double?
    /// Added 2026-08-17. `hr` used to be the only extra-base hit here, which is
    /// why a live box score listed home runs and silently dropped doubles and
    /// triples — the backend row didn't carry them, so the adapter had nothing
    /// to read and passed nil.
    ///
    /// ⚠️ These need explicit `CodingKeys` below. This decoder does NOT apply
    /// `.convertFromSnakeCase` (see `APIClient.init`), so `stolenBases` would
    /// quietly decode as nil against a `stolen_bases` key — the same silent-nil
    /// failure being fixed here, wearing a fix.
    let doubles: Int?
    let triples: Int?
    let stolenBases: Int?
    let caughtStealing: Int?
    let hitByPitch: Int?
    let sacFlies: Int?
    let sacBunts: Int?
    let gidp: Int?
    let plateAppearances: Int?
    /// MLB-style `slot * 100 + depth` — "600" the number-six starter, "601"
    /// the first man to bat in his slot — so the box score can set a
    /// substitute in under the man he came in for. Derived server-side in
    /// `live_service._slot_codes` from the lineup and the plate-appearance
    /// feed, both of which the live assembly already holds.
    ///
    /// nil means the derivation declined to place him, which is a real
    /// answer and not a gap: it refuses a damaged sequence rather than
    /// guessing, and a man at the plate right now has no completed plate
    /// appearance to place him by. Those rows sort to the foot of the table,
    /// exactly as every substitute did before this field existed.
    ///
    /// ⚠️ Needs its explicit `CodingKeys` entry below. This decoder does NOT
    /// apply `.convertFromSnakeCase` (see `APIClient.init`), so
    /// `battingOrder` would quietly decode as nil against `batting_order` —
    /// the same silent-nil failure the doubles/triples note above records.
    let battingOrder: Int?

    enum CodingKeys: String, CodingKey {
        case id, name, position, ab, r, h, rbi, hr, bb, k, avg, obp, slg
        case doubles, triples, gidp
        case stolenBases      = "stolen_bases"
        case caughtStealing   = "caught_stealing"
        case hitByPitch       = "hit_by_pitch"
        case sacFlies         = "sac_flies"
        case sacBunts         = "sac_bunts"
        case plateAppearances = "plate_appearances"
        case battingOrder     = "batting_order"
    }
}

struct LivePitcherRow: Codable, Hashable {
    let id: Int?
    let name: String?
    let ip: String?
    let h: Int?
    let r: Int?
    let er: Int?
    let bb: Int?
    let k: Int?
    let hr: Int?
    let era: Double?
    let w: Int?
    let l: Int?
    let sv: Int?
    /// Per-pitcher game pitch count from the backend (`pc`), sourced from the PA
    /// feed. nil when the feed carries no count yet (never 0 for that reason).
    let pc: Int?

    enum CodingKeys: String, CodingKey {
        case id, name, ip, h, r, er, bb, k, hr, era, w, l, sv, pc
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id   = try c.decodeIfPresent(Int.self,    forKey: .id)
        name = try c.decodeIfPresent(String.self, forKey: .name)
        // `ip` ships from balldontlie (via our proxy) as a NUMBER in baseball
        // notation (2.2 = 2⅔ innings), though a string form has been seen too.
        // Decode EITHER into the "2.2" string the IP formatter expects — a bare
        // numeric would otherwise throw a typeMismatch that fails the WHOLE
        // LiveGameDetail decode, which (via getOptional/try?) silently reads as
        // "game over" and kills live box-score polling. Mirrors the same
        // flexible `ip` handling in BDLPlayerStat.init(from:).
        if let s = try? c.decode(String.self, forKey: .ip) {
            ip = s.isEmpty ? nil : s
        } else if let d = try? c.decode(Double.self, forKey: .ip) {
            ip = d == d.rounded() ? String(Int(d)) : String(format: "%.1f", d)
        } else if let i = try? c.decode(Int.self, forKey: .ip) {
            ip = String(i)
        } else {
            ip = nil
        }
        h   = try c.decodeIfPresent(Int.self,    forKey: .h)
        r   = try c.decodeIfPresent(Int.self,    forKey: .r)
        er  = try c.decodeIfPresent(Int.self,    forKey: .er)
        bb  = try c.decodeIfPresent(Int.self,    forKey: .bb)
        k   = try c.decodeIfPresent(Int.self,    forKey: .k)
        hr  = try c.decodeIfPresent(Int.self,    forKey: .hr)
        era = try c.decodeIfPresent(Double.self, forKey: .era)
        w   = try c.decodeIfPresent(Int.self,    forKey: .w)
        l   = try c.decodeIfPresent(Int.self,    forKey: .l)
        sv  = try c.decodeIfPresent(Int.self,    forKey: .sv)
        pc  = try c.decodeIfPresent(Int.self,    forKey: .pc)
    }
}

// MARK: - Formatting helpers

private func liveRateString(_ v: Double?) -> String? {
    guard let v else { return nil }
    let s = String(format: "%.3f", v)
    if s.hasPrefix("0.")  { return String(s.dropFirst()) }       // ".301"
    if s.hasPrefix("-0.") { return "-" + String(s.dropFirst(2)) }
    return s
}

private func liveEraString(_ v: Double?) -> String? {
    guard let v else { return nil }
    return String(format: "%.2f", v)
}

/// CONTRACT: `currentInningOrdinal` is the inning ALONE — "9th", never
/// "Bot 9th". The half belongs to `inningState` / `isTopInning`, and every
/// caller pairs the two itself: ScoresView's status line prepends "TOP"/"BOT",
/// its card and the box score prepend "▲"/"▼", and Home writes "Inning 9th".
///
/// This function used to fold the half word in, so those callers each produced
/// it twice — "BOT Bot 9th" on the status line, "▼ Bot 9th" elsewhere. The
/// half is deliberately NOT a parameter now: there is nowhere to put it that
/// doesn't duplicate a caller. Do not add it back at this end.
private func inningOrdinal(_ inning: Int?) -> String? {
    guard let inning else { return nil }
    let suffix: String
    switch inning % 10 {
    case 1 where inning % 100 != 11: suffix = "st"
    case 2 where inning % 100 != 12: suffix = "nd"
    case 3 where inning % 100 != 13: suffix = "rd"
    default:                          suffix = "th"
    }
    return "\(inning)\(suffix)"
}

// MARK: - Adapters → existing view-facing types

extension LiveTeamFull {
    /// MLBAM-id `TeamInfo` (drives the logo CDN) via the shared Lahman→MLBAM
    /// map; falls back to the BDL id only if the code can't be resolved.
    var teamInfo: TeamInfo {
        let mlbId = teamCode.flatMap { lahmanTeamIdToMLBId($0) } ?? bdlId ?? 0
        return TeamInfo(id: mlbId, name: name ?? "", abbreviation: abbreviation)
    }
}

extension LivePlayRow {
    /// Map to the existing `BDLPlay` the play-by-play UI groups + filters
    /// (by `type` "Start Batter/Pitcher" markers and `scoringPlay`).
    func toBDLPlay(gameId: Int) -> BDLPlay {
        BDLPlay(
            gameId:        gameId,
            order:         order ?? 0,
            type:          type,
            text:          text,
            homeScore:     homeScore ?? 0,
            awayScore:     awayScore ?? 0,
            inning:        inning ?? 0,
            inningType:    half.map { $0.prefix(1).uppercased() + $0.dropFirst() },  // "top" → "Top"
            scoringPlay:   scoring ?? false,
            scoreValue:    scoreValue,
            outs:          outs,
            balls:         nil,   // backend play block carries no per-pitch count
            strikes:       nil,
            batterId:      batterId,
            pitcherId:     pitcherId,
            pitchType:     pitchType,
            pitchVelocity: pitchVelocity,
            trajectory:    nil,
        )
    }
}

extension LiveGameDetail {
    var playsAsBDL: [BDLPlay] { plays.map { $0.toBDLPlay(gameId: gameId) } }

    /// The snapshot's contact blocks in the shape the plays list joins.
    var contactPlateAppearances: [BDLPlateAppearance] {
        (contactPAs ?? []).map(\.asPlateAppearance)
    }

    /// The live situation card's `LiveFeedResponse`, built DIRECTLY from the
    /// backend's already-synthesized state (no client-side play synthesis) —
    /// so inning/count/bases/batter/pitcher match the same snapshot as the
    /// score and plays.
    func toLiveFeedResponse() -> LiveFeedResponse {
        let half = summary.inningHalf
        let offense = LiveOffense(
            batter:  situation.batter.map { PlayerInfo(id: $0.id ?? 0, fullName: $0.name ?? "") },
            onDeck:  nil,
            inHole:  nil,
            first:   situation.onFirst  ? PlayerInfo(id: 0, fullName: "") : nil,
            second:  situation.onSecond ? PlayerInfo(id: 0, fullName: "") : nil,
            third:   situation.onThird  ? PlayerInfo(id: 0, fullName: "") : nil,
        )
        let defense = LiveDefense(
            pitcher: situation.pitcher.map { PlayerInfo(id: $0.id ?? 0, fullName: $0.name ?? "") },
            catcher: nil,
        )
        let innings: [Inning] = linescore.innings.map {
            Inning(
                num:  $0.num,
                home: InningTotals(runs: $0.home, hits: nil, errors: nil, leftOnBase: nil),
                away: InningTotals(runs: $0.away, hits: nil, errors: nil, leftOnBase: nil),
            )
        }
        let totals = LinescoreTeamsTotals(
            home: InningTotals(runs: linescore.homeRuns, hits: linescore.homeHits,
                               errors: linescore.homeErrors, leftOnBase: nil),
            away: InningTotals(runs: linescore.awayRuns, hits: linescore.awayHits,
                               errors: linescore.awayErrors, leftOnBase: nil),
        )
        let inningStateCap = half.map { $0.prefix(1).uppercased() + $0.dropFirst() }
        let liveLine = LiveLinescore(
            currentInning:        summary.inning,
            currentInningOrdinal: inningOrdinal(summary.inning),
            inningHalf:           inningStateCap,
            inningState:          status == "final" ? "Final" : inningStateCap,
            isTopInning:          (half ?? "").lowercased() == "top",
            balls:                summary.balls,
            strikes:              summary.strikes,
            outs:                 summary.outs,
            offense:              offense,
            defense:              defense,
            innings:              innings.isEmpty ? nil : innings,
            teams:                totals,
            scheduledInnings:     linescore.scheduledInnings,
        )
        let currentPlay: LivePlay? = plays.last.map { p in
            LivePlay(
                result:  LivePlayResult(description: p.text, event: p.type),
                about:   LivePlayAbout(halfInning: p.half, inning: p.inning),
                matchup: LivePlayMatchup(
                    batter:  situation.batter.map { PlayerInfo(id: $0.id ?? 0, fullName: $0.name ?? "") },
                    pitcher: situation.pitcher.map { PlayerInfo(id: $0.id ?? 0, fullName: $0.name ?? "") },
                ),
                count:   LivePlayCount(balls: summary.balls, strikes: summary.strikes, outs: summary.outs),
                playEvents: nil,
            )
        }
        return LiveFeedResponse(liveData: LiveData(
            linescore: liveLine,
            plays:     LivePlays(currentPlay: currentPlay),
            boxscore:  nil,
        ))
    }

    /// The box-score tables' `BoxScoreResponse`, built directly from the
    /// per-player lines — same snapshot as the score/plays/situation.
    func toBoxScoreResponse() -> BoxScoreResponse {
        BoxScoreResponse(teams: BoxScoreTeams(
            away: Self.boxTeam(team: summary.away,
                               batters: batting.away, pitchers: pitching.away),
            home: Self.boxTeam(team: summary.home,
                               batters: batting.home, pitchers: pitching.home),
        ))
    }

    private static func boxTeam(team: LiveTeamFull,
                                batters: [LiveBatterRow],
                                pitchers: [LivePitcherRow]) -> BoxScoreTeam {
        var players: [String: BoxPlayer] = [:]
        var batterOrder: [Int] = []
        var pitcherOrder: [Int] = []

        for b in batters {
            guard let pid = b.id else { continue }
            // Every field here now comes from the live row. It used to read
            // `doubles: nil, triples: nil` beside `homeRuns: b.hr`, which is
            // precisely why a live box score showed home runs and nothing else
            // on the extra-base-hits line.
            let batting = BoxBatting(
                atBats: b.ab, runs: b.r, hits: b.h,
                doubles: b.doubles, triples: b.triples,
                homeRuns: b.hr, rbi: b.rbi, baseOnBalls: b.bb, strikeOuts: b.k,
                stolenBases: b.stolenBases, caughtStealing: b.caughtStealing,
                hitByPitch: b.hitByPitch, sacFlies: b.sacFlies,
                sacBunts: b.sacBunts, groundIntoDoublePlay: b.gidp,
                avg: liveRateString(b.avg), ops: nil,
            )
            // Season AVG / OPS live in `seasonStats` — the slot the box-score
            // table's AVG/OPS columns read (BoxScoreView `battingRow`). The live
            // payload ships season `avg`/`obp`/`slg` (not a precomputed `ops`),
            // so compute OPS = OBP + SLG here, mirroring the BDL-path precedent
            // (Scores.swift `opsValue`). Counting stats stay on `stats` above.
            let seasonOPS: String? = (b.obp != nil && b.slg != nil)
                ? liveRateString(b.obp! + b.slg!)
                : nil
            let seasonBatting = BoxBatting(
                atBats: nil, runs: nil, hits: nil, doubles: nil, triples: nil,
                homeRuns: nil, rbi: nil, baseOnBalls: nil, strikeOuts: nil,
                stolenBases: nil, caughtStealing: nil, hitByPitch: nil,
                sacFlies: nil, sacBunts: nil, groundIntoDoublePlay: nil,
                avg: liveRateString(b.avg), ops: seasonOPS,
            )
            players["ID\(pid)"] = BoxPlayer(
                person:   PlayerInfo(id: pid, fullName: b.name ?? ""),
                position: BoxPosition(abbreviation: b.position),
                stats:    BoxStats(batting: batting, pitching: nil),
                seasonStats: BoxStats(batting: seasonBatting, pitching: nil),
                // Drives `BoxScoreView.substitutionDepth`, the traditional
                // indent — the same field and the same encoding the finals
                // path fills from `substituteBattingOrders`. The backend has
                // already sorted `batters` by this, so the array order and
                // the codes agree.
                stats_battingOrder: b.battingOrder.map(String.init),
            )
            batterOrder.append(pid)
        }

        for p in pitchers {
            guard let pid = p.id else { continue }
            let pitching = BoxPitching(
                inningsPitched: p.ip, hits: p.h, runs: p.r, earnedRuns: p.er,
                baseOnBalls: p.bb, strikeOuts: p.k, homeRuns: p.hr,
                era: liveEraString(p.era), wins: p.w, losses: p.l,
                saves: p.sv, pitchCount: p.pc,
            )
            // Season ERA lives in `seasonStats` — the slot the box-score table's
            // ERA column reads (BoxScoreView `pitchingRow`). Counting stats
            // (IP/H/R/ER/BB/SO) stay on `stats` above.
            let seasonPitching = BoxPitching(
                inningsPitched: nil, hits: nil, runs: nil, earnedRuns: nil,
                baseOnBalls: nil, strikeOuts: nil, homeRuns: nil,
                era: liveEraString(p.era), wins: nil, losses: nil,
                saves: nil, pitchCount: nil,
            )
            // Two-way player (e.g. Ohtani) already in the dict as a batter:
            // merge the pitching line into the same BoxPlayer rather than
            // clobbering the batting line. Preserve the batter's season batting
            // (avg/ops) while adding the pitching season ERA.
            if let existing = players["ID\(pid)"] {
                players["ID\(pid)"] = BoxPlayer(
                    person:   existing.person,
                    position: existing.position,
                    stats:    BoxStats(batting: existing.stats?.batting, pitching: pitching),
                    seasonStats: BoxStats(batting: existing.seasonStats?.batting, pitching: seasonPitching),
                    stats_battingOrder: existing.stats_battingOrder,
                )
            } else {
                players["ID\(pid)"] = BoxPlayer(
                    person:   PlayerInfo(id: pid, fullName: p.name ?? ""),
                    position: BoxPosition(abbreviation: "P"),
                    stats:    BoxStats(batting: nil, pitching: pitching),
                    seasonStats: BoxStats(batting: nil, pitching: seasonPitching),
                    stats_battingOrder: nil,
                )
            }
            pitcherOrder.append(pid)
        }

        return BoxScoreTeam(
            team:     team.teamInfo,
            players:  players,
            batters:  batterOrder,
            pitchers: pitcherOrder,
        )
    }
}

// MARK: - Live summary → Game (Scores list / Home merge)

extension Game {
    /// Return a copy of this game with its score / inning state / status
    /// refreshed from a live snapshot, preserving everything else (records,
    /// venue, dates, BDL ids). Used to merge `/live/games` into the existing
    /// date list without re-fetching finished/scheduled games.
    func merging(live: LiveGameSummary) -> Game {
        let newStatus = GameStatus(
            abstractGameState: live.isLive ? "Live" : (live.status == "final" ? "Final" : status.abstractGameState),
            detailedState:     live.isLive ? "In Progress" : status.detailedState,
            statusCode:        status.statusCode,
            codedGameState:    status.codedGameState,
        )
        let newAway = GameTeam(
            team: teams.away.team, score: live.away.runs ?? teams.away.score,
            leagueRecord: teams.away.leagueRecord, isWinner: teams.away.isWinner,
            probablePitcher: teams.away.probablePitcher,
        )
        let newHome = GameTeam(
            team: teams.home.team, score: live.home.runs ?? teams.home.score,
            leagueRecord: teams.home.leagueRecord, isWinner: teams.home.isWinner,
            probablePitcher: teams.home.probablePitcher,
        )
        let half = live.inningHalf
        let newLine = Linescore(
            currentInning:        live.inning ?? linescore?.currentInning,
            currentInningOrdinal: inningOrdinal(live.inning) ?? linescore?.currentInningOrdinal,
            inningState:          half.map { $0.prefix(1).uppercased() + $0.dropFirst() } ?? linescore?.inningState,
            innings:              linescore?.innings,
            // KNOWN STALE, AND DELIBERATELY SO. This is the R/H/E totals block,
            // and a live summary cannot fill it: `LiveTeamLite` carries only
            // `runs`, while `InningTotals` needs runs, hits, errors AND
            // leftOnBase. Building one from the summary would put a live run
            // total beside three nils and REPLACE whatever real R/H/E the slate
            // supplied — the sole consumer is `FinalGameCard`'s expanded
            // linescore grid, which renders exactly those columns.
            //
            // So a merged Game deliberately carries a FRESH `teams[].score`
            // (written above from `live.*.runs`) and a STALE `linescore.teams`.
            // If you want a live score, read `teams[].score` or the store's
            // `liveList[gamePk]`, never this. See `LiveGameCard.scoreboardRow`,
            // which reads the store for precisely this reason.
            teams:                linescore?.teams,
            scheduledInnings:     linescore?.scheduledInnings ?? 9,
            isTopInning:          (half ?? "").lowercased() == "top",
            balls:                linescore?.balls,
            strikes:              linescore?.strikes,
            outs:                 live.outs ?? linescore?.outs,
        )
        return Game(
            gamePk:        gamePk,
            gameDate:      gameDate,
            status:        newStatus,
            teams:         GameTeams(away: newAway, home: newHome),
            venue:         venue,
            linescore:     newLine,
            decisions:     decisions,
            bdlAwayTeamId: bdlAwayTeamId,
            bdlHomeTeamId: bdlHomeTeamId,
            bdlGameId:     bdlGameId,
            seasonType:    seasonType,
            seriesLine:    seriesLine,
            listedDoubleheaderGame: listedDoubleheaderGame,
        )
    }

    /// A `.final` copy of this game carrying the given authoritative score +
    /// linescore, preserving everything else (teams, venue, records, ids).
    /// Mirrors `merging(live:)` but forces the FINAL state. Used by the box
    /// score's end-transition to fold the last live snapshot (then the refetched
    /// box score) into a single coherent final `Game` that every display path
    /// reads uniformly — so `phase == .final` + a nil live snapshot flip the
    /// whole view to final at once, with no per-path suppression.
    func asFinal(awayScore: Int?, homeScore: Int?, linescore: Linescore?) -> Game {
        let finalStatus = GameStatus(
            abstractGameState: "Final",
            detailedState:     "Final",
            statusCode:        status.statusCode,
            codedGameState:    status.codedGameState,
        )
        // Derive the winner from the final score when both are known (nil on a
        // tie / unknown), so the scores-list winner styling is right if this
        // final game object ever flows back out.
        let awayWon: Bool? = {
            guard let a = awayScore, let h = homeScore, a != h else { return nil }
            return a > h
        }()
        let newAway = GameTeam(
            team: teams.away.team, score: awayScore ?? teams.away.score,
            leagueRecord: teams.away.leagueRecord,
            isWinner: awayWon ?? teams.away.isWinner,
            probablePitcher: teams.away.probablePitcher,
        )
        let newHome = GameTeam(
            team: teams.home.team, score: homeScore ?? teams.home.score,
            leagueRecord: teams.home.leagueRecord,
            isWinner: awayWon.map { !$0 } ?? teams.home.isWinner,
            probablePitcher: teams.home.probablePitcher,
        )
        return Game(
            gamePk:        gamePk,
            gameDate:      gameDate,
            status:        finalStatus,
            teams:         GameTeams(away: newAway, home: newHome),
            venue:         venue,
            linescore:     linescore ?? self.linescore,
            decisions:     decisions,
            bdlAwayTeamId: bdlAwayTeamId,
            bdlHomeTeamId: bdlHomeTeamId,
            bdlGameId:     bdlGameId,
            seasonType:    seasonType,
            seriesLine:    seriesLine,
            listedDoubleheaderGame: listedDoubleheaderGame,
        )
    }
}
