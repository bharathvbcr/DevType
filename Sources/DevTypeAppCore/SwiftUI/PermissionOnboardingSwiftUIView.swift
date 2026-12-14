import AppKit
import ExpanderEngine
import SwiftUI

// MARK: - Permission Onboarding View Model

struct OnboardingStarterChipState: Identifiable, Equatable {
    let id: UUID
    let triggerKeyword: String
    let isSelected: Bool
    let isEnabled: Bool
}

@MainActor
final class PermissionOnboardingViewModel: ObservableObject {
    enum FocusTarget: Hashable {
        case primaryButton
        case sandboxField
    }

    @Published var step: PermissionOnboardingController.Step = .welcome
    @Published var localizationVersion: Int = 0
    @Published var focusTargetToken: Int = 0
    @Published var requestedFocusTarget: FocusTarget = .primaryButton

    @Published var stepBadgeText: String = ""
    @Published var completedStepIndex: Int = 0

    @Published var titleText: String = ""
    @Published var bodyText: String = ""
    @Published var statusText: String = ""
    @Published var statusColor: NSColor = DevTypeTheme.textSecondary

    @Published var isLimitedModeBannerVisible: Bool = false
    @Published var limitedModeText: String = ""
    @Published var isLimitedModeActionVisible: Bool = false
    @Published var isLimitedModeActionEnabled: Bool = true
    @Published var limitedModeActionTitle: String = LocalizationManager.shared.s("onboarding.openHomeLimitedMode")

    @Published var isAnomalyBannerVisible: Bool = false
    @Published var anomalyText: String = ""

    @Published var isTroubleshootingExpanded: Bool = false
    @Published var troubleshootingTitle: String = LocalizationManager.shared.s("onboarding.troubleshooting.title")
    @Published var identityText: String = ""

    @Published var isSandboxVisible: Bool = false
    @Published var sandboxTitle: String = ""
    @Published var sandboxHint: String = ""
    @Published var sandboxHintColor: NSColor = DevTypeTheme.textSecondary
    @Published var sandboxPlaceholder: String = ""
    @Published var sandboxInputText: String = ""
    @Published var isSandboxEnabled: Bool = false
    @Published var isSandboxVerified: Bool = false
    @Published var sandboxVerifiedText: String = ""
    @Published var isSandboxInactiveBadgeVisible: Bool = false
    @Published var sandboxInactiveBadgeText: String = ""
    @Published var sandboxChips: [OnboardingStarterChipState] = []
    @Published var isSandboxActionsVisible: Bool = false
    @Published var sandboxRecoveryTargetKind: PermissionKind?
    @Published var isSandboxRequestPermissionVisible: Bool = false
    @Published var isSandboxRequestPermissionEnabled: Bool = true
    @Published var sandboxRequestPermissionTitle: String = ""
    @Published var isSandboxOpenSettingsVisible: Bool = false
    @Published var isSandboxTestExpansionVisible: Bool = false
    @Published var sandboxTestExpansionTitle: String = ""
    @Published var sandboxOpenSettingsTitle: String = ""

    @Published var isBackVisible: Bool = false
    @Published var backTitle: String = LocalizationManager.shared.s("onboarding.back")
    @Published var cancelTitle: String = LocalizationManager.shared.s("onboarding.skip")
    @Published var isUtilityVisible: Bool = false
    @Published var isUtilityEnabled: Bool = true
    @Published var utilityTitle: String = ""
    @Published var isSecondaryVisible: Bool = false
    @Published var isSecondaryEnabled: Bool = true
    @Published var secondaryTitle: String = ""
    @Published var isPrimaryEnabled: Bool = true
    @Published var primaryTitle: String = LocalizationManager.shared.s("onboarding.continue")

    var onPrimary: (() -> Void)?
    var onSecondary: (() -> Void)?
    var onUtility: (() -> Void)?
    var onBack: (() -> Void)?
    var onCancel: (() -> Void)?
    var onToggleTroubleshooting: (() -> Void)?
    var onOpenHomeLimitedMode: (() -> Void)?
    var onSelectSandboxChip: ((String) -> Void)?
    var onSandboxTextChanged: ((String) -> Void)?
    var onSandboxRequestPermission: (() -> Void)?
    var onSandboxTestExpansion: (() -> Void)?
    var onSandboxOpenSettings: (() -> Void)?

    func requestFocus(_ target: FocusTarget) {
        requestedFocusTarget = target
        focusTargetToken &+= 1
    }
}

// MARK: - Permission Onboarding SwiftUI View

