//
//  SeventhRoundTests.swift
//
//  Old games' colours and doubleheaders, the Scores calendar's reach, the pitch
//  count column, Compare's gold marks, and Ask's Try Again.
//

import Foundation
import SwiftUI
import Testing
@testable import BaseballStats

private func game(_ pk: Int, _ date: String, away: Int? = 1, home: Int? = 2, state: String = "Final",
                  awayAbbr: String = "KC", homeAbbr: String = "WSH") -> Game {
    func side(_ abbr: String) -> GameTeam {
        GameTeam(team: TeamInfo(id: 0, name: abbr, abbreviation: abbr), score: nil,
                 leagueRecord: nil, isWinner: nil, probablePitcher: nil)
    }
    return Game(gamePk: pk, gameDate: date,
                status: GameStatus(abstractGameState: state, detailedState: state, statusCode: nil, codedGameState: nil),
                teams: GameTeams(away: side(awayAbbr), home: side(homeAbbr)), venue: nil, linescore: nil,
                decisions: nil, bdlAwayTeamId: away, bdlHomeTeamId: home, bdlGameId: nil, seasonType: nil)
}

@Suite("Old games") @MainActor
struct OldGameTests {
    @Test func oldClubsFindTheirColour() {
        func code(_ a: String, _ y: Int) -> String? { TeamColors.clubCode(abbreviation: a, season: y) }
        #expect(code("KC", 1964) == "KC1")
        #expect(code("KC", 1985) == "KCA")
        #expect(code("WSH", 1924) == "WS1")
        #expect(code("WSH", 1964) == "WS2")
        #expect(code("WSH", 2019) == "WAS")
        #expect(code("WSH", 1899) == nil)
        #expect(code("LOU", 1899) == nil)
        #expect(code(nil as String? ?? "", 1964) == nil)
        for a in ["BAL", "MIN", "CHW", "DET", "CLE", "HOU", "PIT", "LAD", "NYM", "SF", "PHI", "STL", "CHC",
                  "NYG", "BRO", "SLB", "PHA", "BSN", "MLN", "MON", "CAL", "OAK", "SD", "TB", "TEX", "SEP"] {
            #expect(code(a, 1964) != nil, "\(a)")
        }
    }

    @Test func aProvidersTeamIdWinsOverTheSpelling() {
        let g = game(-19640730330301, "1964-07-30T00:00:00Z", away: 14, home: nil)
        #expect(g.colorCode(for: g.teams.away.team, bdlTeamId: 14) == bdlToLahmanTeamId[14])
        #expect(g.colorCode(for: g.teams.home.team, bdlTeamId: nil) == "WS2")
    }

    @Test func ourOwnDoubleheadersAreNumberedByTheirId() {
        #expect(game(-19640730330301, "1964-07-30T00:00:00Z").doubleheaderText == "Game 1")
        #expect(game(-19640730330302, "1964-07-30T00:00:00Z").doubleheaderText == "Game 2")
        #expect(game(-19640730330300, "1964-07-30T00:00:00Z").doubleheaderText == nil)
    }

    @Test func providerDoubleheadersAreNumberedByStart() {
        let games = Game.numberingDoubleheaders([
            game(12, "2026-07-04T23:05:00Z"), game(11, "2026-07-04T17:05:00Z"),
            game(13, "2026-07-05T17:05:00Z"),                       // next day, on its own
            game(14, "2026-07-04T17:05:00Z", away: 3, home: 4),     // another pair, once
        ])
        #expect(games.map(\.doubleheaderText) == ["Game 2", "Game 1", nil, nil])
    }

    @Test func aPostponedGameDoesNotMakeADoubleheader() {
        let games = Game.numberingDoubleheaders([
            game(21, "2026-07-04T17:05:00Z", state: "Postponed"), game(22, "2026-07-04T23:05:00Z")])
        #expect(games.allSatisfy { $0.doubleheaderText == nil })
    }

