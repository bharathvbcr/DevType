import AppKit
import ExpanderEngine

// MARK: - Statistics (§4.5)

/// Dedicated Statistics pane hosting `StatsViewController` without unrelated security,
/// sync, or backup controls.
final class StatsPreferencesViewController: PreferencesPaneViewController {
    private lazy var stats = StatsViewController(store: store)

    override func build(into stack: NSStackView) {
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
