import AppKit
import SwiftUI

// MARK: - Preferences SwiftUI State

@MainActor
final class PreferencesViewModel: ObservableObject {
    @Published var selectedTab: PreferencesTab
    @Published var engineStatusText: String
    @Published var engineStatusTint: NSColor
    @Published var focusRequestToken: Int = 0

    /// Persistent AppKit host view embedded inside SwiftUI's detail column so tab switches can
    /// swap lazily-constructed `PreferencesPaneViewController` views synchronously.
    let paneContainerView: NSView = {
        let view = NSView()
        view.translatesAutoresizingMaskIntoConstraints = false
        return view
    }()

    let versionString: String
    var onSelectTab: ((PreferencesTab) -> Void)?

    init(
        selectedTab: PreferencesTab = .home,
        engineStatusText: String = LocalizationManager.shared.s("status.active"),
        engineStatusTint: NSColor = DevTypeTheme.statusGreen
    ) {
        self.selectedTab = selectedTab
        self.engineStatusText = engineStatusText
        self.engineStatusTint = engineStatusTint
        self.versionString = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "1.0.0"
    }

    func setActivePane(_ pane: NSView?) {
        for existing in paneContainerView.subviews where existing !== pane {
            existing.removeFromSuperview()
        }
        guard let pane else { return }
        if pane.superview !== paneContainerView {
            pane.translatesAutoresizingMaskIntoConstraints = false
            paneContainerView.addSubview(pane)
            NSLayoutConstraint.activate([
                pane.topAnchor.constraint(equalTo: paneContainerView.topAnchor),
                pane.leadingAnchor.constraint(equalTo: paneContainerView.leadingAnchor),
                pane.trailingAnchor.constraint(equalTo: paneContainerView.trailingAnchor),
                pane.bottomAnchor.constraint(equalTo: paneContainerView.bottomAnchor)
            ])
        }
    }

    func requestSidebarFocus() {
        focusRequestToken &+= 1
    }
}

// MARK: - SwiftUI Sidebar Navigation Row

/// SwiftUI replacement for AppKit `SidebarNavRow` inside Preferences' `NavigationSplitView`.
struct PreferencesSidebarNavRowView: View {
    @Environment(\.devTypeThemeSnapshot) private var snapshot
    @State private var isHovering = false

    let tab: PreferencesTab
    let shortcutIndex: Int
    let isSelected: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 10) {
                Image(systemName: tab.symbol)
                    .font(.system(size: snapshot.scaled(12), weight: .semibold))
                    .foregroundStyle(isSelected ? DevTypeSwiftUIColors.accentBright : DevTypeSwiftUIColors.textSecondary)
                    .frame(width: snapshot.scaled(18), alignment: .center)
                    .accessibilityHidden(true)

                Text(tab.title)
                    .devTypeFont(.callout, weight: isSelected ? .semibold : .medium)
                    .foregroundStyle(isSelected ? DevTypeSwiftUIColors.textPrimary : DevTypeSwiftUIColors.textSecondary)
                    .lineLimit(2)
                    .multilineTextAlignment(.leading)
                    .fixedSize(horizontal: false, vertical: true)

                Spacer(minLength: 0)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, max(6, snapshot.scaled(6)))
            .frame(maxWidth: .infinity, minHeight: snapshot.scaled(30), alignment: .leading)
            .background(backgroundView)
            .overlay(
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .strokeBorder(
                        isSelected ? DevTypeSwiftUIColors.accent.opacity(0.45) : .clear,
                        lineWidth: snapshot.borderWidth
                    )
            )
            .clipShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
            .contentShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
        }
        .buttonStyle(.plain)
        .keyboardShortcut(shortcutKeyEquivalent, modifiers: .command)
        .onHover { hovering in
            isHovering = hovering
        }
        .accessibilityLabel(tab.title)
        .accessibilityAddTraits(isSelected ? [.isSelected] : [])
    }

    @ViewBuilder
    private var backgroundView: some View {
        if isSelected {
            DevTypeSwiftUIColors.accent.opacity(isHovering ? 0.30 : 0.24)
        } else if isHovering {
            DevTypeSwiftUIColors.contrastOverlay(0.07)
        } else {
            Color.clear
        }
    }

    private var shortcutKeyEquivalent: KeyEquivalent {
        let digit = Character(String(shortcutIndex + 1))
        return KeyEquivalent(digit)
    }
}

// MARK: - Preferences Root View

/// SwiftUI `NavigationSplitView` shell for Preferences, hosting each lazily-constructed tab pane
/// without manual `KeyViewLoop` wiring.
struct PreferencesRootView: View {
    @ObservedObject var viewModel: PreferencesViewModel
    @Environment(\.devTypeThemeSnapshot) private var snapshot
    @Environment(\.devTypeLocalization) private var loc
    @FocusState private var focusedTab: PreferencesTab?

    var body: some View {
        NavigationSplitView {
            sidebarContent
                .navigationSplitViewColumnWidth(
                    min: max(185, snapshot.scaled(180)),
                    ideal: max(204, snapshot.scaled(196)),
                    max: max(260, snapshot.scaled(240))
                )
        } detail: {
            detailContent
        }
        .navigationSplitViewStyle(.balanced)
        .background(DevTypeSwiftUIColors.windowBackground)
        .onAppear {
            focusedTab = viewModel.selectedTab
        }
        .onChange(of: viewModel.focusRequestToken) { _, _ in
            focusedTab = viewModel.selectedTab
        }
        .onChange(of: viewModel.selectedTab) { _, newTab in
            if focusedTab != nil {
                focusedTab = newTab
            }
        }
    }

