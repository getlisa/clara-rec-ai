import SwiftUI

/// Placeholder for the quote list, which needs copilot-server — currently returning 504 from the
/// staging gateway.
///
/// It proves the signed-in identity the server will see is the one we think it is. Photos come
/// only from the capture button on the glasses, so there is no capture control here. Replace it
/// with `EstimatesListView` in Phase 3.
struct EstimatesHomeView: View {
    let session: AuthSession

    var body: some View {
        List {
            Section("Signed in") {
                LabeledContent("Name", value: session.user?.displayName ?? "—")
                LabeledContent("Email", value: session.claims?.email ?? session.user?.email ?? "—")
                LabeledContent("Role", value: session.claims?.role ?? "—")
                LabeledContent("Company") {
                    Text(session.claims?.companyId.map(String.init) ?? "—")
                        .monospacedDigit()
                }
                if let expiry = session.claims?.expiresAt {
                    LabeledContent("Token expires") {
                        Text(expiry, format: .relative(presentation: .named))
                            .foregroundStyle(session.claims?.isExpired == true ? .red : .secondary)
                    }
                }
            }

            Section {
                Label("Quote list needs copilot-server", systemImage: "clock.badge.exclamationmark")
                    .foregroundStyle(.secondary)
            } footer: {
                Text("The staging API gateway is returning 504. Estimates load once it is back.")
            }

            Section {
                Button("Sign out", role: .destructive) {
                    Task { await session.signOut() }
                }
                .disabled(session.isWorking)
            }
        }
    }
}
