//
//  LeadersLayoutTests.swift
//
//  Leaders on a wide window: when the player opens beside the list, which row is
//  highlighted, and that a fold keeps the open player.
//

import SwiftUI
import Testing
@testable import BaseballStats

@MainActor
struct LeadersLayoutTests {
    private func two(_ w: CGFloat, regular: Bool = true, large: Bool = false) -> Bool {
        LeadersLayout.twoPanes(width: w, regular: regular, accessibilityText: large)
    }

    /// The measured content widths (wide-layout survey).
    @Test func widthsDecide() {
        for w: CGFloat in [386, 402, 440, 511, 683, 744] { #expect(!two(w), "\(w)") }
        for w: CGFloat in [803, 834, 1032, 1133, 1376] { #expect(two(w), "\(w)") }
    }

    @Test func aPhoneOnItsSideAndTheLargestTextStayOnePage() {
        #expect(!two(832, regular: false))      // a Pro Max in landscape: wide, but too short
        #expect(!two(1210, large: true))
        #expect(!two(0))                        // before it has been measured
    }

    @Test func bothColumnsKeepAPhonesWidth() {
        for w: CGFloat in [780, 803, 834, 1000, 1032, 1376] {
            let list = LeadersLayout.listWidth(window: w)
            #expect(list >= 320 && w - list >= 440, "\(w)")
        }
    }

    @Test func backShowsOnlyWhenThereIsAPageUnderneath() {
        #expect(!LeadersLayout.showsBack(depth: 0, firstIsPlayer: false))
        #expect(!LeadersLayout.showsBack(depth: 1, firstIsPlayer: true))    // picked from the list beside it
        #expect(LeadersLayout.showsBack(depth: 1, firstIsPlayer: false))    // the WAR page over the leader
        #expect(LeadersLayout.showsBack(depth: 2, firstIsPlayer: true))
    }

    @Test func theHighlightFollowsThePane() {
        #expect(LeadersLayout.highlighted(chosen: nil, pathIsEmpty: true, first: 1) == 1)
        // Nothing open: the board's leader is showing, whoever was open before.
        #expect(LeadersLayout.highlighted(chosen: 7, pathIsEmpty: true, first: 1) == 1)
        #expect(LeadersLayout.highlighted(chosen: 7, pathIsEmpty: false, first: 1) == 7)
        // "How we calculate WAR" opened over the leader.
        #expect(LeadersLayout.highlighted(chosen: nil, pathIsEmpty: false, first: 1) == 1)
        #expect(LeadersLayout.highlighted(chosen: nil, pathIsEmpty: true, first: nil) == nil)
    }

    @Test func theWARPageIsSavedWithThePath() throws {
        var path = NavigationPath()
        path.append(WARMethodDestination())
        let data = try #require(SceneRestoration.encode(path))
        let back = try #require(SceneRestoration.path(stored: data, storedLaunch: "a", currentLaunch: "a"))
        #expect(back.count == 1)
    }
}
