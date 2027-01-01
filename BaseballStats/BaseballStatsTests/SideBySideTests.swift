//
//  SideBySideTests.swift
//
//  A list beside a page on a wide window: when there is room, which row is
//  highlighted, when the page needs a Back button, and that a fold keeps it.
//

import SwiftUI
import Testing
@testable import BaseballStats

@MainActor
struct SideBySideTests {
    private func two(_ w: CGFloat, regular: Bool = true, large: Bool = false) -> Bool {
        SideBySide.twoPanes(width: w, regular: regular, accessibilityText: large)
    }

    /// A list's cards start and end where the controls above them do, measured
    /// 2027-01-01: an unfolded Duo (951 wide, 84 of it the tab buttons) and a
    /// sideways iPhone Air (912 wide, 68 at each end).
    @Test func aListLinesUpWithItsControls() {
        func edges(window: CGFloat, leading: CGFloat, trailing: CGFloat) -> [CGFloat] {
            let inside = window - leading - trailing
            return [ReadableContentWidth.listMargin(width: inside, maxWidth: 700, inset: leading)!,
                    window - ReadableContentWidth.listMargin(width: inside, maxWidth: 700, inset: trailing)!]
        }
        #expect(edges(window: 951, leading: 0, trailing: 84) == [99.5, 767.5])
        #expect(edges(window: 912, leading: 68, trailing: 68) == [122, 790])
        #expect(ReadableContentWidth.listMargin(width: 440, maxWidth: 700, inset: 0) == nil)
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
            let list = SideBySide.listWidth(window: w)
            #expect(list >= 320 && w - list >= 440, "\(w)")
        }
    }

    @Test func backShowsOnlyWhenThereIsAPageUnderneath() {
        #expect(!SideBySide.showsBack(depth: 0, firstIsPlayer: false))
        #expect(!SideBySide.showsBack(depth: 1, firstIsPlayer: true))    // picked from the list beside it
        #expect(SideBySide.showsBack(depth: 1, firstIsPlayer: false))    // the WAR page over the leader
        #expect(SideBySide.showsBack(depth: 2, firstIsPlayer: true))
    }

    @Test func searchShowsBackUnlessTheListHasThePage() {
        func back(_ depth: Int, _ fromList: Int?, _ pages: Int) -> Bool {
            SideBySide.showsBack(depth: depth, depthFromList: fromList, listPages: pages)
        }
        #expect(!back(0, nil, 0))       // the shelves
        #expect(!back(1, 1, 0))         // a result
        #expect(back(1, nil, 0))        // a page opened from somewhere else
        #expect(back(2, 1, 0))          // a box score over a result
        #expect(!back(1, nil, 1))       // the ballot's winner
        #expect(!back(2, 2, 1))         // someone else on the ballot
        #expect(back(2, nil, 1))        // the winner's team
        #expect(back(3, 2, 1))
    }

    @Test func searchRemembersWhatIsOpen() {
        let scene = SceneState()
        #expect(scene.search.section == nil && scene.search.chosen == nil)
        // One ballot for the list and the page beside it.
        #expect(scene.search.awards === scene.search.awards)
        #expect(scene.search.awards.winner == nil && scene.search.awards.ballot.isEmpty)
    }

    @Test func aClosedPageIsForgotten() {
        let search = SearchSceneState()
        search.section = .awards
        search.path.append(AwardVotingBrowserDestination())
        search.path.append(AwardVotingBrowserDestination())     // stands in for the player
        search.chosen = .player(7)
        search.forgetClosedPages()
        #expect(search.chosen == .player(7) && search.section == .awards)
        search.path.removeLast()        // Back to the ballot while folded: its winner shows again
        search.forgetClosedPages()
        #expect(search.chosen == nil && search.section == .awards)
        search.path.removeLast()
        search.forgetClosedPages()
        #expect(search.section == nil)
        search.path.append(AwardVotingBrowserDestination())
        search.chosen = .team(14)
        search.forgetClosedPages()
        #expect(search.chosen == .team(14))
    }

    @Test func theHighlightFollowsThePane() {
        #expect(SideBySide.highlighted(chosen: nil, pathIsEmpty: true, first: 1) == 1)
        // Nothing open: the board's leader is showing, whoever was open before.
        #expect(SideBySide.highlighted(chosen: 7, pathIsEmpty: true, first: 1) == 1)
        #expect(SideBySide.highlighted(chosen: 7, pathIsEmpty: false, first: 1) == 7)
        // "How we calculate WAR" opened over the leader.
        #expect(SideBySide.highlighted(chosen: nil, pathIsEmpty: false, first: 1) == 1)
        #expect(SideBySide.highlighted(chosen: nil, pathIsEmpty: true, first: nil) == nil)
    }

    @Test func theWARPageIsSavedWithThePath() throws {
        var path = NavigationPath()
        path.append(WARMethodDestination())
        let data = try #require(SceneRestoration.encode(path))
        let back = try #require(SceneRestoration.path(stored: data, storedLaunch: "a", currentLaunch: "a"))
        #expect(back.count == 1)
    }

    /// Standings side by side: each table fills its half, and shrinks a little
    /// at most; a table on its own keeps its widths, as on a phone.
    @Test func pairedStandingsFillTheirHalf() {
        let all = 596.0, past = 360.0       // the current season's columns, a past season's
        let onItsSide = (1210.0 - 48) / 2, upright = (834.0 - 48) / 2, duo = (803.0 - 48) / 2
        let fit = StandingsStretch.factor(available: onItsSide, natural: all, paired: true)
        #expect(fit < 1 && abs((all - 14) * fit + 14 - onItsSide) < 0.01, "all ten columns")
        #expect(StandingsStretch.factor(available: upright, natural: all, paired: true) == StandingsStretch.tightest)
        #expect(StandingsStretch.factor(available: duo, natural: past, paired: true) > 1)
        #expect(StandingsStretch.factor(available: upright, natural: all) == 1)
        #expect(StandingsStretch.factor(available: 0, natural: all, paired: true) == 1)
    }

    /// A player page's cards keep a phone's width beside a table at least as wide.
    @Test func aPlayerPageFitsBothColumns() {
        for window in [1133.0, 1210, 1376] {
            #expect(SideBySide.splitsPlayerPage(width: window, regular: true, accessibilityText: false))
            #expect(min(window, SideBySide.playerPageCap) - SideBySide.cardsWidth - 48 > 640, "the career table's side")
        }
        // An unfolded Duo and an upright iPad: the table would stop before home runs.
        for window in [803.0, 834, 1032] {
            #expect(!SideBySide.splitsPlayerPage(width: window, regular: true, accessibilityText: false))
        }
        #expect(!SideBySide.splitsPlayerPage(width: 1210, regular: true, accessibilityText: true))
    }

    /// Compare shows every player at once, each at least a phone's column wide.
    @Test func compareFitsEveryPlayer() {
        for content: CGFloat in [771, 802, CompareColumns.cap - 32] {
            for players in 1...4 {
                let column = CompareColumns.column(content: content, players: players, scale: 1)
                #expect(column >= 118)
                #expect(66 + column * CGFloat(players) <= content + 0.01)
            }
        }
    }
}