    @Test func aTableWithoutPitchCountsKeepsItsWidth() {
        let cols = BoxTableColumns.natural(name: 110)
        let without = cols.withoutPitchCount()
        #expect(without.pitching.pc == 0)
        #expect(abs(without.pitching.total - cols.pitching.total) < 0.001)
    }
}

@Suite("Scores calendar") @MainActor
struct ScoresCalendarTests {
    @Test func itReachesTheEndOfTheSeasonAhead() {
        let cal = Calendar.current
        func day(_ y: Int, _ m: Int, _ d: Int) -> Date { cal.date(from: DateComponents(year: y, month: m, day: d))! }
        #expect(ScoresViewModel.lastSelectableDate(from: day(2027, 5, 1)) == day(2027, 11, 15))
        #expect(ScoresViewModel.lastSelectableDate(from: day(2027, 11, 15)) == day(2027, 11, 15))
        #expect(ScoresViewModel.lastSelectableDate(from: day(2026, 12, 30)) == day(2027, 11, 15))
    }

    @Test func aDayToComeSaysNotListedYet() {
        let now = Date(), week = Calendar.current.date(byAdding: .day, value: 7, to: now)!
        #expect(ScoresView.noGamesText(for: week, now: now).contains("listed yet"))
        #expect(!ScoresView.noGamesText(for: now, now: now).contains("yet"))
    }
}

@Suite("Compare gold") @MainActor
struct CompareGoldTests {
    @Test func zerosAcrossTheRowGetNoGold() {
        #expect(!CompareBest.isBest(0, among: [0, 0], direction: .higherBetter))
        #expect(!CompareBest.isBest(0, among: [0, 0], direction: .lowerBetter))
    }
    @Test func countingStatsKeepTheirs() {
        #expect(CompareBest.isBest(2193, among: [4726, 2193], direction: .lowerBetter))
        #expect(CompareBest.isBest(740, among: [740, 451], direction: .higherBetter))
        #expect(CompareBest.isBest(0, among: [0, 3], direction: .lowerBetter))
        #expect(CompareBest.isBest(5, among: [5, 5], direction: .higherBetter), "a real tie marks both")
        #expect(!CompareBest.isBest(5, among: [5], direction: .higherBetter))
    }
    @Test func linesTellPlayersApart() {
        let pair = ["Pedro Martínez", "Ramón Martínez", "Greg Maddux"]
        #expect(CompareNames.short(pair[2], years: nil, among: pair) == "Maddux")
        #expect(CompareNames.short(pair[0], years: nil, among: pair) == "Pedro Martínez")
        let same = ["Ken Griffey", "Ken Griffey"]
        #expect(CompareNames.short(same[0], years: "1973–1991", among: same) == "Ken Griffey 1973–1991")
    }
}

/// No connection, counting requests. Static, so the suite is serialized.
private final class DeadServer: URLProtocol {
    nonisolated(unsafe) static var bodies = 0
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}
    override func startLoading() {
        Self.bodies += 1
        client?.urlProtocol(self, didFailWithError: URLError(.notConnectedToInternet))
    }
}

@Suite("Ask again", .serialized) @MainActor
struct AskAgainTests {
    @Test func tryAgainAsksInTheSameCard() async throws {
        let c = URLSessionConfiguration.ephemeral
        c.protocolClasses = [DeadServer.self]
        let vm = AskViewModel(api: APIClient(session: URLSession(configuration: c)))
        DeadServer.bodies = 0
        func failed() async throws {
            for _ in 0..<200 {
                if case .failed? = vm.exchanges.first?.state { return }
                try await Task.sleep(nanoseconds: 20_000_000)
            }
            Issue.record("never failed")
        }
        vm.ask("Who has the most MVPs?", playerId: 7)
        try await failed()
        let id = try #require(vm.exchanges.first?.id)
        let before = DeadServer.bodies
        vm.retry(id)
        #expect(vm.exchanges.first?.state.isLoading == true)
        vm.retry(id)                                     // already asking: nothing more
        try await failed()
        #expect(vm.exchanges.count == 1 && vm.exchanges.first?.playerId == 7)
        #expect(DeadServer.bodies > before)
    }
}
