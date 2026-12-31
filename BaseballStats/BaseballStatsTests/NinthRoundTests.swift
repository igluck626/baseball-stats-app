//
//  NinthRoundTests.swift
//  BaseballStatsTests
//
//  The ninth design audit (2026-12-30): what VoiceOver says for a row of numbers,
//  tables that reach their card's edge, and players from before the game logs.
//

import Foundation
import Testing
@testable import BaseballStats

@MainActor
struct NinthRoundTests {

    private func player(debut: Int, last: Int) throws -> PlayerSearchResult {
        let json = #"{"player_id": 1, "name": "P", "mlb_debut": \#(debut), "mlb_last_season": \#(last), "latest_season": \#(last)}"#
        return try JSONDecoder().decode(PlayerSearchResult.self, from: Data(json.utf8))
    }

    @Test func aRowSaysEachNumberWithItsName() {
        #expect(SpokenStats.line([("AB", "3"), ("R", "0"), ("H", "1"), ("RBI", "0"), ("AVG", ".301"), ("OPS", "—")])
                == "3 at bats, no runs, 1 hit, no RBI, batting average .301")
        #expect(SpokenStats.line([("W", "100"), ("L", "62†"), ("GB", "—"), ("WCGB", "+3.0"), ("L10", "8-2"), ("STRK", "L1")])
                == "100 wins, 62 losses, 3 games ahead for the wild card, last 10 8 and 2, lost the last game")
        #expect(SpokenStats.line([("DEC", "W"), ("IP", "6.2")]) == "win, 6.2 innings")
        #expect(SpokenStats.phrase("GB", "1.0") == "1 game back" && SpokenStats.phrase("GB", "2.5") == "2.5 games back")
        #expect(SpokenStats.phrase("W-L", "310-194") == "310 wins, 194 losses")
        #expect(SpokenStats.line([("DEC", "3-1")]) == "record 3 and 1")
        #expect(SpokenStats.line([("HR", "—"), ("AB", "")]) == "No stats")
    }

    @Test func aSeasonsLeadsAreSaid() {
        #expect(SpokenStats.line([("HR", "73"), ("BB", "177"), ("SO", "93")], leaders: ["HR": "majors", "BB": "league"])
                == "73 home runs, led the majors, 177 walks, led the league, 93 strikeouts")
    }

    @Test func aLinescoreSaysTotalsThenInningsPlayed() {
        #expect(SpokenStats.linescore(runs: ["0", "2", "—", "1", "—", "—"], totals: ["3", "7", "1"])
                == "3 runs, 7 hits, 1 error. Runs by inning: 0, 2, none, 1")
        #expect(SpokenStats.linescore(runs: ["—", "—"], totals: ["—", "—", "—"]) == "No stats")
    }

    /// Every code the tables print is a club's name aloud.
    @Test func clubsAreSaidByName() {
        for code in lahmanToBDLTeamId.keys {
            #expect(SpokenStats.club(code).contains(" ") || SpokenStats.club(code) == "Athletics", "\(code)")
            let printed = teamAbbreviation(for: code)
            #expect(SpokenStats.club(printed).contains(" ") || SpokenStats.club(printed) == "Athletics", "\(printed)")
        }
        #expect(SpokenStats.club(nil) == "Unknown club")
    }

    @Test func gamesAndDecisionsAreWords() {
        #expect(SpokenStats.game(date: "2026-09-14", homeAway: "A", opponent: "New York Mets") == "September 14, at New York Mets")
        #expect(SpokenStats.decision("(W 8-3)") == "winning pitcher, 8 and 3")
        #expect(SpokenStats.decision("(SV 12)") == "save number 12")
        #expect(SpokenStats.decision("(L)") == "losing pitcher")
    }

    /// Columns widen to the card's edge and never go under their own width.
    @Test func aShortTableReachesItsCardsEdge() {
        let columns = SplitsLayout.columns(isPitcher: true), padding = SplitsLayout.padding(isPitcher: true) + 12
        let k = FilledColumns<Never>.stretch(available: 608, columns: columns, padding: padding)
        #expect(abs(columns * k + padding - 608) < 0.001)
        #expect(FilledColumns<Never>.stretch(available: 200, columns: columns, padding: padding) == 1)
        #expect(FilledColumns<Never>.stretch(available: 0, columns: columns, padding: padding) == 1)
    }

    /// 1,763 players retired before 1898, and each was offered his last season to 1898.
    @Test func aPlayerFromBeforeTheGameLogsHasNoSeasonMenu() throws {
        #expect(GameLogsViewModel(player: try player(debut: 1881, last: 1891), isPitcher: true).playedBeforeGameLogs)
        let young = GameLogsViewModel(player: try player(debut: 1890, last: 1911), isPitcher: true)
        #expect(!young.playedBeforeGameLogs)
        #expect(young.seasonLowerBound == 1898 && young.seasonUpperBound == 1911)
        #expect(!GameLogsViewModel(player: try player(debut: 1890, last: 1898), isPitcher: true).playedBeforeGameLogs)
    }

    @Test func anEmptyLeaderListSaysWhy() {
        #expect(StatLeaderGroup(stat: "ERA", cards: []).emptyNote == "No qualifying pitchers")
        #expect(StatLeaderGroup(stat: "OPS", cards: []).emptyNote == "No qualifying hitters")
        #expect(StatLeaderGroup(stat: "HR", cards: []).emptyNote == "No leaders yet")
    }
}
