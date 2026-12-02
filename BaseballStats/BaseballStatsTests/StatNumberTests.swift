//
//  StatNumberTests.swift
//
//  A stat of 1,000 or more reads with a thousands comma (Isaac, 2026-10-27).
//  The Season Stats card showed the Yankees' 1450 strikeouts as "1450" — a
//  real value, from testdata/season-stats/season-stats-2026-with-ra.json.
//

import Foundation
import Testing
@testable import BaseballStats

struct StatNumberTests {
    @Test func groupsFromOneThousand() {
        #expect(StatNumber.grouped(999) == "999")
        #expect(StatNumber.grouped(1000) == "1,000")
        #expect(StatNumber.grouped(1140) == "1,140")
        #expect(StatNumber.grouped(4256) == "4,256")
        #expect(StatNumber.grouped(1_234_567) == "1,234,567")
        #expect(StatNumber.grouped(0) == "0")
        #expect(StatNumber.grouped(-1140) == "-1,140")
    }

    @Test func groupsInningsInBaseballNotation() {
        #expect(StatNumber.groupedIP("3000.1") == "3,000.1")
        #expect(StatNumber.groupedIP("7356") == "7,356")
        #expect(StatNumber.groupedIP("85.2") == "85.2")
        #expect(StatNumber.groupedIP("—") == "—")
    }

    @Test func theYankeesStrikeoutsOnTheSeasonStatsCard() throws {
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("testdata/season-stats/season-stats-2026-with-ra.json")
        let d = JSONDecoder()
        d.keyDecodingStrategy = .convertFromSnakeCase
        let r = try d.decode(TeamSeasonStatsResponse.self, from: Data(contentsOf: url))
        let nyy = try #require(r.teams.first { $0.bdlId == 19 })
        #expect(SeasonStatsFormat.value("SO", nyy.stats["SO"]?.value) == "1,450")
        #expect(SeasonStatsFormat.value("RA", nyy.stats["RA"]?.value) == "601")
    }

    @Test func leaderRowsGroupCountsAndInnings() {
        #expect(formatLeaderValue(1450, stat: "SO") == "1,450")
        #expect(formatLeaderValue(3000.334, stat: "IP") == "3,000.1")
        #expect(formatLeaderValue(0.3, stat: "AVG") == ".300")
    }
}

/// Innings everywhere in baseball notation (Isaac, 2026-12-01): Compare and the Leaders tab printed the raw decimal
/// ("200.7") beside a profile's "200.2".
@Suite struct InningsNotationTests {
    @Test func decimalThirdsReadAsBaseballInnings() {
        #expect(StatNumber.innings(200.667) == "200.2")
        #expect(StatNumber.innings(200.333) == "200.1")
        #expect(StatNumber.innings(3261.333) == "3,261.1")
        #expect(StatNumber.innings(7356) == "7,356.0")
        #expect(StatNumber.innings(99.9999) == "100.0")       // float noise is a whole inning, not 99.2
        #expect(StatNumber.innings(nil) == "—")
    }

    @Test func theLeadersTabUsesIt() {
        #expect(LeaderboardRow.formatted(200.667, as: LeaderboardRow.valueFormat(for: "IP")) == "200.2")
        #expect(LeaderboardRow.formatted(7356.0, as: .oneDecimalGrouped) == "7,356.0")
    }
}
