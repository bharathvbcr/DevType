import AppKit
import SwiftUI

// MARK: - Permission Recovery View Model

enum PermissionRecoveryTab: Int, Hashable, CaseIterable {
    case status = 0
    case diagnostics = 1
}

struct PermissionCapabilityRowState: Identifiable, Equatable {
    let id: String
    let symbol: String
    var title: String
    var description: String
    var statusText: String
    var isGranted: Bool
    var openTitle: String
    var requestTitle: String
    var requestSymbol: String
    var requestIsPrimary: Bool
    var isRequestEnabled: Bool

    var openAccessibilityLabel: String {
        "\(openTitle) — \(title)"
    }

    var requestAccessibilityLabel: String {
        "\(requestTitle) — \(title)"
    }
}

@MainActor
final class PermissionRecoveryViewModel: ObservableObject {
    @Published var selectedTab: PermissionRecoveryTab = .status
    @Published var localizationVersion: Int = 0
    @Published var focusRequestToken: Int = 0

    @Published var summaryText: String = ""
    @Published var summaryColor: NSColor = DevTypeTheme.textPrimary
    @Published var livePreflightText: String = ""
    @Published var livePreflightColor: NSColor = DevTypeTheme.accentBright
    @Published var guidanceText: String = ""
    @Published var guidanceColor: NSColor = DevTypeTheme.textSecondary
    @Published var duplicateWarningText: String = ""
    @Published var settingsFallbackText: String = ""

    @Published var accessibilityRow: PermissionCapabilityRowState
    @Published var inputMonitoringRow: PermissionCapabilityRowState
    @Published var postEventRow: PermissionCapabilityRowState

    @Published var relaunchTitle: String
    @Published var relaunchIsPrimary: Bool = true

    @Published var extendedGuidanceText: String = ""
    @Published var isExtendedGuidanceExpanded: Bool = false

    let diagnosticsViewModel: PermissionDiagnosticsViewModel

    var onTabChanged: ((PermissionRecoveryTab) -> Void)?
    var onOpenAccessibility: (() -> Void)?
    var onRequestAccessibility: (() -> Void)?
    var onOpenInputMonitoring: (() -> Void)?
    var onRequestInputMonitoring: (() -> Void)?
    var onOpenPostEvent: (() -> Void)?
    var onRequestPostEvent: (() -> Void)?
    var onRelaunch: (() -> Void)?
    var onRecheck: (() -> Void)?
    var onTestExpansion: (() -> Void)?
    var onToggleExtendedGuidance: (() -> Void)?

    init(diagnosticsViewModel: PermissionDiagnosticsViewModel) {
        self.diagnosticsViewModel = diagnosticsViewModel
        let loc = LocalizationManager.shared
        let copy = PermissionCopy.localized(using: loc)
        self.accessibilityRow = PermissionCapabilityRowState(
            id: "accessibility",
            symbol: "accessibility",
            title: loc.s("recovery.cap.accessibility"),
            description: copy.unlockDescription(for: .accessibility),
            statusText: loc.s("recovery.status.missing"),
            isGranted: false,
            openTitle: copy.openSettingsButtonTitle(for: .accessibility),
            requestTitle: loc.s("recovery.request"),
            requestSymbol: "hand.raised",
            requestIsPrimary: true,
            isRequestEnabled: true
        )
        self.inputMonitoringRow = PermissionCapabilityRowState(
            id: "inputMonitoring",
            symbol: "keyboard",
            title: loc.s("recovery.cap.inputMonitoring"),
            description: copy.unlockDescription(for: .inputMonitoring),
            statusText: loc.s("recovery.status.missing"),
            isGranted: false,
            openTitle: copy.openSettingsButtonTitle(for: .inputMonitoring),
            requestTitle: loc.s("recovery.request"),
            requestSymbol: "hand.raised",
            requestIsPrimary: true,
            isRequestEnabled: true
        )
        self.postEventRow = PermissionCapabilityRowState(
            id: "postEvent",
            symbol: "cursorarrow.rays",
            title: loc.s("recovery.cap.postEvents"),
            description: copy.unlockDescription(for: .postEvent),
            statusText: loc.s("recovery.status.missing"),
            isGranted: false,
            openTitle: copy.openSettingsButtonTitle(for: .postEvent),
            requestTitle: loc.s("recovery.request"),
            requestSymbol: "hand.raised",
            requestIsPrimary: true,
            isRequestEnabled: true
        )
        self.relaunchTitle = loc.s("recovery.relaunch")
    }

    func requestInitialFocus() {
        focusRequestToken &+= 1
    }
}

