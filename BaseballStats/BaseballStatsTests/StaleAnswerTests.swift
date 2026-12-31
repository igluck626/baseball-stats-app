//
//  StaleAnswerTests.swift
//  BaseballStatsTests
//
//  The pre-release audit's stale-answer and double-tap races (2026-12-01),
//  each reproduced over a stubbed network where the OLD request is the slow
//  one, so its answer lands last — the exact order that used to win:
//
//    • Game Logs: a slow 2019 answering after a switch to 2015 showed 2019's
//      games under a "2015" picker.
//    • Standings: the same with the year menu.
//    • Compare: two quick picks both passed the room-left / already-added
//      checks (five columns, one player twice); offline read as "has no
//      career stats".
//    • Home: a favourite-team switch kept the old team's record when the new
//      team's standings calls failed.
//

import Foundation
import Testing
@testable import BaseballStats

/// Answers by URL: `route` returns (delay seconds, HTTP status, body) or nil to fail the request
/// as offline. Static state, so the suite is serialized.
private final class StubRoutes: URLProtocol {
    nonisolated(unsafe) static var route: (URL) -> (Double, Int, String)? = { _ in nil }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url, let (delay, status, body) = Self.route(url) else {
            client?.urlProtocol(self, didFailWithError: URLError(.notConnectedToInternet)); return
        }
        DispatchQueue.global().asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self else { return }
            let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil)!
            self.client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            self.client?.urlProtocol(self, didLoad: Data(body.utf8))
            self.client?.urlProtocolDidFinishLoading(self)
        }
    }
    override func stopLoading() {}
}

private func stubbedSession() -> URLSession {
    let config = URLSessionConfiguration.ephemeral
    config.protocolClasses = [StubRoutes.self]
    return URLSession(configuration: config)
}

private func query(_ url: URL, _ name: String) -> String? {
    URLComponents(url: url, resolvingAgainstBaseURL: false)?
        .queryItems?.first { $0.name == name }?.value
}

private func player(_ id: Int, _ name: String, latest: Int = 2026) throws -> PlayerSearchResult {
    let json = #"{"player_id": \#(id), "name": "\#(name)", "mlb_debut": 2010, "latest_season": \#(latest)}"#
    return try JSONDecoder().decode(PlayerSearchResult.self, from: Data(json.utf8))
}

/// A one-season batting career with real plate work, so Compare accepts him as a batter.
private func careerJSON(_ id: Int) -> String {
    #"{"player_id": \#(id), "name": "P\#(id)", "seasons": [{"year": 2020, "G": 100, "PA": 400, "AB": 350, "H": 100}]}"#
}

@Suite(.serialized) @MainActor
struct StaleAnswerTests {

    @Test func gameLogsKeepTheSeasonOnThePicker() async throws {
        StubRoutes.route = { url in
            let season = query(url, "season") ?? "0"
            let body = #"{"player_id": 1, "season": \#(season), "games": []}"#
            return (season == "2019" ? 0.6 : 0.05, 200, body)        // the OLD pick is the slow one
        }
        let vm = GameLogsViewModel(player: try player(1, "A"), isPitcher: false,
                                   api: APIClient(session: stubbedSession()))
        vm.selectedSeason = 2019
        let slow = Task { await vm.load() }
        try await Task.sleep(nanoseconds: 50_000_000)
        vm.selectedSeason = 2015
        await vm.load()
        await slow.value
        #expect(vm.gameLogResponse?.season == 2015, "2019's late answer must not replace 2015's")
        #expect(vm.isLoading == false)
    }

