import AppKit
import SwiftUI

// MARK: - Permission Diagnostics View Model

@MainActor
final class PermissionDiagnosticsViewModel: ObservableObject {
    struct CrashHistoryItem: Identifiable, Equatable {
        let id: UUID
        let menuTitle: String
    }

    @Published var bundleIDText: String = ""
    @Published var appPathText: String = ""
    @Published var cdHashText: String = LocalizationManager.shared.s("diagnostics.cdHash.loading")
    @Published var designatedRequirementText: String = ""
    @Published var siblingPaths: [String] = []
    @Published var injectHealthText: String = ""

    @Published var crashItems: [CrashHistoryItem] = []
    @Published var selectedCrashID: UUID?
    @Published var crashMetadataSummary: String = ""
    @Published var crashStatusText: String = ""
    @Published var crashStatusColor: NSColor = DevTypeTheme.textSecondary
    @Published var isExportCrashEnabled: Bool = false
    @Published var isInspectCrashEnabled: Bool = false
    @Published var showRevealCrashBundle: Bool = false

    @Published var filterQuery: String = ""
    @Published var logPreviewText: String = LocalizationManager.shared.s("diagnostics.logs.loading")
    @Published var logsStatusText: String = LocalizationManager.shared.s("diagnostics.logs.idle")
    @Published var logsStatusColor: NSColor = DevTypeTheme.textSecondary
    @Published var copyButtonTitle: String = LocalizationManager.shared.s("diagnostics.copy")
    @Published var isCopyEnabled: Bool = true
    @Published var exportButtonTitle: String = LocalizationManager.shared.s("diagnostics.export")
    @Published var isExportEnabled: Bool = true
    @Published var isRefreshEnabled: Bool = true
    @Published var focusRequestToken: Int = 0

    var onSelectCrash: ((UUID?) -> Void)?
    var onExportCrashBundle: (() -> Void)?
    var onInspectCrash: (() -> Void)?
    var onRevealCrashBundle: (() -> Void)?
    var onFilterChanged: ((String) -> Void)?
    var onCopyLogs: (() -> Void)?
    var onExportLogs: (() -> Void)?
    var onReportIssue: (() -> Void)?
    var onRefreshLogs: (() -> Void)?

    func requestFocus() {
        focusRequestToken &+= 1
    }
}

// MARK: - Permission Diagnostics SwiftUI View

/// SwiftUI implementation of the Permission Diagnostics pane with multi-line selectable
/// `cdHash` and `designatedRequirement` display, live log filtering, and Dynamic Type reflow.
struct PermissionDiagnosticsView: View {
    private enum FocusField: Hashable {
        case filter
    }

    @ObservedObject var viewModel: PermissionDiagnosticsViewModel
    @Environment(\.devTypeThemeSnapshot) private var snapshot
    @Environment(\.devTypeLocalization) private var loc
    @FocusState private var focusedField: FocusField?

