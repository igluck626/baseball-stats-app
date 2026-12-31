//
//  ScreenBackground.swift
//  BaseballStats
//

import SwiftUI

/// The soft grey behind Scores and a box score, fading to white, as on Search,
/// Standings and Leaders.
struct ScreenBackground: View {
    var body: some View {
        LinearGradient(colors: [Color(.systemGray6), Color(.systemBackground)], startPoint: .top, endPoint: .bottom)
            .ignoresSafeArea()
    }
}
