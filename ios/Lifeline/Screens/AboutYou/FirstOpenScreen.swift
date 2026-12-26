import LifelineKit
import SwiftUI

/// R1 FirstOpen: two ways in, and context only if they want to give it.
struct FirstOpenScreen: View {
    let deps: Dependencies
    let onStart: (SessionKind) -> Void
    let onProfileSaved: () -> Void
    @State private var context = false

    var body: some View {
        ScrollView {
            choices
                .padding(24)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .defaultScrollAnchor(.center, for: .alignment)
        .linenBackground()
        .sheet(isPresented: $context) {
            AboutYouScreen(viewModel: AboutYouViewModel(profile: deps.profile, mode: .firstOpen) { context = false; onProfileSaved() })
        }
    }

    private var choices: some View {
        VStack(alignment: .leading, spacing: 20) {
            Text("Tell me one story.").titleStyle()
            Text("Record on this iPhone and listen again in Sessions. AI suggestions are optional. You can turn them on in Settings.")
                .font(.system(.body, design: .serif)).foregroundStyle(Theme.secondaryText)
            Button { begin(.quick) } label: {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Tell a quick story").font(.headline)
                    Text("Start wherever you like. Finish whenever you’re done.").font(.footnote).opacity(0.85)
                }
                .frame(maxWidth: .infinity, alignment: .leading).padding()
                .background(RoundedRectangle(cornerRadius: 16).fill(Theme.olive)).foregroundStyle(.white)
            }
            .accessibilityIdentifier("firstOpen.quick")
            Button { begin(.settleIn) } label: {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Settle in").font(.headline)
                    Text("Take your time. Choose another question whenever you like.").font(.footnote).opacity(0.85)
                }
                .frame(maxWidth: .infinity, alignment: .leading).padding()
                .background(RoundedRectangle(cornerRadius: 16).fill(Theme.sand)).foregroundStyle(Theme.ink)
            }
            .accessibilityIdentifier("firstOpen.settleIn")
            Button("Add a little context") { context = true }
                .buttonStyle(.borderless)
                .foregroundStyle(Theme.secondaryText)
                .accessibilityIdentifier("firstOpen.context")
        }
    }

    /// Starting counts as first open done: an empty profile is saved so this screen does not return.
    private func begin(_ kind: SessionKind) {
        AboutYouViewModel(profile: deps.profile, mode: .firstOpen) {}.skip()
        onStart(kind)
    }
}