/// SwiftUI implementation of the 4-step first-run permission onboarding wizard.
struct PermissionOnboardingView: View {
    @ObservedObject var viewModel: PermissionOnboardingViewModel
    @Environment(\.devTypeThemeSnapshot) private var snapshot
    @Environment(\.devTypeLocalization) private var loc
    @FocusState private var focusedTarget: PermissionOnboardingViewModel.FocusTarget?

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            headerRow
                .padding(.top, 44)
                .padding(.horizontal, 22)

            progressBar
                .padding(.horizontal, 22)

            ScrollView(.vertical) {
                contentCard
                    .padding(.horizontal, 20)
                    .padding(.vertical, 2)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)

            footerBar
                .padding(.horizontal, 22)
                .padding(.bottom, 16)
        }
        .id(viewModel.localizationVersion)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(DevTypeSwiftUIColors.windowBackground)
        .onAppear {
            focusedTarget = viewModel.requestedFocusTarget
        }
        .onChange(of: viewModel.focusTargetToken) { _, _ in
            focusedTarget = viewModel.requestedFocusTarget
        }
    }

    private var headerRow: some View {
        HStack(alignment: .center, spacing: 10) {
            DevTypeBrandHeader(
                title: loc.s("onboarding.title"),
                subtitle: loc.s("onboarding.subtitle"),
                logoSize: 38
            )
            Spacer(minLength: 8)
            DevTypePillBadge(
                text: viewModel.stepBadgeText,
                tint: DevTypeSwiftUIColors.accent
            )
        }
    }

    private var progressBar: some View {
        HStack(spacing: 6) {
            ForEach(0..<PermissionOnboardingController.Step.allCases.count, id: \.self) { index in
                RoundedRectangle(cornerRadius: 2, style: .continuous)
                    .fill(
                        index <= viewModel.completedStepIndex
                            ? DevTypeSwiftUIColors.accent
                            : DevTypeSwiftUIColors.contrastOverlay(0.14)
                    )
                    .frame(height: 4)
            }
        }
        .accessibilityHidden(true)
    }

    private var contentCard: some View {
        DevTypeGlassCard(tint: DevTypeSwiftUIColors.accent.opacity(0.06), padding: 20) {
            VStack(alignment: .leading, spacing: 12) {
                Text(viewModel.titleText)
                    .devTypeFont(.title, weight: .bold)
                    .foregroundStyle(DevTypeSwiftUIColors.textPrimary)
                    .fixedSize(horizontal: false, vertical: true)

                Text(viewModel.bodyText)
                    .devTypeFont(.footnote)
                    .foregroundStyle(DevTypeSwiftUIColors.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)

                if viewModel.isSandboxVisible {
                    sandboxSection
                }

                if !viewModel.statusText.isEmpty {
                    Text(viewModel.statusText)
                        .devTypeFont(.caption, weight: .semibold)
                        .foregroundStyle(Color(nsColor: viewModel.statusColor))
                        .fixedSize(horizontal: false, vertical: true)
                }

                if viewModel.isLimitedModeBannerVisible {
                    limitedModeBanner
                }

                if viewModel.isAnomalyBannerVisible {
                    anomalyBanner
                }

                Divider()
                    .overlay(DevTypeSwiftUIColors.hairline)

                troubleshootingSection
            }
        }
    }

    private var sandboxSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Text(viewModel.sandboxTitle)
                    .devTypeFont(.callout, weight: .semibold)
                    .foregroundStyle(DevTypeSwiftUIColors.textPrimary)

                Spacer(minLength: 4)

                if viewModel.isSandboxInactiveBadgeVisible {
                    DevTypePillBadge(
                        text: viewModel.sandboxInactiveBadgeText,
                        tint: DevTypeSwiftUIColors.statusOrange
                    )
                }

                if viewModel.isSandboxVerified {
                    HStack(spacing: 4) {
                        Image(systemName: "checkmark.circle.fill")
                            .font(.system(size: snapshot.scaled(13), weight: .semibold))
                            .foregroundStyle(DevTypeSwiftUIColors.statusGreen)
                            .accessibilityHidden(true)
                        Text(viewModel.sandboxVerifiedText)
                            .devTypeFont(.caption, weight: .semibold)
                            .foregroundStyle(DevTypeSwiftUIColors.statusGreen)
                    }
                }
            }

            Text(viewModel.sandboxHint)
                .devTypeFont(.caption2)
                .foregroundStyle(Color(nsColor: viewModel.sandboxHintColor))
                .fixedSize(horizontal: false, vertical: true)

            if !viewModel.sandboxChips.isEmpty {
                LazyVGrid(
                    columns: [GridItem(.adaptive(minimum: 84), spacing: 6)],
                    alignment: .leading,
                    spacing: 6
                ) {
                    ForEach(viewModel.sandboxChips) { chip in
                        Button {
                            viewModel.onSelectSandboxChip?(chip.triggerKeyword)
                        } label: {
                            Text(chip.triggerKeyword)
                                .devTypeFont(.caption, weight: .semibold, family: .monospaced)
                                .foregroundStyle(
                                    chip.isSelected
                                        ? DevTypeSwiftUIColors.accentBright
                                        : DevTypeSwiftUIColors.textPrimary
                                )
                                .padding(.horizontal, 9)
                                .padding(.vertical, 4)
                                .background(
                                    Capsule(style: .continuous)
                                        .fill(
                                            chip.isSelected
                                                ? DevTypeSwiftUIColors.accent.opacity(0.24)
                                                : DevTypeSwiftUIColors.subtleControlFill
                                        )
                                )
                                .overlay(
                                    Capsule(style: .continuous)
                                        .strokeBorder(
                                            chip.isSelected
                                                ? DevTypeSwiftUIColors.accent.opacity(0.65)
                                                : DevTypeSwiftUIColors.hairline,
                                            lineWidth: snapshot.borderWidth
                                        )
                                )
                        }
                        .buttonStyle(.plain)
                        .disabled(!chip.isEnabled)
                        .opacity(chip.isEnabled ? 1.0 : 0.45)
                        .accessibilityLabel(chip.triggerKeyword)
                    }
                }
            }

            TextField(viewModel.sandboxPlaceholder, text: $viewModel.sandboxInputText)
                .textFieldStyle(.roundedBorder)
                .devTypeFont(.callout, family: .monospaced)
                .disabled(!viewModel.isSandboxEnabled)
                .focused($focusedTarget, equals: .sandboxField)
                .accessibilityLabel(viewModel.sandboxTitle)
                .onSubmit {
                    // Consume Return inside the sandbox field so Finish (.defaultAction) is not triggered.
                }
                .onChange(of: viewModel.sandboxInputText) { _, newValue in
                    viewModel.onSandboxTextChanged?(newValue)
                }

            if viewModel.isSandboxActionsVisible {
                DevTypeAdaptiveButtonGroup(horizontalSpacing: 8, verticalSpacing: 8) {
                    if viewModel.isSandboxRequestPermissionVisible {
                        Button {
                            viewModel.onSandboxRequestPermission?()
                        } label: {
                            DevTypeCapsuleLabel(viewModel.sandboxRequestPermissionTitle)
                        }
                        .buttonStyle(DevTypeCapsuleButtonStyle(.secondary, controlSize: .small))
                        .disabled(!viewModel.isSandboxRequestPermissionEnabled)
                        .accessibilityLabel(viewModel.sandboxRequestPermissionTitle)
                    }

                    if viewModel.isSandboxOpenSettingsVisible {
                        Button {
                            viewModel.onSandboxOpenSettings?()
                        } label: {
                            DevTypeCapsuleLabel(viewModel.sandboxOpenSettingsTitle)
                        }
                        .buttonStyle(DevTypeCapsuleButtonStyle(.secondary, controlSize: .small))
                        .accessibilityLabel(viewModel.sandboxOpenSettingsTitle)
                    }

                    if viewModel.isSandboxTestExpansionVisible {
                        Button {
                            viewModel.onSandboxTestExpansion?()
                        } label: {
                            DevTypeCapsuleLabel(viewModel.sandboxTestExpansionTitle)
                        }
                        .buttonStyle(DevTypeCapsuleButtonStyle(.secondary, controlSize: .small))
                        .accessibilityLabel(viewModel.sandboxTestExpansionTitle)
                    }
                }
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(DevTypeSwiftUIColors.editorWellBackground)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(sandboxBorderColor, lineWidth: snapshot.borderWidth)
        )
    }

    private var sandboxBorderColor: Color {
        if viewModel.isSandboxVerified {
            return DevTypeSwiftUIColors.statusGreen.opacity(0.55)
        }
        if viewModel.isSandboxEnabled {
            return DevTypeSwiftUIColors.accent.opacity(0.32)
        }
        return DevTypeSwiftUIColors.statusOrange.opacity(0.45)
    }

    private var limitedModeBanner: some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: "info.circle")
                .font(.system(size: snapshot.scaled(15), weight: .medium))
                .foregroundStyle(DevTypeSwiftUIColors.statusOrange)
                .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 8) {
                Text(viewModel.limitedModeText)
                    .devTypeFont(.caption)
                    .foregroundStyle(DevTypeSwiftUIColors.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)

                if viewModel.isLimitedModeActionVisible {
                    Button {
                        viewModel.onOpenHomeLimitedMode?()
                    } label: {
                        DevTypeCapsuleLabel(viewModel.limitedModeActionTitle)
                    }
                    .buttonStyle(DevTypeCapsuleButtonStyle(.secondary, controlSize: .small))
                    .disabled(!viewModel.isLimitedModeActionEnabled)
                    .accessibilityLabel(viewModel.limitedModeActionTitle)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(DevTypeSwiftUIColors.editorWellBackgroundStrong)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(DevTypeSwiftUIColors.statusOrange.opacity(0.32), lineWidth: snapshot.borderWidth)
        )
    }

    private var anomalyBanner: some View {
        Text(viewModel.anomalyText)
            .devTypeFont(.caption, weight: .medium)
            .foregroundStyle(DevTypeSwiftUIColors.statusOrange)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 12)
            .padding(.vertical, 9)
            .background(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(DevTypeSwiftUIColors.statusOrange.opacity(0.12))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .strokeBorder(DevTypeSwiftUIColors.statusOrange.opacity(0.35), lineWidth: snapshot.borderWidth)
            )
    }

    private var troubleshootingSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            Button {
                viewModel.onToggleTroubleshooting?()
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: viewModel.isTroubleshootingExpanded ? "chevron.down" : "chevron.right")
                        .font(.system(size: snapshot.scaled(11), weight: .semibold))
                        .foregroundStyle(DevTypeSwiftUIColors.textSecondary)
                        .accessibilityHidden(true)

                    Text(viewModel.troubleshootingTitle)
                        .devTypeFont(.footnote, weight: .medium)
                        .foregroundStyle(DevTypeSwiftUIColors.textSecondary)

                    Spacer(minLength: 0)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(viewModel.troubleshootingTitle)
            .accessibilityValue(
                loc.s(
                    viewModel.isTroubleshootingExpanded
                        ? "ax.symbol.disclosureOpen"
                        : "ax.symbol.disclosureClosed"
                )
            )

            if viewModel.isTroubleshootingExpanded {
                Text(viewModel.identityText)
                    .devTypeFont(.micro, family: .monospaced)
                    .foregroundStyle(DevTypeSwiftUIColors.accentBright)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 10)
                    .background(
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .fill(DevTypeSwiftUIColors.editorWellBackgroundStrong)
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .strokeBorder(DevTypeSwiftUIColors.hairline, lineWidth: snapshot.borderWidth)
                    )
            }
        }
    }

    private var footerBar: some View {
        ViewThatFits(in: .horizontal) {
            HStack(alignment: .center, spacing: 12) {
                leftFooterButtons
                Spacer(minLength: 12)
                rightFooterButtons
            }
            VStack(alignment: .trailing, spacing: 10) {
                rightFooterButtons
                HStack {
                    leftFooterButtons
                    Spacer(minLength: 0)
                }
            }
        }
    }

    private var leftFooterButtons: some View {
        HStack(spacing: 10) {
            if viewModel.isBackVisible {
                Button {
                    viewModel.onBack?()
                } label: {
                    DevTypeCapsuleLabel(viewModel.backTitle)
                }
                .buttonStyle(DevTypeCapsuleButtonStyle(.secondary))
                .accessibilityLabel(viewModel.backTitle)
            }

            Button {
                viewModel.onCancel?()
            } label: {
                Text(viewModel.cancelTitle)
                    .devTypeFont(.caption)
                    .foregroundStyle(DevTypeSwiftUIColors.textTertiary)
                    .padding(.horizontal, 4)
                    .padding(.vertical, 4)
            }
            .buttonStyle(.plain)
            .keyboardShortcut(.cancelAction)
            .accessibilityLabel(viewModel.cancelTitle)
        }
    }

    private var rightFooterButtons: some View {
        DevTypeAdaptiveButtonGroup(horizontalSpacing: 8, verticalSpacing: 8) {
            if viewModel.isUtilityVisible {
                Button {
                    viewModel.onUtility?()
                } label: {
                    DevTypeCapsuleLabel(viewModel.utilityTitle)
                }
                .buttonStyle(DevTypeCapsuleButtonStyle(.secondary))
                .disabled(!viewModel.isUtilityEnabled)
                .accessibilityLabel(viewModel.utilityTitle)
            }

            if viewModel.isSecondaryVisible {
                Button {
                    viewModel.onSecondary?()
                } label: {
                    DevTypeCapsuleLabel(viewModel.secondaryTitle)
                }
                .buttonStyle(DevTypeCapsuleButtonStyle(.secondary))
                .disabled(!viewModel.isSecondaryEnabled)
                .accessibilityLabel(viewModel.secondaryTitle)
            }

            Button {
                viewModel.onPrimary?()
            } label: {
                DevTypeCapsuleLabel(viewModel.primaryTitle)
            }
            .buttonStyle(DevTypeCapsuleButtonStyle(.primary))
            .disabled(!viewModel.isPrimaryEnabled)
            .keyboardShortcut(.defaultAction)
            .focused($focusedTarget, equals: .primaryButton)
            .accessibilityLabel(viewModel.primaryTitle)
        }
    }
}
