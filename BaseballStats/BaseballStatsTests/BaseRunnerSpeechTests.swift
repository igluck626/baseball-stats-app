//
//  BaseRunnerSpeechTests.swift
//  BaseballStatsTests
//
//  What VoiceOver says for the base-runner diamond (pre-release audit, 2026-12-01: it said nothing,
//  so who was on base was visible only as filled squares). All eight states.
//

import Foundation
import Testing
@testable import BaseballStats

struct BaseRunnerSpeechTests {
    @Test(arguments: [
        (false, false, false, "Bases empty"),
        (true,  false, false, "Runner on first"),
        (false, true,  false, "Runner on second"),
        (false, false, true,  "Runner on third"),
        (true,  true,  false, "Runners on first and second"),
        (true,  false, true,  "Runners on first and third"),
        (false, true,  true,  "Runners on second and third"),
        (true,  true,  true,  "Bases loaded"),
    ])
    func everyStateIsSpoken(first: Bool, second: Bool, third: Bool, expected: String) {
        #expect(BaseRunnerView.spokenDescription(first: first, second: second, third: third) == expected)
    }
}

/// Which Scores dates the 90-second refresh still re-reads (pre-release audit, 2026-12-01: every past
/// date was re-read, spending balldontlie calls on the shared key for results that can't change).
struct SettledSlateTests {
    private var cal: Calendar {
        var c = Calendar(identifier: .gregorian)
        c.timeZone = TimeZone(identifier: "America/New_York")!
        return c
    }
    private func day(_ y: Int, _ m: Int, _ d: Int, _ h: Int = 12) -> Date {
        cal.date(from: DateComponents(year: y, month: m, day: d, hour: h))!
    }

    @Test func todayAndYesterdayStillChangeOlderDoesNot() {
        let now = day(2026, 9, 6, 1)                          // 1 am: last night's late games may be finishing
        #expect(ScoresViewModel.canStillChange(day(2026, 9, 6), now: now, calendar: cal))
        #expect(ScoresViewModel.canStillChange(day(2026, 9, 5), now: now, calendar: cal))
        #expect(ScoresViewModel.canStillChange(day(2026, 9, 7), now: now, calendar: cal), "a future slate")
        #expect(!ScoresViewModel.canStillChange(day(2026, 9, 4), now: now, calendar: cal))
        #expect(!ScoresViewModel.canStillChange(day(2019, 6, 1), now: now, calendar: cal))
    }
}
