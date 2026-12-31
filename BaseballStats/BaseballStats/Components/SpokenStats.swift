//
//  SpokenStats.swift
//  BaseballStats
//
//  What VoiceOver says for a stat. The tables print a bare number under a short
//  heading a screen away, so read aloud they were "3, 0, 0, 0, 1, 1". Each row
//  says its numbers with their names instead: "3 at bats, no runs, 1 walk".
//

import SwiftUI

typealias StatCell = (stat: String, value: String)

enum SpokenStats {
    /// Said after the number: one, and more than one.
    private static let counts: [String: (one: String, many: String)] = [
        "W": ("win", "wins"), "L": ("loss", "losses"), "SV": ("save", "saves"), "HLD": ("hold", "holds"),
        "G": ("game", "games"), "GS": ("start", "starts"), "GF": ("game finished", "games finished"),
        "CG": ("complete game", "complete games"), "SHO": ("shutout", "shutouts"),
        "PA": ("plate appearance", "plate appearances"), "AB": ("at bat", "at bats"), "R": ("run", "runs"),
        "H": ("hit", "hits"), "2B": ("double", "doubles"), "3B": ("triple", "triples"),
        "HR": ("home run", "home runs"), "RBI": ("RBI", "RBI"), "TB": ("total base", "total bases"),
        "SB": ("stolen base", "stolen bases"), "BB": ("walk", "walks"),
        "IBB": ("intentional walk", "intentional walks"), "SO": ("strikeout", "strikeouts"),
        "HBP": ("hit by pitch", "hit by pitch"), "SH": ("sacrifice hit", "sacrifice hits"),
        "SF": ("sacrifice fly", "sacrifice flies"), "GIDP": ("double play grounded into", "double plays grounded into"),
        "ER": ("earned run", "earned runs"), "BK": ("balk", "balks"), "WP": ("wild pitch", "wild pitches"),
        "BF": ("batter faced", "batters faced"), "PC": ("pitch", "pitches"), "IP": ("innings", "innings"),
        "E": ("error", "errors"),
    ]

    /// Said before the number.
    private static let names: [String: String] = [
        "AVG": "batting average", "OBP": "on-base percentage", "SLG": "slugging", "OPS+": "OPS plus",
        "ERA+": "ERA plus", "WHIP": "whip", "WAR": "war", "oWAR": "offensive war", "dWAR": "defensive war",
        "CS": "caught stealing", "K%": "strikeout rate", "BB%": "walk rate", "PCT": "winning percentage",
        "W-L%": "winning percentage", "RDIFF": "run differential", "L10": "last 10", "HOME": "home", "AWAY": "away",
        "H/9": "hits per nine", "HR/9": "home runs per nine", "BB/9": "walks per nine", "SO/9": "strikeouts per nine",
        "K/9": "strikeouts per nine", "SO/BB": "strikeouts per walk",
    ]

    private static let decisions = ["W": "win", "L": "loss", "S": "save", "H": "hold"]

    /// The stat by itself, for a heading or a card: "home runs".
    static func name(_ stat: String) -> String { counts[stat]?.many ?? names[stat] ?? stat }

    /// "44 home runs", "batting average .301"; nil for a figure that isn't there.
    static func phrase(_ stat: String, _ raw: String) -> String? {
        let value = raw.replacingOccurrences(of: "†", with: "")
        guard !value.isEmpty, value != "—", value != "-" else { return nil }
        switch stat {
        case "DEC":
            return decisions[value] ?? "record \(record(value))"
        case "STRK":
            guard let first = value.first, first == "W" || first == "L" else { return "streak \(value)" }
            let run = value.dropFirst() == "1" ? "the last game" : "\(value.dropFirst()) in a row"
            return (first == "W" ? "won " : "lost ") + run
        case "W-L":
            let sides = value.split(separator: "-").map(String.init)
            return sides.count == 2 ? line([("W", sides[0]), ("L", sides[1])]) : "record \(record(value))"
        case "WCGB":
            return value.hasPrefix("+") ? "\(games(String(value.dropFirst()))) ahead for the wild card"
                                        : "\(games(value)) back of the wild card"
        case "GB":
            return "\(games(value)) back"
        case "L10", "HOME", "AWAY":
            return "\(names[stat]!) \(record(value))"
        default:
            if let noun = counts[stat] {
                return value == "0" ? "no \(noun.many)" : "\(value) \(value == "1" ? noun.one : noun.many)"
            }
            return "\(name(stat)) \(value)"
        }
    }

