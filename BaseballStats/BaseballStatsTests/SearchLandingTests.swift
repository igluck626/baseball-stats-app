//
//  SearchLandingTests.swift
//
//  `SearchViewModel.loadLanding`: Search's first screen fills itself once the
//  connection comes back, instead of staying empty after one failed try.
//

import Foundation
import Testing
@testable import BaseballStats

/// Fails every request as offline until `failures` run out, then answers.
/// Static state, so the suite is serialized.
private final class FlakyServer: URLProtocol {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var heatFailures = 0
    nonisolated(unsafe) private static var heatCalls = 0
    nonisolated(unsafe) private static var online = false

    static func reset(heatFailures n: Int) {
        lock.withLock { heatFailures = n; heatCalls = 0; online = false }
    }
    static var calls: Int { lock.withLock { heatCalls } }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        guard let url = request.url else { return }
        let isHeat = url.path.hasSuffix("/players/heat")
        let up = Self.lock.withLock {
            if isHeat {
                Self.heatCalls += 1
                Self.online = Self.heatCalls > Self.heatFailures
            }
            return Self.online
        }
        guard up else {
            client?.urlProtocol(self, didFailWithError: URLError(.notConnectedToInternet)); return
        }
        let id = Int(url.lastPathComponent) ?? 0
        // The off-season's answer: no hot or cold players.
        let body = isHeat
            ? #"{"hot_hitters":[],"cold_hitters":[],"hot_starters":[],"hot_relievers":[],"cold_starters":[],"cold_relievers":[]}"#
            : #"{"player_id":\#(id),"name":"Player \#(id)"}"#
        let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
}

@MainActor
@Suite("Search landing", .serialized)
struct SearchLandingTests {
    private func model() -> SearchViewModel {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [FlakyServer.self]
        return SearchViewModel(api: APIClient(session: URLSession(configuration: config)))
    }

    @Test func activeStarsAppearOnceTheConnectionReturns() async {
        FlakyServer.reset(heatFailures: 3)
        let vm = model()
        await vm.loadLanding(retryDelays: [.milliseconds(5)])
        #expect(FlakyServer.calls == 4)
        #expect(vm.activeStars.count == 10)
        #expect(!vm.isLoadingHeat)
    }

    @Test func aWorkingFirstTryAsksOnce() async {
        FlakyServer.reset(heatFailures: 0)
        let vm = model()
        await vm.loadLanding(retryDelays: [.milliseconds(5)])
        #expect(FlakyServer.calls == 1)
        #expect(!vm.activeStars.isEmpty)
    }

    @Test func leavingTheScreenStopsTheRetries() async {
        FlakyServer.reset(heatFailures: .max)
        let vm = model()
        let task = Task { await vm.loadLanding(retryDelays: [.milliseconds(5)]) }
        try? await Task.sleep(for: .milliseconds(200))
        task.cancel()
        await task.value
        #expect(vm.activeStars.isEmpty)
        #expect(!vm.isLoadingHeat)
    }
}
