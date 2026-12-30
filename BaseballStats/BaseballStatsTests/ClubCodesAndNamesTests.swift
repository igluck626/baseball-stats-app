//
//  ClubCodesAndNamesTests.swift
//
//  One list of club codes on every screen, a name for every 1800s club, years
//  beside players who share a name, and the official ERA on a Season line.
//

import Foundation
import SwiftUI
import Testing
@testable import BaseballStats

@MainActor
@Suite("Club codes and names")
struct ClubCodesAndNamesTests {
    /// Every opponent code in our game logs, 1898-2026 (read from the database 2026-12-30).
    private static let gameLogCodes = """
        ANA ARI ATH ATL BAL BLA BLF BLN BOS BRF BRO BSN BUF CAL CHA CHC CHF CHN CHW CIN CL4 CLE COL DET FLO HOU \
        IND KC KC1 KCA KCF LAA LAD LAN LS3 MIA MIL MIN MLA MLN MON NEW NY1 NYA NYM NYN NYY OAK PHA PHI PIT PTF \
        SD SDN SE1 SEA SF SFN SLA SLF SLN STL TB TBA TEX TOR WAS WS1 WS2 WSH WSN
        """.split(separator: " ").map(String.init)

    @Test func noGameLogShowsADatabaseCode() {
        for code in Self.gameLogCodes {
            let shown = teamAbbreviation(for: code, season: 1990)
            let lettersOnly = shown.allSatisfy { $0.isLetter }
            #expect(lettersOnly, "\(code) shows as \(shown)")
        }
        let modern = ["CHA": "CHW", "CHN": "CHC", "SLN": "STL", "ANA": "LAA", "KCA": "KC", "LAN": "LAD", "NYN": "NYM",
                      "NYA": "NYY", "SDN": "SD", "SFN": "SF", "TBA": "TB", "WAS": "WSH", "FLO": "FLA", "CL4": "CLV"]
        for (code, shown) in modern { #expect(teamAbbreviation(for: code, season: 2005) == shown) }
    }

    @Test func aCodeAlreadyShownIsLeftAlone() {
        for code in Self.gameLogCodes {
            let once = teamAbbreviation(for: code, season: 1990)
            #expect(teamAbbreviation(for: once, season: 1990) == once, "\(code)")
        }
    }

    @Test func theFirstClubsHaveNames() {
        #expect(teamFullName(for: "CL4") == "Cleveland Spiders")
        #expect(teamFullName(for: "PRO") == "Providence Grays")
        #expect(teamFullName(for: "BFN") == "Buffalo Bisons")
        #expect(teamFullName(for: "BLN") == "Baltimore Orioles")
        #expect(teamFullName(for: "FLO") == "Florida Marlins")
        #expect(teamFullName(for: "ZZ9") == nil)
    }

    @Test func thirtyClubsStillInThePicker() {
        #expect(MLBTeamCatalog.all.count == 30)
        #expect(Set(MLBTeamCatalog.all.map(\.fullName)).count == 30)
        let marlins = MLBTeamCatalog.all.first { $0.fullName == "Miami Marlins" }
        #expect(marlins?.abbreviation == "MIA")
    }

    private func player(_ id: Int, _ name: String, _ from: Int, _ to: Int) throws -> PlayerSearchResult {
        try JSONDecoder().decode(PlayerSearchResult.self, from: Data("""
            {"player_id": \(id), "name": "\(name)", "mlb_debut": \(from), "latest_season": \(to)}
            """.utf8))
    }

    @Test func onlySharedNamesTakeYears() throws {
        let sr = try player(1, "Ken Griffey", 1973, 1991), jr = try player(2, "Ken Griffey", 1989, 2010)
        let other = try player(3, "Ken Caminiti", 1987, 2001)
        let shared = PlayerSearchResult.sharedNames(in: [sr, jr, other])
        #expect(sr.sharesName(in: shared) && jr.sharesName(in: shared) && !other.sharesName(in: shared))
        #expect(jr.careerYears == "1989–2010")
        // The same man twice, as on an All-Time board, shares his name with nobody.
        #expect(PlayerSearchResult.sharedNames(in: [jr, jr, other]).isEmpty)
        // An accent is not a difference a reader would notice.
        let a = try player(4, "José Ramírez", 2013, 2026), b = try player(5, "Jose Ramirez", 1980, 1981)
        #expect(a.sharesName(in: PlayerSearchResult.sharedNames(in: [a, b])))
    }

    @Test func theSeasonLineTakesTheOfficialEarnedRuns() throws {
        let row = try JSONDecoder().decode(PitcherCareerSeason.self, from: Data(#"{"year": 1911, "ER": 53, "ERA": 3.78}"#.utf8))
        func line(_ er: Int?, year: Int = 1911, now: Int = 2026) -> OfficialEarnedRuns? {
            .differing(from: er, year: year, currentYear: now, in: [row])
        }
        #expect(line(61) == OfficialEarnedRuns(er: 53, era: 3.78))
        #expect(line(nil) == OfficialEarnedRuns(er: 53, era: 3.78))     // not recorded in the games
        #expect(line(53) == nil)                                        // they agree: no note
        #expect(line(61, year: 1912) == nil)                            // no season row
        #expect(line(61, now: 1911) == nil)                             // the season being played
    }

    @Test func discLettersReadOnEveryClubsColour() throws {
        for club in MLBTeamCatalog.all {
            let fill = try #require(TeamColors.color(for: club.lahmanCode))
            #expect(contrast(fill, fill.letterColor) >= 3, "\(club.abbreviation)")
        }
    }

    private func contrast(_ a: Color, _ b: Color) -> Double {
        func l(_ c: Color) -> Double {
            var r: CGFloat = 0, g: CGFloat = 0, bl: CGFloat = 0, al: CGFloat = 0
            UIColor(c).getRed(&r, green: &g, blue: &bl, alpha: &al)
            func f(_ v: CGFloat) -> Double { v <= 0.04045 ? Double(v) / 12.92 : pow((Double(v) + 0.055) / 1.055, 2.4) }
            return 0.2126 * f(r) + 0.7152 * f(g) + 0.0722 * f(bl)
        }
        let (x, y) = (l(a), l(b))
        return (max(x, y) + 0.05) / (min(x, y) + 0.05)
    }

    @Test func summedThirdsOfAnInningDoNotLoseAnOut() {
        // Nolan Ryan's seasons as stored: thirds cut to three decimals.
        let seasons = [3, 134, 89.333, 131.667, 152, 284, 326, 332.667, 198, 284.333, 299, 234.667, 222.667, 233.667,
                       149, 250.333, 196.333, 183.667, 232, 178, 211.667, 220, 239.333, 204, 173, 157.333, 66.333]
        #expect(StatNumber.innings(seasons.reduce(0, +)) == "5,386.0")
    }
}
