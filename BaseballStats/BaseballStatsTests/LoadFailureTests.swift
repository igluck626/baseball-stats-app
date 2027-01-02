//
//  LoadFailureTests.swift
//
//  A failed request says so instead of reading as "none", and a past season's
//  wild cards are the clubs that played in that postseason.
//

import Foundation
import Testing
@testable import BaseballStats

/// Answers from `route`; a nil answer is a lost connection. Static, so the
/// suite is serialized.
private final class StubServer: URLProtocol {
    nonisolated(unsafe) static var route: (URL) -> (Int, String)? = { _ in nil }
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}
    override func startLoading() {
        guard let url = request.url, let (status, body) = Self.route(url) else {
            client?.urlProtocol(self, didFailWithError: URLError(.notConnectedToInternet)); return
        }
        let r = HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil)!
        client?.urlProtocol(self, didReceive: r, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
}

private func api() -> APIClient {
    let c = URLSessionConfiguration.ephemeral
    c.protocolClasses = [StubServer.self]
    return APIClient(session: URLSession(configuration: c))
}

private func team(_ id: String, clinch: String? = nil, rank: Int? = nil) throws -> TeamStanding {
    let mark = clinch.map { #","clinch_indicator":"\#($0)""# } ?? ""
    let place = rank.map { #","rank":\#($0)"# } ?? ""
    return try JSONDecoder().decode(TeamStanding.self, from: Data(#"{"team_id":"\#(id)"\#(mark)\#(place)}"#.utf8))
}

@Suite("Load failures", .serialized) @MainActor
struct LoadFailureTests {

    @Test func teamHistoryAndAwardsTellFailedFromNone() async {
        let vm = HomeViewModel(api: api())
        #expect(vm.historyPhase == .pending && vm.awardsPhase == .pending)
        StubServer.route = { _ in nil }
        await vm.loadTeamHistory(bdlTeamId: 14)
        #expect(vm.historyPhase == .failed && vm.awardsPhase == .failed)
        StubServer.route = { _ in (404, "{}") }
        await vm.loadTeamHistory(bdlTeamId: 14)
        #expect(vm.historyPhase == .loaded && vm.awardsPhase == .loaded, "a 404 is none, not a failure")
        // A later failure keeps what is loaded.
        StubServer.route = { _ in nil }
        await vm.loadTeamHistory(bdlTeamId: 14)
        #expect(vm.historyPhase == .loaded)
    }

    @Test func rosterAndLeadersTellFailedFromNone() async {
        let vm = HomeViewModel(api: api())
        StubServer.route = { _ in nil }
        await vm.loadRoster(bdlTeamId: 14)
        #expect(vm.rosterPhase == .failed)
        await vm.loadTeamLeaders(bdlTeamId: 14)
        #expect(vm.teamLeaders != nil && vm.teamLeaders?.batting == nil)
        #expect(await vm.loadTeamLeaderboard(bdlTeamId: 14, stat: "WAR", playerType: "batter") == nil)
        StubServer.route = { _ in (404, "{}") }
        await vm.loadTeamLeaders(bdlTeamId: 14)
        #expect(vm.teamLeaders?.batting?.isEmpty == true)
        #expect(await vm.loadTeamLeaderboard(bdlTeamId: 14, stat: "WAR", playerType: "batter")?.isEmpty == true)
    }

    @Test func aFailedPullKeepsTheLeaders() async {
        let vm = LeaderboardsViewModel(api: api())
        StubServer.route = { _ in
            (200, #"{"stat":"WAR","year":2026,"player_type":"batter","mode":"season","leaders":[{"rank":1,"value":9.1,"year":2026,"player":{"player_id":1,"name":"A"}}]}"#)
        }
        await vm.load()
        #expect(vm.entries.count == 1)
        StubServer.route = { _ in nil }
        await vm.refresh()
        #expect(vm.entries.count == 1 && vm.error == nil && !vm.isLoading, "a failed pull keeps the rows")
        await vm.load()
        #expect(vm.entries.isEmpty && vm.error != nil)
    }

    @Test func pastWildCardsAreWhoPlayedOn() async throws {
        // 2016 AL: Toronto and Baltimore got in; Detroit, third, did not.
        let al = try ["TOR", "BAL", "DET", "SEA"].map { try team($0) }
        let played: Set = ["TOR", "BAL", "TEX", "CLE", "BOS"]
        #expect(StandingsViewModel.wildcardHolders(al, year: 2016, postseasonTeams: played) == ["TOR", "BAL"])
        #expect(StandingsViewModel.wildcardHolders(al, year: 2016, postseasonTeams: nil).isEmpty)
        // 2020 took five clubs a league besides the division winners.
        let five = try ["CHA", "CLE", "NYA", "TOR", "HOU", "SEA"].map { try team($0) }
        #expect(StandingsViewModel.wildcardHolders(
            five, year: 2020, postseasonTeams: ["CHA", "CLE", "NYA", "TOR", "HOU", "MIN"]).count == 5)
    }

    @Test func thisSeasonsWildCardsAreTheMarksOrTheTopThree() throws {
        let now = StandingsViewModel.currentYear
        let race = try ["A", "B", "C", "D"].map { try team($0) }
        #expect(StandingsViewModel.wildcardHolders(race, year: now, postseasonTeams: nil) == ["A", "B", "C"])
        let tied = [try team("A", clinch: "y"), try team("B", clinch: "y"),
                    try team("C", clinch: "e"), try team("D", clinch: "y")]
        #expect(StandingsViewModel.wildcardHolders(tied, year: now, postseasonTeams: nil) == ["A", "B", "D"])
    }

    @Test func divisionTablesTintEveryPlayoffClub() throws {
        let now = StandingsViewModel.currentYear
        let east = [try team("A", rank: 1), try team("B", rank: 2)], west = [try team("C", rank: 1), try team("D", rank: 2)]
        let race = [east[1], west[1]] + (try ["E", "F"].map { try team($0) })
        // This season: each division's leader and the three wild cards.
        #expect(StandingsViewModel.playoffTeams(["E": east, "W": west], contenders: race, year: now,
                                                postseasonTeams: nil) == ["A", "B", "C", "D", "E"])
        // A past one: whoever played on in this league, and nobody while that is unknown.
        #expect(StandingsViewModel.playoffTeams(["E": east, "W": west], contenders: race, year: 2016,
                                                postseasonTeams: ["A", "D", "Z"]) == ["A", "D"])
        #expect(StandingsViewModel.playoffTeams(["E": east, "W": west], contenders: race, year: 2016,
                                                postseasonTeams: nil).isEmpty)
    }

    @Test func standingsAskWhoPlayedInAPastPostseason() async {
        StubServer.route = { url in
            url.path.contains("standings")
                ? (200, #"{"year":2016,"standings":[]}"#)
                : (200, #"{"year":2016,"series":[{"round_code":"ALWC","round":"AL Wild Card","winner":"TOR","loser":"BAL"}]}"#)
        }
        let vm = StandingsViewModel(api: api())
        vm.selectedYear = 2016
        await vm.loadStandings()
        #expect(vm.postseasonTeams == ["TOR", "BAL"])
    }
}
