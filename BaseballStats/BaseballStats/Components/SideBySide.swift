//
//  SideBySide.swift
//  BaseballStats
//
//  One page or two: a wide window keeps a list on the left and shows what was
//  chosen from it on the right. Leaders, Search's results, Award Voting and
//  Playoff History use it (Isaac, 2026-12-31); Standings uses the same rule to put
//  the AL beside the NL, and a player page with the window to itself, where that is
//  wider still, to put his cards beside his career.
//

import SwiftUI

enum SideBySide {
    /// Side by side from here: an iPad 11 either way up (834pt) and the unfolded
    /// Duo (803pt). A list and a player page both keep about a phone's width.
    static let minTwoPaneWidth: CGFloat = 780

    /// The row the iPad's floating tabs take at the top of the window.
    static let floatingTabsHeight: CGFloat = 50

    /// `regular` is both size classes: a phone on its side is wide enough but far
    /// too short. The accessibility text sizes need the whole width for one page.
    static func twoPanes(width: CGFloat, regular: Bool, accessibilityText: Bool) -> Bool {
        regular && !accessibilityText && width >= minTwoPaneWidth
    }

    /// The list's column. Wider since 2027-01-01 (it was 330 and 400, tight beside a
    /// roomy player page); the page beside it always keeps a phone's width.
    static func listWidth(window: CGFloat) -> CGFloat { window >= 1000 ? 440 : min(375, window - 440) }

    /// Playoff History's champions: short rows, beside a bracket that needs the room.
    static func championsWidth(window: CGFloat) -> CGFloat { window >= 1000 ? 400 : 330 }

    /// The left column of a player page with the window to itself: his bio and
    /// season cards, a phone's width. The career table takes the rest.
    static let cardsWidth: CGFloat = 400

    /// A player page splits only from here, an iPad on its side. Any narrower, and
    /// the career table beside the cards stopped before home runs.
    static let minPlayerPageWidth: CGFloat = 1100

    static func splitsPlayerPage(width: CGFloat, regular: Bool, accessibilityText: Bool) -> Bool {
        width >= minPlayerPageWidth && twoPanes(width: width, regular: regular, accessibilityText: accessibilityText)
    }

    /// The widest a two-column player page gets, on a 13-inch iPad.
    static let playerPageCap: CGFloat = 1240

    /// Whether the pane has a page to go back to. The first player on the path came
    /// from the list, which is still there; anything else was opened over a page.
    static func showsBack(depth: Int, firstIsPlayer: Bool) -> Bool {
        depth > 1 || (depth == 1 && !firstIsPlayer)
    }

    /// The same on Search, whose list may not have the open page: `depthFromList`
    /// is how deep the page chosen from it is, nil when it came from elsewhere, and
    /// `listPages` is how many pages the list itself stands for (Award Voting, one).
    static func showsBack(depth: Int, depthFromList: Int?, listPages: Int) -> Bool {
        depth > max(depthFromList ?? 0, listPages)
    }

    /// The row to highlight: the player the pane was opened on, or the first
    /// row's while nothing has been chosen.
    static func highlighted(chosen: Int?, pathIsEmpty: Bool, first: Int?) -> Int? {
        pathIsEmpty ? first : (chosen ?? first)
    }

    /// An iPad floats its tabs over the middle of the window, on the row where a
    /// navigation bar keeps its Back button.
    @MainActor static var tabsFloat: Bool { UIDevice.current.userInterfaceIdiom == .pad }
}

extension EnvironmentValues {
    /// A list is on the left of this stack, so its pages have half the window.
    @Entry var listIsBeside = false
}

/// A list row's own card, tinted while its page is the one on the right.
struct SideBySideRowBackground: View {
    let highlighted: Bool

    var body: some View {
        ZStack {
            Color(.secondarySystemGroupedBackground)
            if highlighted { Color.accentColor.opacity(0.16) }
        }
    }
}

extension View {
    /// An iPad's Back button for a list and the page beside it, left of the floating
    /// tabs, where every other page has the system's; nil for none. One button for
    /// both halves: two Backs on one screen did different things.
    func sideBySideBack(_ action: (() -> Void)?) -> some View {
        overlay(alignment: .topLeading) {
            if let action {
                SideBySideBackButton(action: action)
                    .padding(.leading, 10)
                    .containerCornerOffset(.leading, sizeToFit: true)   // clear of a window's own buttons
            }
        }
    }
}

/// Back, for a page on the right whose system button the iPad's tabs would cover.
private struct SideBySideBackButton: View {
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: "chevron.left")
                .font(.title3.weight(.medium))
                .foregroundStyle(.primary)
                .frame(width: 44, height: 44)
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .glassEffect(.regular.interactive(), in: Circle())
        .accessibilityLabel("Back")
    }
}

/// A sheet with room for two pages where the window has it: as large as the system
/// allows up to this size, which an iPad in portrait cuts to the window's width. A phone ignores it.
struct SideBySideSheetSizing: PresentationSizing {
    let wide: Bool
    var width: CGFloat = 1180

    func proposedSize(for root: PresentationSizingRoot, context: PresentationSizingContext) -> ProposedViewSize {
        let page: PagePresentationSizing = .page
        return wide ? ProposedViewSize(width: width, height: 1100) : page.proposedSize(for: root, context: context)
    }
}
