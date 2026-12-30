//
//  WaitingAnswersTests.swift
//
//  A screen waiting for an answer says so: Search never says "No Results" for
//  a query it hasn't run, and Leaders knows its rows are the last choice's.
//

import Foundation
import Testing
@testable import BaseballStats

/// Answers every request after `delay`: no players for a search, one 9.1 leader for a board.
private final class SlowServer: URLProtocol {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}
    override func startLoading() {
        guard let url = request.url else { return }
        let body = url.path.hasSuffix("/leaderboards")
            ? #"{"stat":"WAR","player_type":"batter","leaders":[{"rank":1,"value":9.1,"year":2026,"player":{"player_id":1,"name":"A Player"}}]}"#
            : #"{"query":"q","results":[]}"#
        let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
}

@MainActor
@Suite("Waiting for an answer")
struct WaitingAnswersTests {
    private var api: APIClient {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [SlowServer.self]
        return APIClient(session: URLSession(configuration: config))
    }

    @Test func searchWaitsFromTheFirstKeystroke() async {
        let vm = SearchViewModel(api: api)
        #expect(!vm.isWaiting)
        vm.searchText = "B"
        #expect(!vm.isWaiting, "one letter is never searched")
        vm.searchText = "Babe Ruth"
        #expect(vm.isWaiting, "typed, and not searched yet: the debounce is still running")
        await vm.search()
        #expect(!vm.isWaiting && vm.results.isEmpty, "answered: now \"No Results\" is true")
        vm.searchText = "Babe Ruth "
        #expect(!vm.isWaiting, "a trailing space is the same question")
        vm.searchText = "Babe Ruth J"
        #expect(vm.isWaiting)
    }

    @Test func leadersKnowTheirRowsAreTheLastChoices() async {
        let vm = LeaderboardsViewModel(api: api)
        await vm.load()
        #expect(vm.entries.count == 1 && !vm.isReplacing && vm.shownStat == "WAR")
        vm.selectedStat = "HR"
        vm.filterDidChange()
        #expect(vm.isReplacing && vm.shownStat == "WAR", "the row is still a WAR row")
        // A load that ends inside the debounce answers the choice before it.
        await vm.load()
        #expect(vm.isReplacing && vm.shownStat == "WAR")
        let before = vm.commitToken
        while vm.commitToken == before { try? await Task.sleep(for: .milliseconds(20)) }
        await vm.load()
        #expect(!vm.isReplacing && vm.shownStat == "HR")
    }

    @Test func aRetiredPlayersOldClubHasItsName() {
        #expect(teamFullName(for: "MLN") == "Milwaukee Braves")
        #expect(teamFullName(for: "NY1") == "New York Giants" && teamAbbreviation(for: "NY1") == "NYG")
        #expect(teamAbbreviation(for: "WS1") == "WSH" && teamAbbreviation(for: "SLA") == "SLB")
    }

    /// The box score's day: Eastern for a live-feed game, as written for one of ours (midnight UTC).
    @Test func aBoxScoreSaysTheDayTheGameIsFiledUnder() throws {
        func day(_ pk: Int, _ date: String) throws -> String? {
            let json = #"{"gamePk": \#(pk), "gameDate": "\#(date)", "status": {"abstractGameState": "Final", "detailedState": "Final"}, "teams": {"away": {"team": {"id": 0, "name": "A"}}, "home": {"team": {"id": 0, "name": "B"}}}}"#
            return try JSONDecoder().decode(Game.self, from: Data(json.utf8)).dayText
        }
        #expect(try day(5, "2026-10-29T00:03:00.000Z")?.contains("28") == true, "an 8:03 PM first pitch is the 28th")
        #expect(try day(-19751021151480, "1975-10-21T00:00:00Z")?.contains("21") == true)
    }
}
