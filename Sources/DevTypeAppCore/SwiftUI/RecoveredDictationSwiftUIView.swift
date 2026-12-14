import SwiftUI

// MARK: - Recovered Dictation View Model

@MainActor
final class RecoveredDictationViewModel: ObservableObject {
    let guidance: String
    let transcript: String
    let isDelivered: Bool
    @Published var focusRequestToken: Int = 0

    var onCopy: (() -> Void)?
    var onInsert: (() -> Void)?
    var onDelete: (() -> Void)?
    var onClose: (() -> Void)?

    init(guidance: String, transcript: String, isDelivered: Bool = false) {
        self.guidance = guidance
        self.transcript = transcript
        self.isDelivered = isDelivered
    }

    func requestInitialFocus() {
        focusRequestToken &+= 1
    }
}

// MARK: - Recovered Dictation SwiftUI View

/// SwiftUI review surface for a retained voice dictation session (delivered or undelivered).
struct RecoveredDictationView: View {
    private enum FocusControl: Hashable {
        case copyButton
    }

    @ObservedObject var viewModel: RecoveredDictationViewModel
    @Environment(\.devTypeThemeSnapshot) private var snapshot
    @Environment(\.devTypeLocalization) private var loc
    @FocusState private var focusedControl: FocusControl?

    var body: some View {
        let subtitleKey = viewModel.isDelivered
            ? "activity.recovery.subtitle.delivered"
            : "activity.recovery.subtitle"

        VStack(alignment: .leading, spacing: 14) {
            DevTypeBrandHeader(
                title: loc.s("activity.recovery.title"),
                subtitle: loc.s(subtitleKey),
                logoSize: 36
            )

            Text(viewModel.guidance)
                .devTypeFont(.caption2)
                .foregroundStyle(DevTypeSwiftUIColors.textSecondary)
                .fixedSize(horizontal: false, vertical: true)

            ScrollView(.vertical) {
                Text(viewModel.transcript)
                    .devTypeFont(.body)
                    .foregroundStyle(DevTypeSwiftUIColors.textPrimary)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(10)
                    .accessibilityLabel(loc.s("activity.recovery.transcript"))
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(
                RoundedRectangle(cornerRadius: DevTypeTheme.Radius.control, style: .continuous)
                    .fill(DevTypeSwiftUIColors.editorWellBackgroundStrong)
            )
            .overlay(
                RoundedRectangle(cornerRadius: DevTypeTheme.Radius.control, style: .continuous)
                    .strokeBorder(DevTypeSwiftUIColors.hairline, lineWidth: snapshot.borderWidth)
            )

            HStack {
                Spacer(minLength: 0)
                DevTypeAdaptiveButtonGroup(horizontalSpacing: 8, verticalSpacing: 8) {
                    Button {
                        viewModel.onDelete?()
                    } label: {
                        DevTypeCapsuleLabel(loc.s("common.delete"), symbolName: "trash")
                    }
                    .buttonStyle(DevTypeCapsuleButtonStyle(.destructive))
                    .accessibilityLabel(loc.s("common.delete"))

                    Button {
                        viewModel.onClose?()
                    } label: {
                        DevTypeCapsuleLabel(loc.s("common.close"))
                    }
                    .buttonStyle(DevTypeCapsuleButtonStyle(.secondary))
                    .keyboardShortcut(.cancelAction)
                    .accessibilityLabel(loc.s("common.close"))

                    Button {
                        viewModel.onInsert?()
                    } label: {
                        DevTypeCapsuleLabel(
                            loc.s("activity.recovery.insertPreviousApp"),
                            symbolName: "text.insert"
                        )
                    }
                    .buttonStyle(DevTypeCapsuleButtonStyle(.secondary))
                    .accessibilityLabel(loc.s("activity.recovery.insertPreviousApp"))

                    Button {
                        viewModel.onCopy?()
                    } label: {
                        DevTypeCapsuleLabel(loc.s("common.copy"), symbolName: "doc.on.doc")
                    }
                    .buttonStyle(DevTypeCapsuleButtonStyle(.primary))
                    .keyboardShortcut(.defaultAction)
                    .focused($focusedControl, equals: .copyButton)
                    .accessibilityLabel(loc.s("common.copy"))
                }
            }
        }
        .padding(.top, 42)
        .padding(.horizontal, 22)
        .padding(.bottom, 18)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(DevTypeSwiftUIColors.windowBackground)
        .onAppear {
            focusedControl = .copyButton
        }
        .onChange(of: viewModel.focusRequestToken) { _, _ in
            focusedControl = .copyButton
        }
    }
}
