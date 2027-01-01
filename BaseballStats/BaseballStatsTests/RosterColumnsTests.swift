//
//  RosterColumnsTests.swift
//  BaseballStatsTests
//
//  The Roster table shows as many stats as its sheet has room for.
//

import Foundation
import Testing
@testable import BaseballStats

@MainActor
struct RosterColumnsTests {
    private func count(_ width: CGFloat, pitchers: Bool = false, scale: CGFloat = 1) -> Int {
        RosterColumns.fit(width: width, pitchers: pitchers, textScale: scale).stats.count
    }

    @Test func aPhoneKeepsFiveAtTheWidthsItHad() {
        for pitchers in [false, true] {
            let c = RosterColumns.fit(width: 440, pitchers: pitchers, textScale: 1.3)
            #expect(c.stats == RosterColumns.short(pitchers: pitchers))
            #expect(c.width("WAR") == 38 && c.width("HR") == 32)
        }
    }

    @Test func aDuoHasTenAndAnIPadAFullLine() {
        #expect(count(640) == 10 && count(640, pitchers: true) == 10)
        #expect(count(920) == 16 && count(920, pitchers: true) == 15)
        // The narrowest upright iPad that had them all.
        #expect(count(820) == 16 && count(820, pitchers: true) == 15)
    }

    @Test func largerTextTakesColumnsAway() {
        #expect(count(920, scale: 1.3) == 10)
    }

    @Test func everySetLeavesRoomForAName() {
        for width in stride(from: CGFloat(320), through: 1200, by: 20) {
            for pitchers in [false, true] {
                let c = RosterColumns.fit(width: width, pitchers: pitchers, textScale: 1)
                guard c.stats.count > 5 else { continue }
                #expect(width - 80 - c.stats.reduce(0) { $0 + c.width($1) } >= 149.9)
            }
        }
    }

    @Test func aServerWithoutTheExtraStatsStillDecodes() throws {
        let json = #"{"g": 10, "avg": 0.3, "hr": 2, "rbi": 5, "ops": 0.9, "era": null, "w": null, "so": null, "whip": null, "war": 1.0}"#
        let s = try JSONDecoder().decode(TeamRosterStats.self, from: Data(json.utf8))
        #expect(s.hr == 2 && s.ab == nil && s.obp == nil)
    }
}
