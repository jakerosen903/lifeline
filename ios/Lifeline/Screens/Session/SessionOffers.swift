import SwiftUI

/// Settling in, at the planned length: a gentle question, never a stop.
struct WrapUpBanner: View {
    let onFinish: () -> Void
    let onKeepGoing: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Shall we leave it there for today?")
                .font(.system(.headline, design: .serif))
                .foregroundStyle(Theme.ink)
            HStack(spacing: 12) {
                Button("Finish", action: onFinish)
                    .buttonStyle(.bordered)
                    .tint(Theme.oliveOnFill)
                    .accessibilityIdentifier("session.wrapUpFinish")
                Button("Keep going", action: onKeepGoing)
                    .buttonStyle(.borderedProminent)
                    .tint(Theme.olive)
                    .accessibilityIdentifier("session.keepGoing")
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 18).fill(Theme.sand))
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("session.wrapUp")
    }
}