    /// Moonlight Graham's 1905: a 404, or an empty list, leaves no splits table of dashes.
    @Test func aSeasonWithoutGameLogsShowsNoSplits() async throws {
        for (status, body, shows) in [(404, "{}", false), (200, #"{"player_id": 1, "season": 2019, "games": []}"#, false),
                                      (200, #"{"player_id": 1, "season": 2019, "games": [{"game_id": "g"}]}"#, true)] {
            StubRoutes.route = { _ in (0, status, body) }
            let vm = GameLogsViewModel(player: try player(1, "A"), isPitcher: false, api: APIClient(session: stubbedSession()))
            #expect(vm.showsSplits, "still to load")
            await vm.load()
            #expect(vm.showsSplits == shows, "\(status) \(body)")
        }
    }

    @Test func standingsKeepTheYearOnTheMenu() async throws {
        StubRoutes.route = { url in
            guard url.path.contains("/teams/standings") else { return (0, 404, "{}") }
            let year = query(url, "year") ?? "0"
            // Only the slow 2019 answer carries a timestamp, so it shows if it wins.
            let stamp = year == "2019" ? #", "last_updated": "2019-10-01T00:00:00Z""# : ""
            return (year == "2019" ? 0.6 : 0.05, 200, #"{"year": \#(year), "standings": []\#(stamp)}"#)
        }
        let session = stubbedSession()
        let vm = StandingsViewModel(api: APIClient(session: session), bdl: BallDontLieClient(session: session))
        vm.selectedYear = 2019
        let slow = Task { await vm.loadStandings() }
        try await Task.sleep(nanoseconds: 50_000_000)
        vm.selectedYear = 2015
        await vm.loadStandings()
        await slow.value
        #expect(vm.selectedYear == 2015)
        #expect(vm.lastUpdated == nil, "2019's late answer must not replace 2015's")
        #expect(vm.error == nil && vm.isLoading == false)
    }

    @Test func compareNeverPassesFourOrAddsTwice() async throws {
        StubRoutes.route = { url in
            let id = url.pathComponents.dropFirst(2).first.flatMap(Int.init) ?? 0
            return (0.2, 200, careerJSON(id))
        }
        let vm = PlayerCompareViewModel(api: APIClient(session: stubbedSession()))
        for id in 1...3 { await vm.add(try player(id, "P\(id)")) }
        #expect(vm.players.count == 3)
        // Two quick picks at three players, and the same player picked twice.
        let p4 = try player(4, "P4"), p5 = try player(5, "P5")
        async let a: Void = vm.add(p4)
        async let b: Void = vm.add(p5)
        _ = await (a, b)
        #expect(vm.players.count == PlayerCompareViewModel.maxPlayers, "never more than four columns")

        let fresh = PlayerCompareViewModel(api: APIClient(session: stubbedSession()))
        let p7 = try player(7, "P7")
        async let c: Void = fresh.add(p7)
        async let d: Void = fresh.add(p7)
        _ = await (c, d)
        #expect(fresh.players.map(\.id) == [7], "one player, once")
    }

    @Test func compareSaysOfflineNotNoCareer() async throws {
        StubRoutes.route = { _ in nil }                               // every request fails: offline
        let vm = PlayerCompareViewModel(api: APIClient(session: stubbedSession()))
        await vm.add(try player(1, "Mike Trout"))
        #expect(vm.players.isEmpty)
        #expect(vm.addError?.contains("Couldn't load Mike Trout's stats") == true, "\(vm.addError ?? "nil")")

        StubRoutes.route = { _ in (0, 404, #"{"detail": "not found"}"#) }  // a real "no such career"
        await vm.add(try player(2, "Nobody"))
        #expect(vm.addError?.contains("has no") == true, "\(vm.addError ?? "nil")")
    }

    @Test func homeTeamSwitchDropsTheOldTeamsRecord() async throws {
        StubRoutes.route = { _ in nil }                               // the new team's standings calls fail
        let session = stubbedSession()
        let vm = HomeViewModel(bdl: BallDontLieClient(session: session), api: APIClient(session: session))
        await vm.load(bdlTeamId: 10)
        vm.teamRecord = TeamRecord(wins: 90, losses: 72, pct: nil)    // team 10's record on screen
        vm.teamStreakCode = "W3"
        await vm.load(bdlTeamId: 20)
        #expect(vm.teamRecord == nil, "team 20 must not show team 10's record")
        #expect(vm.teamStreakCode == nil)

        vm.teamRecord = TeamRecord(wins: 50, losses: 40, pct: nil)
        await vm.load(bdlTeamId: 20, quiet: true)                     // same team, failed refresh
        #expect(vm.teamRecord?.wins == 50, "a failed refresh of the same team keeps the last good record")
    }
}
