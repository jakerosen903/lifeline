import LifelineKit
import SwiftUI

/// The fixed response to a serious disclosure, shown verbatim from the bundled text. The model
/// never writes any of it (principle: serious disclosures get pre-written words).
struct DisclosureCard: View {
    let text: String
    let crisisLine: CrisisLine
    let onOkay: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(text)
                .font(.system(.body, design: .serif))
                .foregroundStyle(Theme.ink)
                .accessibilityIdentifier("session.disclosureText")
            Link(destination: URL(string: "tel:\(crisisLine.number)")!) {
                Label("\(crisisLine.label): \(crisisLine.number)", systemImage: "phone")
                    .font(.subheadline.weight(.semibold))
            }
            .tint(Theme.oliveText)
            .accessibilityIdentifier("session.crisisLine")
            Button("Okay", action: onOkay)
                .buttonStyle(.bordered)
                .tint(Theme.oliveOnFill)
                .accessibilityIdentifier("session.disclosureOkay")
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 18).fill(Theme.sand))
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("session.disclosure")
    }
}

/// The app can close while a saved story is processing. Acknowledge only
/// the fixed responses on screen, so a later escalation still waits.
struct SavedDisclosureCard: View {
    let ids: [CandidateID]
    let deps: Dependencies
    let refresh: () -> Void
    @State private var saveFailed = false

    var body: some View {
        DisclosureCard(text: (try? FixedResponses.disclosure()) ?? "", crisisLine: FixedResponses.crisisLine()) {
            do {
                for id in ids { try deps.extractionStore.candidates.setStatus(id, .accepted) }
                saveFailed = false
                refresh()
                deps.storyAI?.onUpdate?()
            } catch {
                saveFailed = true
            }
        }
        if saveFailed {
            Text("Couldn’t save your choice. You can try again.").font(.footnote).foregroundStyle(.red)
        }
    }
}
