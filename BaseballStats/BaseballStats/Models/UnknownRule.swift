//
//  UnknownRule.swift
//  BaseballStats
//
//  The server's "unknown" rules, mirrored on the device so a sum the app
//  builds itself never turns an unknown into a short number.
//
//  ⚠️ A NULL IS NOT A ZERO. When balldontlie ships a line without its detail
//  (no doubles, no HBP, no SB), the server stores NULL and shows "—" for any
//  total built on it. The app sums game logs and season rows on its own in a
//  few places (Game Logs totals, the career row, today's overlay); each one
//  used `?? 0`, which printed a short total with no sign anything was missing.
//
//  The rules, exactly as the server applies them:
//    • Game logs, batting — the ACTIVITY RULE: a NULL double, triple, HBP, SF,
//      IBB or PA on a game with AB or BB makes the total unknown; on a game
//      with neither it reads as 0. SB and CS are the exception: unknown on
//      ANY game, because a pinch runner's line has no AB and no BB and is
//      exactly where a steal happens.
//      RBI and SO are NULL only where nobody recorded them (many 1898-1915
//      games), so any NULL is unknown.
//    • Game logs, pitching — every game is activity: any NULL is unknown
//      (earned runs weren't recorded in most 1903-1909 games).
//    • Careers — a total is unknown when a CURRENT-season row (a played one)
//      has the column NULL; a NULL in a PAST season is "not recorded" (SF
//      before 1954, say) and still reads as 0, as it always has. Only the
//      columns the server fills from the game logs can be unknown this way.
//    • WAR — Baseball-Reference's, stored through 2026 and no longer fetched:
//      a season AFTER 2026 with games but no WAR makes a WAR sum unknown; a
//      NULL in 2026 or earlier is "not rated" and reads as 0.
//

import Foundation

enum UnknownRule {

    // MARK: - Known arithmetic

    /// `a + b`, or nil when either is unknown.
    static func plus(_ a: Int?, _ b: Int?) -> Int? {
        guard let a, let b else { return nil }
        return a + b
    }

    // MARK: - Game logs

    /// Batting game-log fields whose NULL is unknown only on a game with AB or BB.
    static let battingActivityFields: Set<String> = ["doubles", "triples", "HBP", "SF", "IBB", "PA"]
    /// Batting game-log fields whose NULL is unknown on ANY game.
    static let battingAnyRowFields: Set<String> = ["SB", "CS"]

    /// True when this game's NULL in `field` makes a batting total unknown.
    static func battingUnknown(_ field: String, value: Int?, ab: Int?, bb: Int?) -> Bool {
        guard value == nil else { return false }
        if battingAnyRowFields.contains(field) { return true }
        guard battingActivityFields.contains(field) else { return false }
        return (ab ?? 0) > 0 || (bb ?? 0) > 0
    }

    /// Sum of one batting game-log field under the activity rule: nil when a
    /// game makes it unknown, otherwise the sum with a no-activity NULL as 0.
    static func battingSum(_ games: [GameLog], _ field: String, _ value: (GameLog) -> Int?) -> Int? {
        var total = 0
        for g in games {
            let v = value(g)
            if battingUnknown(field, value: v, ab: g.AB, bb: g.BB) { return nil }
            total += v ?? 0
        }
        return total
    }

    /// Sum of one game-log field that is NULL only where it wasn't recorded
    /// (pitching: every field; batting: SO and RBI): nil when any game has it NULL.
    static func recordedSum(_ games: [GameLog], _ value: (GameLog) -> Int?) -> Int? {
        var total = 0
        for g in games {
            guard let v = value(g) else { return nil }
            total += v
        }
        return total
    }

    /// A pitcher's W-L over games: nil when any game's decision is unknown
    /// (`result` NULL — balldontlie didn't ship the game's decisions).
    static func winLoss(_ games: [GameLog]) -> (w: Int, l: Int)? {
        guard !games.contains(where: { $0.result == nil }) else { return nil }
        return (games.filter { $0.result == "W" }.count, games.filter { $0.result == "L" }.count)
    }

    // MARK: - Decisions in a final

    /// Whether a FINAL game's balldontlie lines carry its decisions — the
    /// server's `_decisions_shipped`: some pitcher (a line with innings) has a
    /// win or a loss. balldontlie sends 0, not null, when it hasn't them, and a
    /// final always has a winner and a loser, so none at all means unshipped.
    static func decisionsShipped(_ lines: [BDLPlayerStat]) -> Bool {
        let pitchers = lines.filter { $0.ip != nil }
        return pitchers.isEmpty || pitchers.contains { ($0.wins ?? 0) > 0 || ($0.losses ?? 0) > 0 }
    }

    /// The decisions a pitcher's line from this game leaves unknown: W, L and
    /// SV for a final whose decisions weren't shipped; none for a live game
    /// (no decision yet is a real 0 until the final) or a final that has them.
    static func decisionUnknowns(gameLines: [BDLPlayerStat], isLive: Bool) -> Set<String> {
        (isLive || decisionsShipped(gameLines)) ? [] : ["W", "L", "SV"]
    }

    // MARK: - Careers

    /// Batting season columns the server fills from the game logs — the only
    /// ones a current season can leave unknown.
    static let battingSeasonUnknownable: Set<String> = ["PA", "HBP", "SF", "CS", "IBB", "GIDP", "SH"]
    /// Pitching season columns the server fills from the game logs.
    static let pitchingSeasonUnknownable: Set<String> = ["R", "HBP"]

    /// The server's current season: its calendar year.
    static var currentSeason: Int { CurrentSeason.year }

