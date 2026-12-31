//
//  ZeroOutPitcherTests.swift
//  BaseballStatsTests
//
//  A pitcher who got nobody out still pitched. balldontlie sends his innings as
//  the number 0, the same as a batter's row, and he used to vanish from the box
//  score, his team's totals and the card's L: line (Drohan, 2026 World Series Game 4).
//

import Foundation
import Testing
@testable import BaseballStats

struct ZeroOutPitcherTests {

    private struct Rows: Decodable { let rockies: [BDLPlayerStat]; let others: [BDLPlayerStat] }

    private func rows() throws -> Rows {
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("testdata/unknowns/bdl-stats-zero-outs.json")
        let d = JSONDecoder(); d.keyDecodingStrategy = .convertFromSnakeCase
        return try d.decode(Rows.self, from: Data(contentsOf: url))
    }

    @Test func aPitcherWithNoOutsIsKeptAndABatterIsNot() throws {
        let r = try rows()
        let detmers = try #require(r.others.first { $0.player.fullName == "Reid Detmers" })
        #expect(detmers.ip == "0.0")
        // Nothing at all on the line: only the plays could say he pitched.
        let kerkering = try #require(r.others.first { $0.player.fullName == "Orion Kerkering" })
        #expect(kerkering.ip == nil)
        #expect(r.rockies.filter { ($0.atBats ?? 0) > 0 }.allSatisfy { $0.ip == nil })
    }

    @MainActor @Test func heIsInTheBoxScoreOnceThoughListedTwice() throws {
        let r = try rows()
        let club = try #require(r.rockies.first?.team)
        let other = BDLTeam(id: -1, slug: nil, abbreviation: "OPP", displayName: "Opponents", shortDisplayName: nil,
                            name: "Opponents", location: "", league: nil, division: nil)
        let side = r.rockies.toBoxScoreResponse(awayTeam: club, homeTeam: other).teams.away
        let names = side.pitchers.compactMap { side.players["ID\($0)"]?.person.fullName }
        #expect(names == ["Michael Lorenzen", "Antonio Senzatela", "Brennan Bernardino", "Jaden Hill",
                          "Victor Vodnik", "Juan Mejia", "Seth Halvorsen"])
        let last = try #require(side.pitchers.last.flatMap { side.players["ID\($0)"]?.stats?.pitching })
        #expect(last.inningsPitched == "0.0")
        #expect(last.hits == 1)
        #expect(last.baseOnBalls == 1)
    }

    @MainActor @Test func hisLineCountsInHisSeason() throws {
        let row = try #require(try rows().rockies.first { $0.player.fullName == "Seth Halvorsen" })
        let line = try #require(PlayerViewModel.bdlPitchingLine(row))
        #expect(line.appeared)
        #expect(line.IP == 0)
        #expect(line.H == 1 && line.BB == 1 && line.games == 1)
    }
}
