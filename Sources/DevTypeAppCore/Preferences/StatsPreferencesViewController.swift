import AppKit
import ExpanderEngine

// MARK: - Statistics (§4.5)

/// Dedicated Statistics pane hosting `StatsViewController` without unrelated security,
/// sync, or backup controls.
final class StatsPreferencesViewController: PreferencesPaneViewController {
    private lazy var stats = StatsViewController(store: store)
    var onViewHierarchyDidChange: (() -> Void)? {
        didSet {
            if isViewLoaded {
                stats.onViewHierarchyDidChange = onViewHierarchyDidChange
            }
        }
    }

    override func build(into stack: NSStackView) {
        stats.onViewHierarchyDidChange = onViewHierarchyDidChange
        addChild(stats)
        let statsView = stats.view
        statsView.translatesAutoresizingMaskIntoConstraints = false
        stack.addArrangedSubview(statsView)
        pinWidth(of: [statsView], to: stack)
    }

    override func reload() {
        guard isViewLoaded else { return }
        stats.refresh()
    }

    override func didSelect() {
        guard isViewLoaded else { return }
        stats.refresh()
    }
}
