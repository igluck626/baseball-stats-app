//
//  EighthRoundTests.swift
//  BaseballStatsTests
//
//  The eighth design audit (2026-12-30): Standings before divisions, the picked
//  seasons' title, and the Team Leaders year list.
//

import Foundation
import Testing
@testable import BaseballStats

@MainActor
private func team(_ id: String, _ league: String, _ w: Int, _ l: Int) throws -> TeamStanding {
    let pct = Double(w) / Double(w + l)
    let json = #"{"year": 1890, "team_id": "\#(id)", "league": "\#(league)", "rank": 9, "W": \#(w), "L": \#(l), "win_pct": \#(pct)}"#
    return try JSONDecoder().decode(TeamStanding.self, from: Data(json.utf8))
}

@MainActor
struct EighthRoundTests {

    /// 98 seasons (1871-1968) read "No standings": no team has a division, and those rows were dropped.
    @Test func aSeasonBeforeDivisionsIsOneTablePerLeague() throws {
        let tables = StandingsViewModel.leagueTables([
            try team("BSP", "PL", 81, 48), try team("PIT", "NL", 23, 113), try team("LS2", "AA", 88, 44),
            try team("BRO", "NL", 86, 43), try team("CHN", "NL", 83, 53),
        ])
        #expect(tables.map(\.name) == ["National League", "American Association", "Players League"])
        #expect(tables[0].teams.map(\.team_id) == ["BRO", "CHN", "PIT"], "best record first")
        #expect(tables[0].teams.map(\.rank) == [1, 2, 3])
    }

    @Test func theAmericanLeagueLeadsAndNoTeamsMeansNoTables() throws {
        let tables = StandingsViewModel.leagueTables([
            try team("CHF", "FL", 86, 66), try team("PHI", "NL", 90, 62), try team("BOS", "AL", 101, 50),
        ])
        #expect(tables.map(\.league) == ["AL", "NL", "FL"])
        #expect(StandingsViewModel.leagueTables([]).isEmpty)
    }

    /// 2021 and 2024 read "2021–2024", as if 2022 and 2023 were counted.
    @Test func pickedSeasonsNeverTakeInOneNobodyPicked() {
        #expect(SeasonRuns.text([2024, 2021]) == "2021, 2024")
        #expect(SeasonRuns.text([2021, 2022, 2023]) == "2021–2023")
        #expect(SeasonRuns.text([2015, 2016, 2018, 2020, 2021]) == "2015–2016, 2018, 2020–2021")
        #expect(SeasonRuns.text([2019]) == "2019")
    }

    @Test func everyCodeInTheFirstSeasonListIsAClub() {
        #expect(TeamLeadersSheet.firstSeason.keys.allSatisfy { lahmanToBDLTeamId[$0] != nil })
    }
}
