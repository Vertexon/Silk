import SwiftUI

struct PrivacyPolicySection: Identifiable {
    let id: String
    let heading: String
    let body: String

    init(heading: String, body: String) {
        self.id = heading
        self.heading = heading
        self.body = body
    }
}

enum PrivacyPolicyContent {
    static let title = "Privacy Policy"
    static let appName = "Silk"
    static let developer = "Isaac Heung"
    static let effectiveDate = "30 November 2026"

    static let sections: [PrivacyPolicySection] = [
        PrivacyPolicySection(
            heading: "Overview",
            body: "Silk is developed by Isaac Heung. Your privacy is important. Silk is designed to operate entirely offline and does not collect, store, transmit, or share any personal data or usage information."
        ),
        PrivacyPolicySection(
            heading: "Data Collection",
            body: "Silk does not collect any personal information, telemetry, analytics, crash reports, or usage behaviour. No accounts, sign-ins, or registrations are required to use the app."
        ),
        PrivacyPolicySection(
            heading: "Offline Operation and Local Processing",
            body: "All Python code you write, run, and save—along with any variables, plots, console output, and workspace files—is processed entirely offline on your device. None of your code, outputs, or files is ever transmitted to external servers."
        ),
        PrivacyPolicySection(
            heading: "Local Storage and Preferences",
            body: "Silk stores your editor preferences (such as layout and autocomplete settings) locally on your device using standard system preferences. Any files you open or save remain solely in the locations you choose on your device, and workspace files exist only locally within the app."
        ),
        PrivacyPolicySection(
            heading: "Third-Party Services",
            body: "Silk does not integrate any third-party analytics, advertising networks, tracking tools, or external data processors."
        ),
        PrivacyPolicySection(
            heading: "Children's Privacy",
            body: "Because Silk operates completely offline and collects no data whatsoever, it does not collect personal information from anyone, including children."
        ),
        PrivacyPolicySection(
            heading: "Changes to This Privacy Policy",
            body: "If this privacy policy is updated in the future, the revised policy will be published here with an updated effective date."
        ),
        PrivacyPolicySection(
            heading: "Contact",
            body: "If you have any questions or enquiries regarding this privacy policy, please contact the developer, Isaac Heung, via the App Store support page for Silk."
        ),
    ]
}

struct PrivacyPolicyView: View {
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("\(PrivacyPolicyContent.appName) \(PrivacyPolicyContent.title)")
                            .font(.system(size: 18, weight: .semibold, design: .rounded))
                            .foregroundStyle(IDEPalette.text)

                        Text("Developer: \(PrivacyPolicyContent.developer)")
                            .font(.system(size: 12.5))
                            .foregroundStyle(IDEPalette.secondaryText)

                        Text("Effective date: \(PrivacyPolicyContent.effectiveDate)")
                            .font(.system(size: 12.5))
                            .foregroundStyle(IDEPalette.secondaryText)
                    }
                    .padding(14)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(IDEPalette.panel, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                    .overlay {
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .strokeBorder(IDEPalette.stroke, lineWidth: 1)
                    }

                    ForEach(PrivacyPolicyContent.sections) { section in
                        VStack(alignment: .leading, spacing: 6) {
                            Text(section.heading)
                                .font(.system(size: 14, weight: .semibold, design: .rounded))
                                .foregroundStyle(IDEPalette.text)

                            Text(section.body)
                                .font(.system(size: 13))
                                .foregroundStyle(IDEPalette.secondaryText)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                }
                .padding(18)
                .frame(maxWidth: .infinity, alignment: .leading)
                .textSelection(.enabled)
            }
            .background(IDEPalette.backdrop)
            .navigationTitle(PrivacyPolicyContent.title)
            .ideInlineNavigationTitle()
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
        }
        #if os(macOS)
        .frame(minWidth: 480, minHeight: 460)
        #endif
        .presentationDetents([.medium, .large])
        .presentationBackground(IDEPalette.backdrop)
    }
}
