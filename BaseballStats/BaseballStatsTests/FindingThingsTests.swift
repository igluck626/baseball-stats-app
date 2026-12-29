//
//  FindingThingsTests.swift
//
//  The ways into a page: a club by name in Search, a past year's bracket from
//  its standings, and the last game of the season from an empty Scores day.
//

import Foundation
import Testing
@testable import BaseballStats

@MainActor
@Suite("Finding things")
struct FindingThingsTests {
    private func found(_ q: String) -> Set<String> { Set(MLBTeamCatalog.matching(q).map(\.abbreviation)) }

    @Test func clubsAreFoundTheWaysPeopleTypeThem() {
        #expect(found("dodgers") == ["LAD"])
        #expect(found("Dodg") == ["LAD"])
        #expect(found("lad") == ["LAD"])
        #expect(found("red sox") == ["BOS"])
        #expect(found("sox") == ["BOS", "CHW"])
        #expect(found("new york") == ["NYY", "NYM"])
        #expect(found("St Louis") == ["STL"])
        #expect(found("st. louis") == ["STL"])
        #expect(found("A's") == ["ATH"])
        #expect(found("d-backs") == ["ARI"])
        #expect(found("dbacks") == ["ARI"])
        #expect(found("jays ") == ["TOR"])
        #expect(found("SF") == ["SF"])
    }

    @Test func playersDontBringClubsUp() {
        for q in ["", "a", "al", "ohtani", "judge", "aaron", "trout", "ruth", "acuna"] {
            #expect(found(q) == [], "\(q)")
        }
    }

    @Test func everyClubIsFoundByNameAndAbbreviation() {
        #expect(MLBTeamCatalog.all.count == 30)
        for e in MLBTeamCatalog.all {
            #expect(MLBTeamCatalog.matching(e.fullName).contains(e))
            #expect(MLBTeamCatalog.matching(e.abbreviation).contains(e))
        }
    }

    @Test func playoffHistoryOpensOnTheYearAskedFor() {
        let years = [2026, 2025, 1995, 1993]
        #expect(PostseasonBracketViewModel.firstYear(openingYear: 1995, years: years) == 1995)
        #expect(PostseasonBracketViewModel.firstYear(openingYear: 1994, years: years) == 2026, "no postseason that year")
        #expect(PostseasonBracketViewModel.firstYear(openingYear: nil, years: years) == 2026)
        #expect(PostseasonBracketViewModel(openingYear: 1995).mode == .bracket)
        #expect(PostseasonBracketViewModel().mode == .list)
    }

    @Test func aFavoritesStatsReadLikeTheRestOfTheApp() {
        let hitter = HomeViewModel.favoriteStats([("AVG", 0.275), ("HR", 30), ("RBI", nil)])
        #expect(hitter.map(\.value) == [".275", "30", "—"])
        #expect(HomeViewModel.favoriteStats([("ERA", 2.871)]).map(\.value) == ["2.87"])
    }

    private func worldSeries(over: Bool, last: String) throws -> LiveBracket {
        func game(_ n: Int, _ date: String, _ runs: String) -> String {
            #"{"game_id":\#(n),"game_number":\#(n),"date":"\#(date)","home":"NYA","away":"LAN","home_runs":\#(runs),"away_runs":\#(runs),"status":"x","label":"x","if_necessary":false,"can_clinch":false,"elimination_game":false}"#
        }
        let json = #"{"season":2026,"leagues":{},"world_series":{"id":"WS","round":"WS","sides":[],"state":"\#(over ? "complete" : "in_progress")","series":{"teams":["NYA","LAN"],"wins":{},"is_over":\#(over),"games":[\#(game(1, "2026-10-24T00:00:00Z", "3")),\#(game(2, last, "4")),\#(game(3, "2026-11-02T00:00:00Z", "null"))]}}}"#
        return try JSONDecoder().decode(LiveBracket.self, from: Data(json.utf8))
    }

    @Test func theSeasonsLastGameIsTheLastOnePlayed() throws {
        let end = try worldSeries(over: true, last: "2026-10-31T00:08:00Z").worldSeriesEnd
        #expect(end == ISO8601DateFormatter().date(from: "2026-10-31T00:08:00Z"), "not the one never needed")
        #expect(try worldSeries(over: false, last: "2026-10-31T00:08:00Z").worldSeriesEnd == nil)
    }
}