// MARK: - Permission Recovery SwiftUI View

/// SwiftUI view for the Permission Recovery window (Status + Diagnostics tabs) with
/// Dynamic Type reflow, capability-scoped VoiceOver labels, and `@FocusState` focus handling.
struct PermissionRecoveryView: View {
    private enum FocusTarget: Hashable {
        case tabPicker
    }

    @ObservedObject var viewModel: PermissionRecoveryViewModel
    @Environment(\.devTypeThemeSnapshot) private var snapshot
    @Environment(\.devTypeLocalization) private var loc
    @FocusState private var focusedTarget: FocusTarget?

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            DevTypeBrandHeader(
                title: loc.s("recovery.title"),
                subtitle: loc.s("recovery.subtitle"),
                logoSize: 40
            )
            .padding(.top, 46)
            .padding(.horizontal, 22)

            Picker(loc.s("recovery.title"), selection: Binding(
                get: { viewModel.selectedTab },
                set: { newValue in
                    viewModel.selectedTab = newValue
                    viewModel.onTabChanged?(newValue)
                }
            )) {
                Text(loc.s("recovery.tab.status")).tag(PermissionRecoveryTab.status)
                Text(loc.s("recovery.tab.diagnostics")).tag(PermissionRecoveryTab.diagnostics)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .focused($focusedTarget, equals: .tabPicker)
            .accessibilityLabel(loc.s("recovery.title"))
            .padding(.horizontal, 22)

            Group {
                switch viewModel.selectedTab {
                case .status:
                    statusPane
                case .diagnostics:
                    PermissionDiagnosticsView(viewModel: viewModel.diagnosticsViewModel)
                        .padding(.horizontal, 22)
                        .padding(.bottom, 16)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }
        .id(viewModel.localizationVersion)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(DevTypeSwiftUIColors.windowBackground)
        .onAppear {
            focusedTarget = .tabPicker
        }
        .onChange(of: viewModel.focusRequestToken) { _, _ in
            focusedTarget = .tabPicker
        }
    }

    private var statusPane: some View {
        ScrollView(.vertical) {
            VStack(alignment: .leading, spacing: 14) {
                statusCard

                if !viewModel.settingsFallbackText.isEmpty {
                    Text(viewModel.settingsFallbackText)
                        .devTypeFont(.caption2)
                        .foregroundStyle(DevTypeSwiftUIColors.statusOrange)
                        .fixedSize(horizontal: false, vertical: true)
                }

                capabilityCard(
                    row: viewModel.accessibilityRow,
                    onOpen: { viewModel.onOpenAccessibility?() },
                    onRequest: { viewModel.onRequestAccessibility?() }
                )

                capabilityCard(
                    row: viewModel.inputMonitoringRow,
                    onOpen: { viewModel.onOpenInputMonitoring?() },
                    onRequest: { viewModel.onRequestInputMonitoring?() }
                )

                capabilityCard(
                    row: viewModel.postEventRow,
                    onOpen: { viewModel.onOpenPostEvent?() },
                    onRequest: { viewModel.onRequestPostEvent?() }
                )

                actionRow

                if !viewModel.extendedGuidanceText.isEmpty {
                    extendedGuidanceSection
                }
            }
            .padding(.top, 2)
            .padding(.horizontal, 22)
            .padding(.bottom, 22)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private var statusCard: some View {
        DevTypeGlassCard(padding: 16) {
            VStack(alignment: .leading, spacing: 6) {
                if !viewModel.summaryText.isEmpty {
                    Text(viewModel.summaryText)
                        .devTypeFont(.footnote, weight: .bold)
                        .foregroundStyle(Color(nsColor: viewModel.summaryColor))
                        .fixedSize(horizontal: false, vertical: true)
                }

                if !viewModel.livePreflightText.isEmpty {
                    Text(viewModel.livePreflightText)
                        .devTypeFont(.caption2, weight: .semibold, family: .monospaced)
                        .foregroundStyle(Color(nsColor: viewModel.livePreflightColor))
                        .fixedSize(horizontal: false, vertical: true)
                }

                if !viewModel.guidanceText.isEmpty {
                    Text(viewModel.guidanceText)
                        .devTypeFont(.caption2)
                        .foregroundStyle(Color(nsColor: viewModel.guidanceColor))
                        .fixedSize(horizontal: false, vertical: true)
                }

                if !viewModel.duplicateWarningText.isEmpty {
                    Text(viewModel.duplicateWarningText)
                        .devTypeFont(.caption2, weight: .semibold)
                        .foregroundStyle(DevTypeSwiftUIColors.statusOrange)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }

    private func capabilityCard(
        row: PermissionCapabilityRowState,
        onOpen: @escaping () -> Void,
        onRequest: @escaping () -> Void
    ) -> some View {
        DevTypeGlassCard(padding: 14) {
            VStack(alignment: .leading, spacing: 10) {
                HStack(alignment: .top, spacing: 12) {
                    DevTypeIconBadge(
                        symbolName: row.symbol,
                        tint: DevTypeSwiftUIColors.accent,
                        size: 34,
                        pointSize: 15
                    )

                    VStack(alignment: .leading, spacing: 2) {
                        Text(row.title)
                            .devTypeFont(.body, weight: .bold)
                            .foregroundStyle(DevTypeSwiftUIColors.textPrimary)
                            .fixedSize(horizontal: false, vertical: true)

                        Text(row.description)
                            .devTypeFont(.caption2)
                            .foregroundStyle(DevTypeSwiftUIColors.textSecondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)

                    Text(row.statusText)
                        .devTypeFont(.caption2, weight: .bold)
                        .foregroundStyle(
                            row.isGranted
                                ? DevTypeSwiftUIColors.statusGreen
                                : DevTypeSwiftUIColors.accentBright
                        )
                        .accessibilityLabel(row.title)
                        .accessibilityValue(row.statusText)
                }

                HStack {
                    Spacer(minLength: 0)
                    DevTypeAdaptiveButtonGroup(horizontalSpacing: 8, verticalSpacing: 8) {
                        Button(action: onOpen) {
                            DevTypeCapsuleLabel(row.openTitle, symbolName: "gearshape")
                        }
                        .buttonStyle(DevTypeCapsuleButtonStyle(.secondary))
                        .accessibilityLabel(row.openAccessibilityLabel)

                        Button(action: onRequest) {
                            DevTypeCapsuleLabel(row.requestTitle, symbolName: row.requestSymbol)
                        }
                        .buttonStyle(
                            DevTypeCapsuleButtonStyle(
                                row.requestIsPrimary ? .primary : .secondary
                            )
                        )
                        .disabled(!row.isRequestEnabled)
                        .accessibilityLabel(row.requestAccessibilityLabel)
                    }
                }
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(row.title)
    }

    private var actionRow: some View {
        DevTypeAdaptiveButtonGroup(horizontalSpacing: 10, verticalSpacing: 8) {
            Button {
                viewModel.onRelaunch?()
            } label: {
                DevTypeCapsuleLabel(viewModel.relaunchTitle, symbolName: "arrow.clockwise")
            }
            .buttonStyle(
                DevTypeCapsuleButtonStyle(
                    viewModel.relaunchIsPrimary ? .primary : .secondary,
                    fillWidth: true
                )
            )
            .accessibilityLabel(viewModel.relaunchTitle)

            Button {
                viewModel.onRecheck?()
            } label: {
                DevTypeCapsuleLabel(
                    loc.s("recovery.recheck"),
                    symbolName: "arrow.triangle.2.circlepath"
                )
            }
            .buttonStyle(DevTypeCapsuleButtonStyle(.secondary, fillWidth: true))
            .accessibilityLabel(loc.s("recovery.recheck"))

            Button {
                viewModel.onTestExpansion?()
            } label: {
                DevTypeCapsuleLabel(
                    loc.s("recovery.testExpansion"),
                    symbolName: "bolt.fill"
                )
            }
            .buttonStyle(DevTypeCapsuleButtonStyle(.secondary, fillWidth: true))
            .accessibilityLabel(loc.s("recovery.testExpansion"))
        }
    }

    private var extendedGuidanceSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            Button {
                viewModel.onToggleExtendedGuidance?()
            } label: {
                DevTypeCapsuleLabel(
                    viewModel.isExtendedGuidanceExpanded
                        ? loc.s("recovery.less")
                        : loc.s("recovery.more"),
                    symbolName: viewModel.isExtendedGuidanceExpanded ? "chevron.up" : "chevron.down"
                )
            }
            .buttonStyle(DevTypeCapsuleButtonStyle(.secondary))
            .accessibilityLabel(
                viewModel.isExtendedGuidanceExpanded
                    ? loc.s("recovery.less")
                    : loc.s("recovery.more")
            )

            if viewModel.isExtendedGuidanceExpanded {
                Text(viewModel.extendedGuidanceText)
                    .devTypeFont(.caption2)
                    .foregroundStyle(DevTypeSwiftUIColors.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }
}
