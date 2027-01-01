//
//  TeamTextContrastTests.swift
//  BaseballStatsTests
//
//  Team-coloured text on Home and the schedule (`TeamColors.textRGB`): every
//  club reaches WCAG 2's 4.5:1 on the hardest surface it sits on, in light and
//  dark mode, and a colour that already reads is left alone.
//

import SwiftUI
import Testing
@testable import BaseballStats

@MainActor
struct TeamTextContrastTests {
    typealias RGB = TeamColors.RGB

    private func base(_ code: String) -> RGB { RGB(hex: TeamColors.hex(for: code)!)! }

    @Test(arguments: [false, true])
    func everyClubReads(dark: Bool) {
        for code in TeamColors.canonicalCodes {
            let c = TeamColors.textRGB(from: base(code), dark: dark)
            let onTile = TeamColors.contrast(c, TeamColors.textSurface(c, team: base(code), dark: dark))
            #expect(onTile >= 4.5, "\(code) \(dark ? "dark" : "light"): \(onTile)")
            // And straight on the page, where "See All Stats" sits.
            let page = dark ? RGB(r: 0, g: 0, b: 0) : RGB(r: 242, g: 242, b: 247)
            #expect(TeamColors.contrast(c, page) >= 4.5, "\(code) \(dark ? "dark" : "light") on the page")
        }
    }

    /// The Roster's positions and the History sheet's years, and "DIV" on its capsule.
    @Test(arguments: [false, true])
    func everyClubReadsOnTheGraySheets(dark: Bool) {
        for code in TeamColors.canonicalCodes {
            let c = TeamColors.sheetTextRGB(from: base(code), dark: dark)
            let card = dark ? TeamColors.sheetCard.dark : TeamColors.sheetCard.light
            let pill = c.over(card, opacity: TeamColors.sheetPillWash).rounded
            #expect(TeamColors.contrast(c, card) >= 4.5, "\(code) \(dark ? "dark" : "light") on the card")
            #expect(TeamColors.contrast(c, pill) >= 4.5, "\(code) \(dark ? "dark" : "light") on the capsule")
        }
    }

    @Test func aColourThatReadsIsUntouched() {
        for code in ["LAD", "NYY", "DET", "TEX", "BOS"] {
            #expect(TeamColors.textRGB(from: base(code), dark: false) == base(code), "\(code)")
        }
        for code in ["ARI", "TBR", "KCR"] {
            #expect(TeamColors.textRGB(from: base(code), dark: true) == base(code), "\(code)")
        }
    }

    @Test func theViewHelperAgreesWithTheRule() {
        let drawn = UIColor(Color(hex: "#0C2340")!.readableTeamText(dark: true))
        var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
        drawn.getRed(&r, green: &g, blue: &b, alpha: &a)
        #expect(RGB(r: r * 255, g: g * 255, b: b * 255).rounded == TeamColors.textRGB(from: base("DET"), dark: true))
    }
}