    /// A career (or multi-season) sum: nil when a played row of the current
    /// season has the column unknown, otherwise the sum with a past NULL as 0.
    /// `unknownable` false means the column is never unknown — the plain sum.
    static func careerSum<S>(
        _ seasons: [S], unknownable: Bool, currentSeason: Int = UnknownRule.currentSeason,
        year: (S) -> Int?, played: (S) -> Bool, value: (S) -> Int?
    ) -> Int? {
        var total = 0
        for s in seasons {
            if let v = value(s) { total += v; continue }
            if unknownable, (year(s) ?? 0) >= currentSeason, played(s) { return nil }
        }
        return total
    }

    /// The last season whose Baseball-Reference WAR the server stores (its
    /// `WAR_LAST_STORED_SEASON`). Only used for seasons served from those stored figures.
    static let warLastStoredSeason = 2026

    /// Negro Leagues circuits (the server's NEGRO_CIRCUITS): our WAR doesn't rate them yet. Their seasons read "—"
    /// and are left out of a WAR sum rather than making it unknown.
    static let warHiddenLeagues: Set<String> = ["NNL", "ECL", "ANL", "NSL", "EWL", "NN2", "NAL",
                                                "IND", "EAS", "WES", "NAC", "INT"]

    /// A WAR sum over seasons, matching the server's career rule season by season:
    ///   • our WAR (`source` set, "v1"): a hidden-league season is left out; any other season with no WAR makes the
    ///     sum unknown (nil) — the server already sends 0.0 for a season with nothing to rate
    ///   • the stored Baseball-Reference figures (`source` nil): nil when a season after `warLastStoredSeason` has
    ///     games but no WAR, otherwise the sum with a NULL as 0
    static func warSum<S>(
        _ seasons: [S], year: (S) -> Int?, games: (S) -> Int?, war: (S) -> Double?,
        league: (S) -> String?, source: (S) -> String?
    ) -> Double? {
        var total = 0.0
        var ours = false, counted = false
        for s in seasons {
            if source(s) != nil {
                ours = true
                if let l = league(s), warHiddenLeagues.contains(l) { continue }   // hidden first, as the server does
            }
            if let v = war(s) { total += v; counted = true; continue }
            if source(s) != nil { return nil }
            if (year(s) ?? 0) > warLastStoredSeason, (games(s) ?? 0) > 0 { return nil }
        }
        return (ours && !counted) ? nil : total          // only hidden seasons: no figure (the server agrees)
    }

    /// A career OPS+ or ERA+ from season values, matching the server's career rule (data_service career totals):
    /// the average over the seasons that have one, each weighted by `weight` (PA for OPS+, earned runs for ERA+),
    /// and unknown (nil) when a `counted` season has none — before 1898 there are no park factors, and a figure
    /// covering only part of the career would read as the whole. Negro Leagues seasons carry none and are left out
    /// (`warHiddenLeagues` is the same NEGRO_CIRCUITS list).
    static func plusCareer<S>(
        _ seasons: [S], value: (S) -> Double?, weight: (S) -> Double?,
        counted: (S) -> Bool, league: (S) -> String?
    ) -> Double? {
        var num = 0.0, den = 0.0
        for s in seasons {
            guard let v = value(s) else {
                if counted(s), !warHiddenLeagues.contains(league(s) ?? "") { return nil }
                continue
            }
            guard let w = weight(s), w > 0 else { continue }
            num += v * w
            den += w
        }
        return den > 0 ? num / den : nil
    }

    /// A season's earned runs as the career ERA+ weight: the stored ER, else ERA × IP / 9 for old rows whose ER was
    /// never filled (the server's fallback).
    static func earnedRunWeight(er: Int?, era: Double?, ip: Double?) -> Double? {
        if let er { return Double(er) }
        guard let era, let ip, ip > 0 else { return nil }
        return era * ip / 9
    }

    /// oWAR / dWAR sums: `warSum` over a part, and nil unless every counted season is our WAR — the stored
    /// Baseball-Reference parts don't add up and aren't shown.
    static func warPartSum<S>(
        _ seasons: [S], year: (S) -> Int?, games: (S) -> Int?, part: (S) -> Double?,
        league: (S) -> String?, source: (S) -> String?
    ) -> Double? {
        guard !seasons.isEmpty, seasons.allSatisfy({ source($0) != nil }) else { return nil }
        return warSum(seasons, year: year, games: games, war: part, league: league, source: source)
    }
}

// MARK: - Point-in-time records (box score, game card)

extension PitcherRecord {
    /// The record a decision line shows, `bump` added for a game the log
    /// hasn't absorbed: "12-6" for W or L, "31" for SV — or "—" when the
    /// server flags the count unknown (a game whose decisions balldontlie
    /// didn't ship). nil for any other tag.
    func figure(for tag: String, bump: Int) -> String? {
        switch tag {
        case "W":
            return (winsUnknown || lossesUnknown) ? "—" : "\(wins + bump)-\(losses)"
        case "L":
            return (winsUnknown || lossesUnknown) ? "—" : "\(wins)-\(losses + bump)"
        case "SV":
            return savesUnknown ? "—" : "\(saves + bump)"
        default:
            return nil
        }
    }
}

extension BatterStatsAtDate {
    enum Total { case homeRuns, doubles, triples }

    /// The season total a notable-plays line shows, `bump` added for a game
    /// the log hasn't absorbed — or "—" when the server flags it unknown (a
    /// NULL double or triple on a game with AB or BB; HR is never unknown).
    func figure(_ total: Total, bump: Int) -> String {
        switch total {
        case .homeRuns: return "\(homeRuns + bump)"
        case .doubles:  return doublesUnknown ? "—" : "\(doubles + bump)"
        case .triples:  return triplesUnknown ? "—" : "\(triples + bump)"
        }
    }
}
