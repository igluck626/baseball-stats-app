//
//  LoadFailedView.swift
//
//  "Couldn't load …" with a Try Again button: what a screen shows when its
//  request failed, so a lost connection never reads as "there is nothing here".
//

import SwiftUI

struct LoadFailedView: View {
    let title: String
    var message = "Check your connection and try again."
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

/// Where one of a team page's loads stands, so its sheet can tell "not here
/// yet" and "couldn't load" from "none".
enum LoadPhase {
    case pending, loaded, failed
}
