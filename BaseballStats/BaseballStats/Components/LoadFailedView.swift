//
//  LoadFailedView.swift
//
//  "Couldn't load …" with a Try Again button: what a screen shows when its
//  request failed, so a lost connection never reads as "there is nothing here".
//

import SwiftUI

struct LoadFailedView: View {
    /// What every screen says when no answer came: one sentence, whichever service was asked.
    static let connection = "Check your connection and try again."

    let title: String
    var message = Self.connection
    let retry: () async -> Void

    var body: some View {
        ContentUnavailableView {
            Label(title, systemImage: "exclamationmark.triangle")
        } description: {
            Text(message)
        } actions: {
            Button("Try Again") { Task { await retry() } }
                .buttonStyle(.borderedProminent)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

/// The same message inside a card that shares its screen with others.
struct CardLoadFailed: View {
    let title: String
    let retry: () async -> Void
    @State private var trying = false

    var body: some View {
        VStack(spacing: 10) {
            VStack(spacing: 2) {
                Text(title)
                    .font(.subheadline.weight(.semibold))
                Text(LoadFailedView.connection)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
            .multilineTextAlignment(.center)
            Button {
                trying = true
                Task { await retry(); trying = false }
            } label: {
                Text("Try Again").opacity(trying ? 0 : 1).overlay { if trying { ProgressView() } }
            }
            .buttonStyle(.bordered)
            .disabled(trying)
        }
        .padding(.vertical, 12)
        .frame(maxWidth: .infinity)
    }
}

/// Where one of a team page's loads stands, so its sheet can tell "not here
/// yet" and "couldn't load" from "none".
enum LoadPhase {
    case pending, loaded, failed
}
