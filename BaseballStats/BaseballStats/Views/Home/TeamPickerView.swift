//
//  TeamPickerView.swift
//  BaseballStats
//
//  Modal-style grid of all 30 MLB teams. Tap a tile → favorite is
//  written to `FavoriteTeamStore.shared` and the sheet (or root
//  picker) dismisses. Used both as the empty-state for the Home
//  tab (no favorite yet) and as a settings sheet for changing
//  the active selection.
//

import SwiftUI

struct TeamPickerView: View {
    /// Triggered when the user picks a team. Owner dismisses the
    /// sheet (or, if the view is a root, swaps to the hero view).
    var onPick: (Int) -> Void = { _ in }

    @Environment(\.dynamicTypeSize) private var typeSize

    /// One team per row at the accessibility text sizes: a third of a phone's
    /// width broke the names mid-word ("Ari-zona…").
    private var columns: [GridItem] {
        typeSize.isAccessibilitySize
            ? [GridItem(.flexible())]
            : [GridItem(.adaptive(minimum: 96, maximum: 140), spacing: 12)]
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                Text("Pick your team")
                    .font(.largeTitle.weight(.bold))
                    .padding(.horizontal, 16)
                    .padding(.top, 8)
                Text("Pick the team you follow most. You can change this anytime.")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 16)

                LazyVGrid(columns: columns, spacing: 12) {
                    ForEach(MLBTeamCatalog.all) { entry in
                        Button {
                            FavoriteTeamStore.shared.setFavorite(
                                bdlTeamId: entry.bdlTeamId,
                            )
                            onPick(entry.bdlTeamId)
                        } label: {
                            TeamPickerTile(entry: entry)
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 16)
            }
            .padding(.bottom, 24)
        }
        .background(backgroundGradient)
    }

    /// Subtle gradient matching the Search and other glass-card
    /// screens. `ignoresSafeArea` so it bleeds under the sheet's
    /// drag indicator.
    private var backgroundGradient: some View {
        LinearGradient(
            colors: [Color(.systemGray6), Color(.systemBackground)],
            startPoint: .top, endPoint: .bottom,
        )
        .ignoresSafeArea()
    }
}

/// One club in the grid: its abbreviation on a disc of its colour, its name
/// below, on the solid, faintly tinted card Home's tiles use. Two lines are kept
/// for every name, so a row's tiles are one height.
private struct TeamPickerTile: View {
    let entry: MLBTeamCatalog.Entry
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        let isDark = colorScheme == .dark
        let tint = TeamColors.color(for: entry.lahmanCode) ?? .accentColor
        VStack(spacing: 8) {
            Circle()
                .fill(tint)
                .strokeBorder(Color.primary.opacity(0.12), lineWidth: 1)
                .frame(width: 52, height: 52)
                .overlay {
                    Text(entry.abbreviation)
                        .font(.system(size: 17, weight: .bold))
                        .foregroundStyle(tint.letterColor)
                }
                .padding(.top, 4)
                .accessibilityHidden(true)      // the name below says it
            Text(entry.fullName)
                .font(.caption.weight(.semibold))
                .multilineTextAlignment(.center)
                .lineLimit(typeSize.isAccessibilitySize ? 3 : 2, reservesSpace: !typeSize.isAccessibilitySize)
                .minimumScaleFactor(0.85)
                .frame(maxWidth: .infinity)
        }
        .padding(.vertical, 10)
        .padding(.horizontal, 6)
        .frame(maxWidth: .infinity, minHeight: 108)
        .background(
            teamWashBackground(tint: tint, cornerRadius: 14, isDark: isDark)
                .shadow(color: .black.opacity(0.06), radius: 8, y: 3)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(tint.opacity(0.25), lineWidth: 1)
        )
        .foregroundStyle(.primary)
    }
}

#Preview {
    TeamPickerView()
}