    var body: some View {
        ScrollView(.vertical) {
            VStack(alignment: .leading, spacing: 14) {
                identityCard
                crashHistoryCard
                logsCard
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .onChange(of: viewModel.focusRequestToken) { _, _ in
            focusedField = .filter
        }
    }

    private var identityCard: some View {
        DevTypeGlassCard(padding: 16) {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 10) {
                    DevTypeIconBadge(
                        symbolName: "number.square",
                        tint: DevTypeSwiftUIColors.accent,
                        size: 30,
                        pointSize: 13
                    )
                    Text(loc.s("diagnostics.identity.title"))
                        .devTypeFont(.body, weight: .bold)
                        .foregroundStyle(DevTypeSwiftUIColors.textPrimary)
                        .fixedSize(horizontal: false, vertical: true)
                }

                VStack(alignment: .leading, spacing: 6) {
                    Text(loc.s("diagnostics.identity.hint"))
                        .devTypeFont(.caption2)
                        .foregroundStyle(DevTypeSwiftUIColors.textSecondary)
                        .fixedSize(horizontal: false, vertical: true)

                    if !viewModel.bundleIDText.isEmpty {
                        Text(viewModel.bundleIDText)
                            .devTypeFont(.caption2, weight: .semibold, family: .monospaced)
                            .foregroundStyle(DevTypeSwiftUIColors.accentBright)
                            .textSelection(.enabled)
                            .fixedSize(horizontal: false, vertical: true)
                    }

                    if !viewModel.appPathText.isEmpty {
                        Text(viewModel.appPathText)
                            .devTypeFont(.caption2, family: .monospaced)
                            .foregroundStyle(DevTypeSwiftUIColors.textSecondary)
                            .textSelection(.enabled)
                            .fixedSize(horizontal: false, vertical: true)
                    }

                    Text(viewModel.cdHashText)
                        .devTypeFont(.caption2, family: .monospaced)
                        .foregroundStyle(DevTypeSwiftUIColors.textSecondary)
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)

                    if !viewModel.designatedRequirementText.isEmpty {
                        Text(viewModel.designatedRequirementText)
                            .devTypeFont(.caption2, family: .monospaced)
                            .foregroundStyle(DevTypeSwiftUIColors.textSecondary)
                            .textSelection(.enabled)
                            .fixedSize(horizontal: false, vertical: true)
                    }

                    if !viewModel.siblingPaths.isEmpty {
                        Text(loc.s("diagnostics.siblings") + "\n" + viewModel.siblingPaths.joined(separator: "\n"))
                            .devTypeFont(.caption2, family: .monospaced)
                            .foregroundStyle(DevTypeSwiftUIColors.statusOrange)
                            .textSelection(.enabled)
                            .fixedSize(horizontal: false, vertical: true)
                    }

                    Divider()
                        .overlay(DevTypeSwiftUIColors.hairline)
                        .padding(.vertical, 2)

                    if !viewModel.injectHealthText.isEmpty {
                        Text(viewModel.injectHealthText)
                            .devTypeFont(.caption2, weight: .medium)
                            .foregroundStyle(DevTypeSwiftUIColors.textSecondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
        }
    }

    private var crashHistoryCard: some View {
        DevTypeGlassCard(padding: 16) {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 10) {
                    DevTypeIconBadge(
                        symbolName: "clock.arrow.circlepath",
                        tint: DevTypeSwiftUIColors.statusOrange,
                        size: 30,
                        pointSize: 13
                    )
                    Text(loc.s("diagnostics.crashes.title"))
                        .devTypeFont(.body, weight: .bold)
                        .foregroundStyle(DevTypeSwiftUIColors.textPrimary)
                        .fixedSize(horizontal: false, vertical: true)
                }

                VStack(alignment: .leading, spacing: 8) {
                    Text(loc.s("diagnostics.crashes.hint"))
                        .devTypeFont(.caption2)
                        .foregroundStyle(DevTypeSwiftUIColors.textSecondary)
                        .fixedSize(horizontal: false, vertical: true)

                    if viewModel.crashItems.isEmpty {
                        Text(loc.s("diagnostics.crashes.empty"))
                            .devTypeFont(.caption2)
                            .foregroundStyle(DevTypeSwiftUIColors.textSecondary)
                            .fixedSize(horizontal: false, vertical: true)
                    } else {
                        Picker(
                            loc.s("diagnostics.crashes.selector"),
                            selection: Binding(
                                get: { viewModel.selectedCrashID },
                                set: { newValue in
                                    viewModel.onSelectCrash?(newValue)
                                }
                            )
                        ) {
                            ForEach(viewModel.crashItems) { item in
                                Text(item.menuTitle).tag(Optional(item.id))
                            }
                        }
                        .pickerStyle(.menu)
                        .labelsHidden()
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .accessibilityLabel(loc.s("diagnostics.crashes.selector"))

                        if !viewModel.crashMetadataSummary.isEmpty {
                            Text(viewModel.crashMetadataSummary)
                                .devTypeFont(.caption2, family: .monospaced)
                                .foregroundStyle(DevTypeSwiftUIColors.textSecondary)
                                .textSelection(.enabled)
                                .fixedSize(horizontal: false, vertical: true)
                        }

                        if !viewModel.crashStatusText.isEmpty {
                            Text(viewModel.crashStatusText)
                                .devTypeFont(.caption2)
                                .foregroundStyle(Color(nsColor: viewModel.crashStatusColor))
                                .fixedSize(horizontal: false, vertical: true)
                        }

                        DevTypeAdaptiveButtonGroup(horizontalSpacing: 8, verticalSpacing: 8) {
                            Button {
                                viewModel.onExportCrashBundle?()
                            } label: {
                                DevTypeCapsuleLabel(
                                    loc.s("diagnostics.crashes.export"),
                                    symbolName: "square.and.arrow.down"
                                )
                            }
                            .buttonStyle(DevTypeCapsuleButtonStyle(.primary))
                            .disabled(!viewModel.isExportCrashEnabled)
                            .accessibilityLabel(loc.s("diagnostics.crashes.export"))

                            Button {
                                viewModel.onInspectCrash?()
                            } label: {
                                DevTypeCapsuleLabel(
                                    loc.s("diagnostics.crashes.inspect"),
                                    symbolName: "exclamationmark.triangle"
                                )
                            }
                            .buttonStyle(DevTypeCapsuleButtonStyle(.secondary))
                            .disabled(!viewModel.isInspectCrashEnabled)
                            .accessibilityLabel(loc.s("diagnostics.crashes.inspect"))

                            if viewModel.showRevealCrashBundle {
                                Button {
                                    viewModel.onRevealCrashBundle?()
                                } label: {
                                    DevTypeCapsuleLabel(
                                        loc.s("crash.action.reveal"),
                                        symbolName: "folder"
                                    )
                                }
                                .buttonStyle(DevTypeCapsuleButtonStyle(.secondary))
                                .accessibilityLabel(loc.s("crash.action.reveal"))
                            }
                        }
                    }
                }
            }
        }
    }

    private var logsCard: some View {
        DevTypeGlassCard(padding: 16) {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 10) {
                    DevTypeIconBadge(
                        symbolName: "doc.text.magnifyingglass",
                        tint: DevTypeSwiftUIColors.accent,
                        size: 30,
                        pointSize: 13
                    )
                    Text(loc.s("diagnostics.logs.title"))
                        .devTypeFont(.body, weight: .bold)
                        .foregroundStyle(DevTypeSwiftUIColors.textPrimary)
                        .fixedSize(horizontal: false, vertical: true)
                }

                Text(loc.s("diagnostics.logs.hint"))
                    .devTypeFont(.caption2)
                    .foregroundStyle(DevTypeSwiftUIColors.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)

                Text(viewModel.logsStatusText)
                    .devTypeFont(.caption2)
                    .foregroundStyle(Color(nsColor: viewModel.logsStatusColor))
                    .fixedSize(horizontal: false, vertical: true)

                HStack(spacing: 6) {
                    Image(systemName: "magnifyingglass")
                        .font(.system(size: snapshot.scaled(11), weight: .medium))
                        .foregroundStyle(DevTypeSwiftUIColors.textSecondary)
                        .accessibilityHidden(true)

                    TextField(loc.s("diagnostics.logs.filter"), text: $viewModel.filterQuery)
                        .textFieldStyle(.plain)
                        .devTypeFont(.caption)
                        .foregroundStyle(DevTypeSwiftUIColors.textPrimary)
                        .focused($focusedField, equals: .filter)
                        .accessibilityLabel(loc.s("diagnostics.logs.filter"))
                        .onChange(of: viewModel.filterQuery) { _, newValue in
                            viewModel.onFilterChanged?(newValue)
                        }

                    if !viewModel.filterQuery.isEmpty {
                        Button {
                            viewModel.filterQuery = ""
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .font(.system(size: snapshot.scaled(12)))
                                .foregroundStyle(DevTypeSwiftUIColors.textTertiary)
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(loc.s("action.close"))
                    }
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .background(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(DevTypeSwiftUIColors.editorWellBackgroundStrong)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .strokeBorder(DevTypeSwiftUIColors.hairline, lineWidth: snapshot.borderWidth)
                )

                ScrollView(.vertical) {
                    Text(viewModel.logPreviewText)
                        .devTypeFont(.tiny, family: .monospaced)
                        .foregroundStyle(DevTypeSwiftUIColors.textSecondary)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(8)
                        .accessibilityLabel(loc.s("diagnostics.logs.title"))
                }
                .frame(minHeight: 160, maxHeight: 320)
                .background(
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .fill(DevTypeSwiftUIColors.editorWellBackgroundStrong)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .strokeBorder(DevTypeSwiftUIColors.hairline, lineWidth: snapshot.borderWidth)
                )

                VStack(alignment: .leading, spacing: 8) {
                    DevTypeAdaptiveButtonGroup(horizontalSpacing: 10, verticalSpacing: 8) {
                        Button {
                            viewModel.onCopyLogs?()
                        } label: {
                            DevTypeCapsuleLabel(viewModel.copyButtonTitle, symbolName: "doc.on.doc")
                        }
                        .buttonStyle(DevTypeCapsuleButtonStyle(.primary, fillWidth: true))
                        .disabled(!viewModel.isCopyEnabled)
                        .accessibilityLabel(viewModel.copyButtonTitle)

                        Button {
                            viewModel.onExportLogs?()
                        } label: {
                            DevTypeCapsuleLabel(viewModel.exportButtonTitle, symbolName: "square.and.arrow.up")
                        }
                        .buttonStyle(DevTypeCapsuleButtonStyle(.secondary, fillWidth: true))
                        .disabled(!viewModel.isExportEnabled)
                        .accessibilityLabel(viewModel.exportButtonTitle)
                    }

                    DevTypeAdaptiveButtonGroup(horizontalSpacing: 10, verticalSpacing: 8) {
                        Button {
                            viewModel.onReportIssue?()
                        } label: {
                            DevTypeCapsuleLabel(
                                loc.s("diagnostics.reportIssue"),
                                symbolName: "ladybug"
                            )
                        }
                        .buttonStyle(DevTypeCapsuleButtonStyle(.secondary, fillWidth: true))
                        .accessibilityLabel(loc.s("diagnostics.reportIssue"))

                        Button {
                            viewModel.onRefreshLogs?()
                        } label: {
                            DevTypeCapsuleLabel(
                                loc.s("diagnostics.refresh"),
                                symbolName: "arrow.triangle.2.circlepath"
                            )
                        }
                        .buttonStyle(DevTypeCapsuleButtonStyle(.secondary, fillWidth: true))
                        .disabled(!viewModel.isRefreshEnabled)
                        .accessibilityLabel(loc.s("diagnostics.refresh"))
                    }
                }
            }
        }
    }
}
