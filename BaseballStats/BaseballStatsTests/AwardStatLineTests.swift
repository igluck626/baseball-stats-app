//
//  AwardStatLineTests.swift
//
//  Award Voting's stat line (`AwardVotingRow.statLines`): the two halves it breaks
//  into, so that no line ends in a dot.
//

import Testing
@testable import BaseballStats

@MainActor
struct AwardStatLineTests {
    private func bat(_ war: Double? = 7.2, ops: Double? = 191, pa: Int = 650) -> SeasonStatsBlock.SeasonBatting {
        .init(AVG: 0.316, HR: 42, RBI: 106, WAR: war, PA: pa, OPSplus: ops)
    }
    private func pit(ip: Double = 190) -> SeasonStatsBlock.SeasonPitching {
        .init(ERA: 1.95, W: 14, L: 6, SO: 239, WAR: 6.9, IP: ip, ERAplus: 213)
    }

    @Test func breaksAfterTheThirdStat() {
        #expect(AwardVotingRow.statLines(.init(batting: bat(), pitching: nil)) == [".316 · 42 HR · 106 RBI", "7.2 WAR · 191 OPS+"])
        #expect(AwardVotingRow.statLines(.init(batting: nil, pitching: pit())) == ["1.95 ERA · 14-6 · 239 SO", "6.9 WAR · 213 ERA+"])
    }

    @Test func twoWayIsBattingThenPitching() {
        let both = SeasonStatsBlock(batting: bat(), pitching: pit())
        #expect(AwardVotingRow.statLines(both) == [".316 · 42 HR · 106 RBI", "1.95 ERA · 14-6 · 239 SO"])
        #expect(AwardVotingRow.isTwoWay(both))
        // One inning on the mound, or a pitcher's few at-bats, is not two-way.
        let oneInning = SeasonStatsBlock(batting: bat(), pitching: pit(ip: 1))
        #expect(oneInning.pitching?.IP == 1)
        #expect(AwardVotingRow.isTwoWay(oneInning) == false)
        #expect(AwardVotingRow.statLines(oneInning) == [".316 · 42 HR · 106 RBI", "7.2 WAR · 191 OPS+"])
        #expect(AwardVotingRow.statLines(.init(batting: bat(pa: 3), pitching: pit())).first == "1.95 ERA · 14-6 · 239 SO")
    }

    @Test func missingStatsLeaveNoDotBehind() {
        #expect(AwardVotingRow.statLines(.init(batting: bat(nil, ops: nil), pitching: nil)) == [".316 · 42 HR · 106 RBI"])
        #expect(AwardVotingRow.statLines(nil).isEmpty)
    }
}
