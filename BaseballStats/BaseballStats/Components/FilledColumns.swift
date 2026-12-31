//
//  FilledColumns.swift
//  BaseballStats
//
//  The scrolling side of a stat table. Where its columns are narrower than the
//  card (an iPad; a pitcher's splits on a big phone) they widen to reach the
//  card's edge, so a row's highlight and the lines between rows do too. Where
//  they're wider they keep their own widths and scroll.
//

import SwiftUI

extension EnvironmentValues {
    @Entry var columnStretch: CGFloat = 1
}

struct FilledColumns<Content: View>: View {
    /// The columns' own widths added up.
    let columns: CGFloat
    /// Everything between and after them, which doesn't widen.
    let padding: CGFloat
    @ViewBuilder let content: Content
    @State private var width: CGFloat = 0

    /// The factor every column is drawn at. Never narrower than its own width.
    static func stretch(available: CGFloat, columns: CGFloat, padding: CGFloat) -> CGFloat {
        guard columns > 0 else { return 1 }
        return max(1, (available - padding) / columns)
    }

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            content.environment(\.columnStretch, Self.stretch(available: width, columns: columns, padding: padding))
        }
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width = $0 }
    }
}

private struct ColumnWidth: ViewModifier {
    let width: CGFloat
    let alignment: Alignment
    @Environment(\.columnStretch) private var stretch

    func body(content: Content) -> some View {
        content.frame(width: width * stretch, alignment: alignment)
    }
}

extension View {
    /// `frame(width:alignment:)` for a table's cell, widened with its table.
    func columnWidth(_ width: CGFloat, alignment: Alignment = .center) -> some View {
        modifier(ColumnWidth(width: width, alignment: alignment))
    }
}