    /// A row's numbers in order, the missing ones left out. `leaders` is a season's
    /// league ("league") and major-league ("majors") leads, by stat.
    static func line(_ cells: [StatCell], leaders: [String: String]? = nil) -> String {
        let said = cells.compactMap { c -> String? in
            guard let p = phrase(c.stat, c.value) else { return nil }
            switch leaders?[c.stat] {
            case "majors": return p + ", led the majors"
            case "league": return p + ", led the league"
            default: return p
            }
        }
        return said.isEmpty ? "No stats" : said.joined(separator: ", ")
    }

    /// "9 games" for the "9.0" of a games-back column.
    private static func games(_ s: String) -> String {
        let n = s.hasSuffix(".0") ? String(s.dropLast(2)) : s
        return "\(n) \(n == "1" ? "game" : "games")"
    }

    /// "50-31" as "50 and 31", not "50 dash 31".
    static func record(_ s: String) -> String { s.replacingOccurrences(of: "-", with: " and ") }

    /// A club's line of a linescore: its totals, then its innings.
    static func linescore(runs: [String], totals: [String]) -> String {
        let innings = runs.reversed().drop { $0 == "—" }.reversed()
        let line = Self.line(Array(zip(["R", "H", "E"], totals)).map { (stat: $0.0, value: $0.1) })
        guard !innings.isEmpty else { return line }
        return line + ". Runs by inning: " + innings.map { $0 == "—" ? "none" : $0 }.joined(separator: ", ")
    }

    /// The codes the tables print that the full-name list doesn't have.
    private static let printed = ["SF": "SFN", "SD": "SDN", "TB": "TBA", "KC": "KCA", "WSH": "WAS"]

    /// "New York Yankees" for "NYY" or "NYA"; the code itself for a club with no name on file.
    static func club(_ code: String?) -> String {
        guard let code, !code.isEmpty, code != "—" else { return "Unknown club" }
        return teamFullName(for: code) ?? printed[code].flatMap(teamFullName(for:)) ?? code
    }

    private static let months = ["January", "February", "March", "April", "May", "June", "July", "August",
                                 "September", "October", "November", "December"]

    /// "September 14, at New York Mets".
    static func game(date: String?, homeAway: String?, opponent: String) -> String {
        let parts = (date ?? "").split(separator: "-").compactMap { Int($0) }
        let day = parts.count == 3 && (1...12).contains(parts[1]) ? "\(months[parts[1] - 1]) \(parts[2])" : "Date unknown"
        return "\(day), \(homeAway == "A" ? "at" : "against") \(opponent)"
    }

    /// "W 8-3", "SV 12" from a box score as a listener would hear it.
    static func decision(_ tag: String) -> String {
        let words = tag.trimmingCharacters(in: CharacterSet(charactersIn: "()")).split(separator: " ", maxSplits: 1)
        let what = ["W": "winning pitcher", "L": "losing pitcher", "SV": "save"][words.first.map(String.init) ?? ""]
        guard let what else { return tag }
        guard words.count > 1, words[1] != "—" else { return what }
        return words[0] == "SV" ? "\(what) number \(words[1])" : "\(what), \(record(String(words[1])))"
    }
}

extension View {
    /// A table row as one VoiceOver stop: whose it is, then its numbers by name.
    /// The row's other half is hidden from VoiceOver. For a row that isn't a
    /// `Button` or a link; those take `spokenLabel`.
    func spokenRow(_ label: String, _ value: String) -> some View {
        accessibilityElement(children: .ignore)
            .accessibilityLabel(label)
            .accessibilityValue(value)
            .accessibilityAddTraits(.isStaticText)
    }

    func spokenLabel(_ label: String, _ value: String) -> some View {
        accessibilityLabel(label).accessibilityValue(value)
    }
}
