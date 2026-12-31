//
//  LeadersLayout.swift
//  BaseballStats
//
//  One page or two on Leaders: a wide window keeps the list on the left and
//  shows the chosen player beside it (Isaac, 2026-12-31).
//

import SwiftUI

enum LeadersLayout {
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

    /// The list's column: narrower where the player page would be squeezed.
    static func listWidth(window: CGFloat) -> CGFloat { window >= 1000 ? 400 : 330 }

    /// Whether the pane has a page to go back to. The first player on the path came
    /// from the list, which is still there; anything else was opened over a page.
    static func showsBack(depth: Int, firstIsPlayer: Bool) -> Bool {
        depth > 1 || (depth == 1 && !firstIsPlayer)
    }

    /// The row to highlight: the player the pane was opened on, or the first
    /// row's while nothing has been chosen.
    static func highlighted(chosen: Int?, pathIsEmpty: Bool, first: Int?) -> Int? {
        pathIsEmpty ? first : (chosen ?? first)
    }
}