    private var sidebarContent: some View {
        VStack(alignment: .leading, spacing: 0) {
            DevTypeBrandHeader(
                title: "DevType",
                subtitle: "v\(viewModel.versionString)",
                logoSize: 32
            )
            .padding(.top, 20)
            .padding(.horizontal, 16)
            .padding(.bottom, 16)

            ScrollView {
                VStack(alignment: .leading, spacing: 3) {
                    ForEach(Array(PreferencesTab.visibleCases.enumerated()), id: \.element.rawValue) { index, tab in
                        PreferencesSidebarNavRowView(
                            tab: tab,
                            shortcutIndex: index,
                            isSelected: viewModel.selectedTab == tab,
                            action: {
                                viewModel.onSelectTab?(tab)
                                focusedTab = tab
                            }
                        )
                        .focused($focusedTab, equals: tab)
                    }
                }
                .padding(.horizontal, 10)
            }
            .accessibilityLabel(loc.s("ax.preferences.tabs"))

            Spacer(minLength: 10)

            Divider()
                .overlay(DevTypeSwiftUIColors.hairline)
                .padding(.horizontal, 14)
                .padding(.bottom, 10)

            VStack(alignment: .leading, spacing: 6) {
                Text(loc.s("prefs.advanced.engine"))
                    .devTypeFont(.tiny, weight: .semibold)
                    .foregroundStyle(DevTypeSwiftUIColors.textTertiary)
                    .fixedSize(horizontal: false, vertical: true)

                DevTypePillBadge(
                    text: viewModel.engineStatusText,
                    tint: DevTypeSwiftUIColors.color(viewModel.engineStatusTint),
                    showsDot: true
                )
            }
            .padding(.horizontal, 14)
            .padding(.bottom, 16)
        }
        .frame(maxHeight: .infinity, alignment: .topLeading)
        .background(DevTypeSwiftUIColors.cardBackground)
    }

    private var detailContent: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .center, spacing: 11) {
                DevTypeIconBadge(
                    symbolName: viewModel.selectedTab.symbol,
                    tint: DevTypeSwiftUIColors.accent,
                    size: 34,
                    pointSize: 15
                )

                VStack(alignment: .leading, spacing: 2) {
                    Text(viewModel.selectedTab.title)
                        .devTypeFont(.largeTitle, weight: .bold)
                        .foregroundStyle(DevTypeSwiftUIColors.textPrimary)
                        .fixedSize(horizontal: false, vertical: true)

                    Text(viewModel.selectedTab.subtitle)
                        .devTypeFont(.caption)
                        .foregroundStyle(DevTypeSwiftUIColors.textTertiary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .padding(.top, 24)
            .padding(.horizontal, 24)
            .padding(.bottom, 16)

            AppKitPaneRepresentable(hostedView: viewModel.paneContainerView)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(DevTypeSwiftUIColors.windowBackground)
        .animation(
            snapshot.reduceMotion ? nil : .easeInOut(duration: 0.18),
            value: viewModel.selectedTab
        )
    }
}

// MARK: - Relocation Progress Sheet SwiftUI View

@MainActor
final class RelocationProgressViewModel: ObservableObject {
    @Published var title: String
    @Published var status: String
    @Published var cancelTitle: String
    @Published var isCancelling = false

    let onCancel: () -> Void

    init(
        title: String,
        status: String,
        cancelTitle: String,
        onCancel: @escaping () -> Void
    ) {
        self.title = title
        self.status = status
        self.cancelTitle = cancelTitle
        self.onCancel = onCancel
    }

    func cancel() {
        guard !isCancelling else { return }
        isCancelling = true
        onCancel()
    }
}

struct RelocationProgressSheetView: View {
    @ObservedObject var viewModel: RelocationProgressViewModel
    @Environment(\.devTypeThemeSnapshot) private var snapshot
    @FocusState private var isCancelFocused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .top, spacing: 12) {
                if snapshot.reduceMotion {
                    Image(systemName: "hourglass")
                        .font(.system(size: snapshot.scaled(16), weight: .medium))
                        .foregroundStyle(DevTypeSwiftUIColors.textSecondary)
                        .accessibilityHidden(true)
                } else {
                    ProgressView()
                        .controlSize(.regular)
                        .accessibilityHidden(true)
                }

                VStack(alignment: .leading, spacing: 6) {
                    Text(viewModel.title)
                        .devTypeFont(.body, weight: .semibold)
                        .foregroundStyle(DevTypeSwiftUIColors.textPrimary)
                        .fixedSize(horizontal: false, vertical: true)

                    Text(viewModel.status)
                        .devTypeFont(.caption2)
                        .foregroundStyle(DevTypeSwiftUIColors.textSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            HStack {
                Spacer()
                Button(action: { viewModel.cancel() }) {
                    DevTypeCapsuleLabel(viewModel.cancelTitle)
                }
                .buttonStyle(DevTypeCapsuleButtonStyle(.secondary))
                .disabled(viewModel.isCancelling)
                .keyboardShortcut(.cancelAction)
                .focused($isCancelFocused)
                .accessibilityLabel(viewModel.cancelTitle)
            }
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 18)
        .frame(minWidth: max(380, snapshot.scaled(360)), alignment: .leading)
        .background(DevTypeSwiftUIColors.windowBackground)
        .onAppear {
            isCancelFocused = true
        }
    }
}
