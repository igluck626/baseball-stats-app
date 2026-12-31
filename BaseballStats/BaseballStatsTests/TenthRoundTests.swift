//
//  TenthRoundTests.swift
//  BaseballStatsTests
//
//  The tenth design audit (2026-12-31): a page with no connection says so, one
//  sentence for it everywhere, the bracket's year, and no empty rank lines.
//

import Foundation
import Testing
@testable import BaseballStats

@Suite("Tenth design audit", .serialized) @MainActor
struct TenthRoundTests {

    /// Refuses every request, as with no connection.
    private final class Offline: URLProtocol {
        override class func canInit(with request: URLRequest) -> Bool { true }
        override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
        override func stopLoading() {}
        override func startLoading() { client?.urlProtocol(self, didFailWithError: URLError(.notConnectedToInternet)) }
    }

    /// The schedule, answering or not.
    private final class Schedule: TeamScheduleProviding {
        var up = false

        func getTeamSchedule(bdlTeamId: Int, season: Int, fresh: Bool) async throws -> TeamScheduleResponse {
            guard up else { throw URLError(.notConnectedToInternet) }
            return try JSONDecoder().decode(TeamScheduleResponse.self, from: Data(#"{"teamId": 14, "season": 2026, "games": [], "seasonResult": {"state": "season_over"}}"#.utf8))
        }
    }

    private func session() -> URLSession {
        let c = URLSessionConfiguration.ephemeral
        c.protocolClasses = [Offline.self]
        return URLSession(configuration: c)
    }

    @Test func noConnectionIsNotNoGames() async {
        let schedule = Schedule()
        let api = APIClient(session: session())
        let vm = HomeViewModel(bdl: BallDontLieClient(session: session()), api: api, schedule: schedule)
        #expect(!vm.scheduleFailed && !vm.recordFailed)
        await vm.load(bdlTeamId: 14)
        await vm.loadAllNews(bdlTeamId: 14)
        #expect(vm.scheduleFailed && vm.recordFailed && vm.newsFailed && vm.didLoad)
        // An answer with no games is an answer, on the quiet reload too.
        schedule.up = true
        await vm.load(bdlTeamId: 14, quiet: true)
        #expect(!vm.scheduleFailed && vm.recordFailed)
    }

    @Test func oneSentenceForNoConnection() {
        let lost = URLError(.notConnectedToInternet)
        #expect(APIError.transport(underlying: lost).localizedDescription == "Check your connection and try again.")
        #expect(BallDontLieError.unknown.localizedDescription == "Check your connection and try again.")
    }

    @Test func theBracketsTitleSaysItsYear() {
        #expect(StandingsView.title(mode: .bracket, bracketSeason: 2026) == "2026 Postseason")
        #expect(StandingsView.title(mode: .standings, bracketSeason: 2026) == "Standings")
        #expect(StandingsView.title(mode: .bracket, bracketSeason: nil) == "Standings")
    }

    @Test func aRowWithNoRankKeepsNoLine() {
        #expect(!RankSlot.keepsLine([.outside, .unrankable], loaded: true))
        #expect(RankSlot.keepsLine([.outside, .rank(.mlb(3))], loaded: true))
        #expect(RankSlot.keepsLine([.outside, .unrankable], loaded: false), "held until the ranks arrive")
        #expect(!RankSlot.keepsLine([.unrankable], loaded: false), "a card that is never ranked")
    }

    @Test func formHidesOnceTheSeasonIsOver() throws {
        func result(_ state: String) throws -> SeasonResult {
            try JSONDecoder().decode(SeasonResult.self, from: Data(#"{"state": "\#(state)"}"#.utf8))
        }
        #expect(HomeGameUtils.showsForm(streak: "W3", lastTen: true, result: try result("in_progress")))
        #expect(HomeGameUtils.showsForm(streak: "W3", lastTen: true, result: nil))
        #expect(!HomeGameUtils.showsForm(streak: "W3", lastTen: true, result: try result("eliminated")))
        #expect(!HomeGameUtils.showsForm(streak: nil, lastTen: false, result: nil))
    }
}
