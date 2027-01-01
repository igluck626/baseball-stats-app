//
//  ReadableContentWidth.swift
//  BaseballStats
//
//  One reading width for scrolling screens on wide windows.
//

import SwiftUI

extension View {
    /// Caps a scroll view's content at a comfortable reading width and centres
    /// it, so a 13-inch iPad shows a column of cards rather than cards stretched
    /// a thousand points wide with their numbers at the far edge.
    ///
    /// Apply it to the content INSIDE the ScrollView, not to the ScrollView: the
    /// scroll surface (and its indicator) still spans the window, so a drag
    /// anywhere scrolls. A `List` is its own scroll view and has no inside: use
    /// `readableListWidth()` on it instead.
    ///
    /// ⚠️ A NO-OP ON A PHONE HELD UPRIGHT, BY CONSTRUCTION. An upright phone is
    /// narrower than the cap, so the inner frame never constrains anything, and
    /// the outer frame only re-states the width the ScrollView already proposes;
    /// those layouts are pixel-identical with and without it, checked by
    /// screenshot. A phone on its side is wider (an iPhone 17 in landscape is
    /// 750pt), so there it caps like any wide window.
    func readableContentWidth(_ maxWidth: CGFloat = ReadableContentWidth.standard) -> some View {
        frame(maxWidth: maxWidth)
            .frame(maxWidth: .infinity)
    }

    /// `readableContentWidth` for a `List`: the list still spans the window, so
    /// it scrolls from anywhere, and horizontal content margins hold its rows
    /// within the reading width — from the list's measured width, never the
    /// device. Narrower than the cap, the margins are the system's own (nil), so
    /// an upright phone is unchanged.
    /// `narrowMargin` replaces the system's own for a list that isn't against both
    /// edges of the window.
    func readableListWidth(_ maxWidth: CGFloat = ReadableContentWidth.standard,
                           narrowMargin: CGFloat? = nil) -> some View {
        modifier(ReadableListWidth(maxWidth: maxWidth, narrowMargin: narrowMargin))
    }
}

private struct ReadableListWidth: ViewModifier {
    let maxWidth: CGFloat
    let narrowMargin: CGFloat?
    @State private var space = Space()

    private nonisolated struct Space: Equatable {
        var width: CGFloat = 0, leading: CGFloat = 0, trailing: CGFloat = 0
    }

    func body(content: Content) -> some View {
        content
            .contentMargins(.leading, margin(beyond: space.leading), for: .scrollContent)
            .contentMargins(.trailing, margin(beyond: space.trailing), for: .scrollContent)
            .onGeometryChange(for: Space.self) {
                Space(width: $0.size.width, leading: $0.safeAreaInsets.leading, trailing: $0.safeAreaInsets.trailing)
            } action: { space = $0 }
    }

    private func margin(beyond inset: CGFloat) -> CGFloat? {
        ReadableContentWidth.listMargin(width: space.width, maxWidth: maxWidth, inset: inset) ?? narrowMargin
    }
}

enum ReadableContentWidth {
    /// About the width of a large phone in landscape: wide enough for the
    /// box-score and game-log tables, narrow enough to read across.
    static let standard: CGFloat = 700

    /// The horizontal content margin that keeps an inset-grouped list's cards
    /// inside a `maxWidth` column centred in `width`: half the spare width, plus
    /// the 16pt a phone's list leaves beside its cards, so the cards line up with
    /// content padded 16 inside `readableContentWidth`. nil — the system's own
    /// margins — when the list is no wider than the column.
    ///
    /// `width` is the list's width inside the safe area, but a `List` counts its
    /// content margins from the window's edge, so that side's `inset` is added:
    /// without it the cards ran past the controls above them, by 84pt on an
    /// unfolded Duo's tab-button side and 68pt at both ends of a sideways iPhone.
    static func listMargin(width: CGFloat, maxWidth: CGFloat, inset: CGFloat = 0) -> CGFloat? {
        width > maxWidth ? (width - maxWidth) / 2 + 16 + inset : nil
    }
}
