import AppKit
import ExpanderEngine

enum StatsTimePeriod: Int, CaseIterable, Hashable {
    case all = 0
    case today = 1
    case sevenDays = 2
    case thirtyDays = 3

    var usagePeriod: UsageStatsStore.Period {
        switch self {
        case .all: return .all
        case .today: return .today
        case .sevenDays: return .sevenDays
        case .thirtyDays: return .thirtyDays
        }
    }
}

/// Pure projection consumed by the Statistics view. Period metrics, lists, and the sparkline come
/// from one immutable period snapshot; the unused insight comes from an immutable lifetime
/// snapshot so changing the visible period cannot redefine "unused."
struct StatsPresentationSnapshot {
    struct SnippetUsage: Equatable {
        let snippet: SnippetModel
        let usageCount: Int
        let lastUsedAt: Date?
    }

    let generatedAt: Date
    let totalUses: Int
    let charactersProduced: Int
    let keystrokesSaved: Int
    let unusedCount: Int
    let mostValuableSnippet: SnippetModel?
    let mostValuableKeystrokesSaved: Int
    let top: [SnippetUsage]
    let recent: [SnippetUsage]
    let sparklineCounts: [Int]
    /// Exact lifetime usage whose timestamps were intentionally evicted from the bounded sidecar.
    /// Cards remain exact; only the timeline is partial when this is non-zero.
    let unbucketedUsageCount: Int

    static func make(
        snippets: [SnippetModel],
        usage: UsageStatsStore.PeriodSnapshot,
        lifetimeUsage: UsageStatsStore.PeriodSnapshot,
        listLimit: Int = 8
    ) -> StatsPresentationSnapshot {
        var snippetsByID: [UUID: SnippetModel] = [:]
        var orderedSnippets: [SnippetModel] = []
        for snippet in snippets where snippetsByID[snippet.id] == nil {
            snippetsByID[snippet.id] = snippet
            orderedSnippets.append(snippet)
        }

        var totalUses = 0
        var charactersProduced = 0
        var keystrokesSaved = 0
        var unusedCount = 0
        var mostValuableSnippet: SnippetModel?
        var mostValuableKeystrokesSaved = 0

        for snippet in orderedSnippets {
            let lifetimeCount = max(snippet.usageCount, lifetimeUsage.usageCount(for: snippet.id))
            if lifetimeCount == 0 { unusedCount += 1 }
            let count = usage.usageCount(for: snippet.id)
            guard count > 0 else { continue }
            totalUses = Saturating.adding(totalUses, count)

            let producedPerUse = snippet.isImageSnippet ? 0 : snippet.replacementText.count
            let savedPerUse = max(0, producedPerUse - snippet.triggerKeyword.count)
            charactersProduced = Saturating.adding(
                charactersProduced,
                Saturating.multiplying(count, producedPerUse)
            )
            let saved = Saturating.multiplying(count, savedPerUse)
            keystrokesSaved = Saturating.adding(keystrokesSaved, saved)
            if saved > mostValuableKeystrokesSaved {
                mostValuableSnippet = snippet
                mostValuableKeystrokesSaved = saved
            }
        }

        let safeLimit = max(0, listLimit)
        let top = usage.topSnippetIDs(limit: safeLimit).compactMap { id -> SnippetUsage? in
            guard let snippet = snippetsByID[id], let stat = usage.entries[id] else { return nil }
            return SnippetUsage(
                snippet: snippet,
                usageCount: stat.usageCount,
                lastUsedAt: stat.lastUsedAt
            )
        }
        let recent = usage.recentSnippetIDs(limit: safeLimit).compactMap { id -> SnippetUsage? in
            guard let snippet = snippetsByID[id], let stat = usage.entries[id] else { return nil }
            return SnippetUsage(
                snippet: snippet,
                usageCount: stat.usageCount,
                lastUsedAt: stat.lastUsedAt
            )
        }

        return StatsPresentationSnapshot(
            generatedAt: usage.generatedAt,
            totalUses: totalUses,
            charactersProduced: charactersProduced,
            keystrokesSaved: keystrokesSaved,
            unusedCount: unusedCount,
            mostValuableSnippet: mostValuableSnippet,
            mostValuableKeystrokesSaved: mostValuableKeystrokesSaved,
            top: top,
            recent: recent,
            sparklineCounts: usage.timeline.map(\.usageCount),
            unbucketedUsageCount: max(0, usage.unbucketedUsageCount)
        )
    }

}

/// Locale-explicit formatting for every value projected by the Statistics screen. The formatter
/// resolves the effective app language on each call so changing the in-app language takes effect
/// without relying on, or mutating, the process locale.
struct StatsLocalizedFormatter {
    static let maximumAccessibilitySummaryLength = 160

    let localization: LocalizationManager

    private var languageCode: String { localization.effectiveLanguageCode() }

    private func cached<F: Formatter>(_ kind: String, make: (Locale) -> F) -> F {
        let code = languageCode
        return LocalizedFormatterCache.shared.formatter(kind: "stats." + kind, languageCode: code) {
            make(Locale(identifier: code))
        }
    }

    func number(_ value: Int) -> String {
        let formatter = cached("number") { locale -> NumberFormatter in
            let formatter = NumberFormatter()
            formatter.locale = locale
            formatter.numberStyle = .decimal
            return formatter
        }
        return formatter.string(from: NSNumber(value: value)) ?? String(value)
    }

    func relativeDate(_ date: Date, relativeTo referenceDate: Date) -> String {
        let formatter = cached("relative") { locale -> RelativeDateTimeFormatter in
            let formatter = RelativeDateTimeFormatter()
            formatter.locale = locale
            formatter.unitsStyle = .abbreviated
            return formatter
        }
        return formatter.localizedString(for: date, relativeTo: referenceDate)
    }

    func duration(minutes: Double) -> String {
        let safeMinutes = minutes.isFinite ? max(0, minutes) : 0
        let seconds = safeMinutes * 60
        let hours = seconds >= 3_600
        let formatter = cached(hours ? "duration.hm" : "duration.ms") { locale -> DateComponentsFormatter in
            let formatter = DateComponentsFormatter()
            formatter.unitsStyle = .abbreviated
            formatter.allowedUnits = hours ? [.hour, .minute] : [.minute, .second]
            formatter.maximumUnitCount = 2
            var calendar = Calendar(identifier: .gregorian)
            calendar.locale = locale
            formatter.calendar = calendar
            return formatter
        }
        return formatter.string(from: seconds) ?? number(0)
    }

    func sparklineAccessibilitySummary(
        points: [Int],
        unbucketedUsageCount: Int = 0
    ) -> String {
        let base: String
        if points.isEmpty {
            base = localization.s("stats.chart.accessibility.empty")
        } else {
            var total = 0
            var peak = 0
            for point in points {
                let safePoint = max(0, point)
                peak = max(peak, safePoint)
                let (next, overflow) = total.addingReportingOverflow(safePoint)
                total = overflow ? Int.max : next
            }
            if total > 0 {
                base = localization.s(
                    "stats.chart.accessibility.summary",
                    number(points.count),
                    number(total),
                    number(peak)
                )
            } else {
                base = localization.s("stats.chart.accessibility.empty")
            }
        }

        let omitted = max(0, unbucketedUsageCount)
        guard omitted > 0 else { return bounded(base) }
        return bounded(
            base + " " + localization.s(
                "stats.chart.accessibility.partial",
                number(omitted)
            )
        )
    }

    private func bounded(_ value: String) -> String {
        guard value.count > Self.maximumAccessibilitySummaryLength else { return value }
        return String(value.prefix(Self.maximumAccessibilitySummaryLength - 1)) + "…"
    }
}

/// §2: Actionable Insights & Statistics Dashboard.
///
/// Features time-period filtering (All Time, Today, 7D, 30D),
/// visual activity sparkline/bar, actionable insight cards (unused-snippet cleanup,
/// trigger conflict resolver, most valuable snippet), and auto-refresh.
final class StatsViewController: NSViewController, ThemeReactive {
    private static let charactersPerMinute = 200.0
    private static let headerWrapScaleThreshold: CGFloat = 1.15

    private let store: SnippetStore
    private let loc: LocalizationManager
    private let formatter: StatsLocalizedFormatter

    private var selectedPeriod: StatsTimePeriod = .all
    private var refreshTimer: Timer?
    /// `UsageStatsStore.revision` as of the last `refresh()`. The poll skips recomputing when
    /// it has not moved.
    private var lastRefreshedUsageRevision: UInt64?
    /// Invoked after dynamic insight cards are rebuilt so a hosting `WindowFocusManager` can
    /// coalesce a key-view loop rebuild.
    var onViewHierarchyDidChange: (() -> Void)?

    private let periodControl = DevTypeTheme.makeSegmentedControl()
    private var topHeaderRow: NSStackView?
    private var metricGrid: AdaptiveMetricGridView?
    private var expansionsCard: AccessibleMetricCardView?
    private var charactersCard: AccessibleMetricCardView?
    private var keystrokesCard: AccessibleMetricCardView?
    private var timeCard: AccessibleMetricCardView?

    var topHeaderRowForTesting: NSStackView? { topHeaderRow }
    var metricGridForTesting: AdaptiveMetricGridView? { metricGrid }
    var metricCardsForTesting: [AccessibleMetricCardView] {
        [expansionsCard, charactersCard, keystrokesCard, timeCard].compactMap { $0 }
    }

    private let chartTitleLabel = DevTypeTheme.makeLabel(
        "",
        style: .micro, weight: .semibold,
        color: DevTypeTheme.textSecondary
    )
    private let sparklineView: StatsSparklineView
    private let insightsStack = NSStackView()
    private let topStack = NSStackView()
    private let recentStack = NSStackView()
    private let emptyLabel = DevTypeTheme.makeLabel(
        "",
        style: .caption,
        color: DevTypeTheme.textTertiary,
        wrapping: true
    )

    init(
        store: SnippetStore = .shared,
        localization: LocalizationManager = .shared
    ) {
        self.store = store
        self.loc = localization
        self.formatter = StatsLocalizedFormatter(localization: localization)
        self.sparklineView = StatsSparklineView(localization: localization)
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    deinit {
        refreshTimer?.invalidate()
    }

    override func loadView() {
        let root = NSView()
        root.translatesAutoresizingMaskIntoConstraints = false

        let title = DevTypeTheme.makeLabel(
            loc.s("stats.title"),
            style: .headline, weight: .bold,
            color: DevTypeTheme.textPrimary
        )
        title.translatesAutoresizingMaskIntoConstraints = false

        let subtitle = DevTypeTheme.makeLabel(
            loc.s("stats.subtitle"),
            style: .caption,
            color: DevTypeTheme.textSecondary,
            wrapping: true
        )
        subtitle.translatesAutoresizingMaskIntoConstraints = false
        subtitle.maximumNumberOfLines = 0
        subtitle.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        // Time Period Selector
        periodControl.segmentCount = 4
        periodControl.trackingMode = .selectOne
        periodControl.selectedSegment = 0
        updatePeriodControlLocalization()
        periodControl.target = self
        periodControl.action = #selector(periodChanged)
        periodControl.translatesAutoresizingMaskIntoConstraints = false
        periodControl.controlSize = .small

        let refresh = CapsuleButton(
            title: loc.s("stats.refresh"),
            symbol: "arrow.triangle.2.circlepath",
            style: .secondary,
            target: self,
            action: #selector(refreshTapped)
        )

        let headerControlsRow = NSStackView(views: [periodControl, refresh])
        headerControlsRow.orientation = .horizontal
        headerControlsRow.alignment = .centerY
        headerControlsRow.spacing = 10
        headerControlsRow.translatesAutoresizingMaskIntoConstraints = false

        let topHeaderRow = NSStackView(views: [title, headerControlsRow])
        topHeaderRow.orientation = .horizontal
        topHeaderRow.alignment = .centerY
        topHeaderRow.spacing = 10
        topHeaderRow.translatesAutoresizingMaskIntoConstraints = false
        self.topHeaderRow = topHeaderRow

        let expansionsCard = AccessibleMetricCardView(
            caption: loc.s("stats.totalExpansions"),
            symbol: "bolt.fill"
        )
        let charactersCard = AccessibleMetricCardView(
            caption: loc.s("stats.charactersSaved"),
            symbol: "text.insert"
        )
        let keystrokesCard = AccessibleMetricCardView(
            caption: loc.s("stats.keystrokesSaved"),
            symbol: "keyboard"
        )
        let timeCard = AccessibleMetricCardView(
            caption: loc.s("stats.timeSaved"),
            symbol: "clock.arrow.circlepath"
        )
        self.expansionsCard = expansionsCard
        self.charactersCard = charactersCard
        self.keystrokesCard = keystrokesCard
        self.timeCard = timeCard

        let metrics = AdaptiveMetricGridView(
            cards: [expansionsCard, charactersCard, keystrokesCard, timeCard]
        )
        self.metricGrid = metrics

        // Sparkline View
        chartTitleLabel.translatesAutoresizingMaskIntoConstraints = false
        chartTitleLabel.stringValue = loc.s("stats.chart.title")
        sparklineView.translatesAutoresizingMaskIntoConstraints = false

        // Actionable Insights Stack
        insightsStack.orientation = .vertical
        insightsStack.alignment = .leading
        insightsStack.spacing = 8
        insightsStack.translatesAutoresizingMaskIntoConstraints = false

        configureListStack(topStack)
        configureListStack(recentStack)

        let topSection = makeListSection(loc.s("stats.top"), stack: topStack)
        let recentSection = makeListSection(loc.s("stats.recent"), stack: recentStack)
        let lists = NSStackView(views: [topSection, recentSection])
        lists.orientation = .horizontal
        lists.distribution = .fillEqually
        lists.alignment = .top
        lists.spacing = 12
        lists.translatesAutoresizingMaskIntoConstraints = false

        emptyLabel.translatesAutoresizingMaskIntoConstraints = false
        emptyLabel.isHidden = true

        root.addSubview(topHeaderRow)
        root.addSubview(subtitle)
        root.addSubview(metrics)
        root.addSubview(chartTitleLabel)
        root.addSubview(sparklineView)
        root.addSubview(insightsStack)
        root.addSubview(lists)
        root.addSubview(emptyLabel)

        NSLayoutConstraint.activate([
            topHeaderRow.topAnchor.constraint(equalTo: root.topAnchor),
            topHeaderRow.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            topHeaderRow.trailingAnchor.constraint(equalTo: root.trailingAnchor),

            subtitle.topAnchor.constraint(equalTo: topHeaderRow.bottomAnchor, constant: 2),
            subtitle.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            subtitle.trailingAnchor.constraint(lessThanOrEqualTo: root.trailingAnchor),

            metrics.topAnchor.constraint(equalTo: subtitle.bottomAnchor, constant: 12),
            metrics.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            metrics.trailingAnchor.constraint(equalTo: root.trailingAnchor),

            chartTitleLabel.topAnchor.constraint(equalTo: metrics.bottomAnchor, constant: 10),
            chartTitleLabel.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            chartTitleLabel.trailingAnchor.constraint(lessThanOrEqualTo: root.trailingAnchor),

            sparklineView.topAnchor.constraint(equalTo: chartTitleLabel.bottomAnchor, constant: 4),
            sparklineView.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            sparklineView.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            sparklineView.heightAnchor.constraint(equalToConstant: 44),

            insightsStack.topAnchor.constraint(equalTo: sparklineView.bottomAnchor, constant: 10),
            insightsStack.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            insightsStack.trailingAnchor.constraint(equalTo: root.trailingAnchor),

            emptyLabel.topAnchor.constraint(equalTo: insightsStack.bottomAnchor, constant: 10),
            emptyLabel.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            emptyLabel.trailingAnchor.constraint(equalTo: root.trailingAnchor),

            lists.topAnchor.constraint(equalTo: emptyLabel.bottomAnchor, constant: 8),
            lists.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            lists.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            lists.bottomAnchor.constraint(equalTo: root.bottomAnchor)
        ])

        view = root
        ThemeEngine.shared.register(self)
    }

    func applyTheme(_ snapshot: ThemeSnapshot) {
        let shouldWrapHeader = snapshot.textScale >= Self.headerWrapScaleThreshold
        topHeaderRow?.orientation = shouldWrapHeader ? .vertical : .horizontal
        topHeaderRow?.alignment = shouldWrapHeader ? .leading : .centerY
        topHeaderRow?.spacing = shouldWrapHeader ? 6 : 10
        view.needsLayout = true
    }

    override func viewWillAppear() {
        super.viewWillAppear()
        refresh()
        refreshTimer?.invalidate()
        // The poll recomputes a full period snapshot every five seconds whether or not anything
        // was recorded. `UsageStatsStore.revision` answers "did anything change" for free, so a
        // pane left open on a quiet machine now costs a counter comparison per tick.
        refreshTimer = Timer.scheduledTimer(withTimeInterval: 5.0, repeats: true) { [weak self] _ in
            guard let self else { return }
            // Preferences switches tabs by hiding panes, which does not trigger
            // `viewWillDisappear`; skip the refresh while hidden. Re-selecting the tab refreshes.
            guard !self.view.isHiddenOrHasHiddenAncestor else { return }
            let revision = UsageStatsStore.shared.revision
            guard revision != self.lastRefreshedUsageRevision else { return }
            self.refresh()
        }
    }

    override func viewWillDisappear() {
        super.viewWillDisappear()
        refreshTimer?.invalidate()
        refreshTimer = nil
    }

    @objc private func periodChanged() {
        selectedPeriod = StatsTimePeriod(rawValue: periodControl.selectedSegment) ?? .all
        updatePeriodControlAccessibilityValue()
        refresh()
    }

    @objc private func refreshTapped() {
        refresh()
    }

    // MARK: Data & Calculations

    func refresh() {
        // Recorded before the work, so a change landing mid-refresh is picked up by the next
        // tick rather than being swallowed.
        lastRefreshedUsageRevision = UsageStatsStore.shared.revision
        updatePeriodControlLocalization()
        let groups = store.loadGroups()
        let snippets = groups.flatMap(\.snippets)
        let snippetIDs = Set(snippets.map(\.id))
        let now = Date()
        let usage = store.usageStatsStore.snapshot(
            period: selectedPeriod.usagePeriod,
            snippetIDs: snippetIDs,
            now: now,
            calendar: .current
        )
        let lifetimeUsage = selectedPeriod == .all ? usage : store.usageStatsStore.snapshot(
            period: .all,
            snippetIDs: snippetIDs,
            now: now,
            calendar: .current
        )
        let presentation = StatsPresentationSnapshot.make(
            snippets: snippets,
            usage: usage,
            lifetimeUsage: lifetimeUsage
        )

        expansionsCard?.setValue(formatter.number(presentation.totalUses))
        charactersCard?.setValue(formatter.number(presentation.charactersProduced))
        keystrokesCard?.setValue(formatter.number(presentation.keystrokesSaved))
        timeCard?.setValue(
            formatter.duration(
                minutes: Double(presentation.keystrokesSaved) / Self.charactersPerMinute
            )
        )

        let timelineIsPartial = presentation.unbucketedUsageCount > 0
        chartTitleLabel.stringValue = loc.s(
            timelineIsPartial ? "stats.chart.title.partial" : "stats.chart.title"
        )
        sparklineView.setPoints(
            presentation.sparklineCounts,
            unbucketedUsageCount: presentation.unbucketedUsageCount
        )

        // Populate Actionable Insights
        populateInsights(
            unusedCount: presentation.unusedCount,
            mostValuable: presentation.mostValuableSnippet,
            maxSaved: presentation.mostValuableKeystrokesSaved
        )

        fill(
            topStack,
            with: presentation.top,
            showsRelativeDate: false,
            relativeTo: presentation.generatedAt
        )
        fill(
            recentStack,
            with: presentation.recent,
            showsRelativeDate: true,
            relativeTo: presentation.generatedAt
        )

        let hasData = presentation.totalUses > 0
        emptyLabel.stringValue = hasData ? "" : loc.s("stats.empty")
        emptyLabel.isHidden = hasData
    }

    private func populateInsights(unusedCount: Int, mostValuable: SnippetModel?, maxSaved: Int) {
        insightsStack.arrangedSubviews.forEach { $0.removeFromSuperview() }

        let conflicts = TriggerConflictsCache.shared.conflicts(in: store)
        if !conflicts.isEmpty {
            let conflictCard = makeInsightCard(
                title: loc.s("stats.insight.conflicts.title"),
                desc: loc.s("stats.insight.conflicts.desc", conflicts.count),
                actionTitle: loc.s("stats.insight.conflicts.action"),
                tint: DevTypeTheme.statusOrange,
                action: #selector(resolveConflictsTapped)
            )
            insightsStack.addArrangedSubview(conflictCard)
            conflictCard.widthAnchor.constraint(equalTo: insightsStack.widthAnchor).isActive = true
        }

        if let mostValuable {
            let timeSavedStr = formatter.duration(
                minutes: Double(maxSaved) / Self.charactersPerMinute
            )
            let valCard = makeInsightCard(
                title: loc.s("stats.insight.valuable.title"),
                desc: loc.s("stats.insight.valuable.desc", mostValuable.triggerKeyword, timeSavedStr),
                actionTitle: nil,
                tint: DevTypeTheme.statusGreen,
                action: nil
            )
            insightsStack.addArrangedSubview(valCard)
            valCard.widthAnchor.constraint(equalTo: insightsStack.widthAnchor).isActive = true
        }

        if unusedCount > 2 {
            let unusedCard = makeInsightCard(
                title: loc.s("stats.insight.unused.title"),
                desc: loc.s("stats.insight.unused.desc", unusedCount),
                actionTitle: loc.s("stats.insight.unused.action"),
                tint: DevTypeTheme.accent,
                action: #selector(reviewUnusedTapped)
            )
            insightsStack.addArrangedSubview(unusedCard)
            unusedCard.widthAnchor.constraint(equalTo: insightsStack.widthAnchor).isActive = true
        }
        onViewHierarchyDidChange?()
    }

    private func makeInsightCard(title: String, desc: String, actionTitle: String?, tint: NSColor, action: Selector?) -> NSView {
        let card = GlassCardView(tint: tint.withAlphaComponent(0.06))
        card.translatesAutoresizingMaskIntoConstraints = false
        let content = card.contentView

        let titleLabel = DevTypeTheme.makeLabel(
            title,
            style: .caption,
            weight: .bold,
            color: DevTypeTheme.textPrimary,
            wrapping: true
        )
        titleLabel.maximumNumberOfLines = 0
        titleLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        let descLabel = DevTypeTheme.makeLabel(
            desc,
            style: .caption2,
            color: DevTypeTheme.textSecondary,
            wrapping: true
        )
        descLabel.maximumNumberOfLines = 0
        descLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        let textStack = NSStackView(views: [titleLabel, descLabel])
        textStack.orientation = .vertical
        textStack.alignment = .leading
        textStack.spacing = 2
        textStack.translatesAutoresizingMaskIntoConstraints = false
        textStack.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        content.addSubview(textStack)
        var trailingAnchorRef = content.trailingAnchor

        if let actionTitle, let action {
            let btn = CapsuleButton(title: actionTitle, style: .secondary, target: self, action: action)
            btn.controlSize = .small
            btn.translatesAutoresizingMaskIntoConstraints = false
            btn.setContentHuggingPriority(.required, for: .horizontal)
            btn.setContentCompressionResistancePriority(.required, for: .horizontal)
            content.addSubview(btn)

            NSLayoutConstraint.activate([
                btn.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -10),
                btn.centerYAnchor.constraint(equalTo: content.centerYAnchor)
            ])
            trailingAnchorRef = btn.leadingAnchor
        }

        NSLayoutConstraint.activate([
            textStack.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 10),
            textStack.topAnchor.constraint(equalTo: content.topAnchor, constant: 6),
            textStack.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -6),
            textStack.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchorRef, constant: -8),
            titleLabel.widthAnchor.constraint(lessThanOrEqualTo: textStack.widthAnchor),
            descLabel.widthAnchor.constraint(lessThanOrEqualTo: textStack.widthAnchor)
        ])

        return card
    }

    @objc private func resolveConflictsTapped() {
        SnippetConflictResolverSheet.present(from: view.window, store: store) { [weak self] in
            self?.refresh()
        }
    }

    @objc private func reviewUnusedTapped() {
        (NSApp.delegate as? AppDelegate)?.openSnippetManager(filteringBy: .unused)
    }

    private func fill(
        _ stack: NSStackView,
        with snippets: [StatsPresentationSnapshot.SnippetUsage],
        showsRelativeDate: Bool,
        relativeTo referenceDate: Date
    ) {
        for subview in stack.arrangedSubviews {
            stack.removeArrangedSubview(subview)
            subview.removeFromSuperview()
        }
        for snippet in snippets {
            stack.addArrangedSubview(makeSnippetRow(
                snippet,
                showsRelativeDate: showsRelativeDate,
                relativeTo: referenceDate
            ))
        }
    }

    private func makeSnippetRow(
        _ item: StatsPresentationSnapshot.SnippetUsage,
        showsRelativeDate: Bool,
        relativeTo referenceDate: Date
    ) -> NSView {
        let snippet = item.snippet
        let row = NSView()
        row.translatesAutoresizingMaskIntoConstraints = false

        let trigger = DevTypeTheme.makeLabel(
            snippet.triggerKeyword.isEmpty ? snippet.displayTitle : snippet.triggerKeyword,
            style: .caption2, weight: .semibold, family: .monospaced,
            color: DevTypeTheme.accentBright
        )
        trigger.translatesAutoresizingMaskIntoConstraints = false
        trigger.lineBreakMode = .byTruncatingTail

        let detail: String
        if showsRelativeDate {
            if let date = item.lastUsedAt {
                detail = formatter.relativeDate(date, relativeTo: referenceDate)
            } else {
                detail = loc.s("stats.never")
            }
        } else {
            detail = loc.p("stats.uses", count: item.usageCount, item.usageCount)
        }
        let detailLabel = DevTypeTheme.makeLabel(
            detail,
            style: .micro, weight: .medium,
            color: DevTypeTheme.textTertiary
        )
        detailLabel.translatesAutoresizingMaskIntoConstraints = false

        row.addSubview(trigger)
        row.addSubview(detailLabel)
        NSLayoutConstraint.activate([
            trigger.leadingAnchor.constraint(equalTo: row.leadingAnchor),
            trigger.topAnchor.constraint(equalTo: row.topAnchor, constant: 2),
            trigger.bottomAnchor.constraint(equalTo: row.bottomAnchor, constant: -2),
            trigger.trailingAnchor.constraint(lessThanOrEqualTo: detailLabel.leadingAnchor, constant: -8),
            detailLabel.trailingAnchor.constraint(equalTo: row.trailingAnchor),
            detailLabel.centerYAnchor.constraint(equalTo: trigger.centerYAnchor)
        ])
        row.dtApplyAccessibility(
            role: NSAccessibility.Role.staticText,
            label: "\(snippet.displayTitle), \(detail)"
        )
        trigger.dtSetAccessibilityElement(false)
        detailLabel.dtSetAccessibilityElement(false)
        return row
    }

    private func configureListStack(_ stack: NSStackView) {
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 3
        stack.translatesAutoresizingMaskIntoConstraints = false
    }

    private func makeListSection(_ title: String, stack: NSStackView) -> NSView {
        let card = GlassCardView(tint: DevTypeTheme.accent.withAlphaComponent(0.04))
        card.translatesAutoresizingMaskIntoConstraints = false
        let content = card.contentView

        let header = DevTypeTheme.makeLabel(
            title,
            style: .caption2, weight: .bold,
            color: DevTypeTheme.textSecondary
        )
        header.translatesAutoresizingMaskIntoConstraints = false

        content.addSubview(header)
        content.addSubview(stack)
        NSLayoutConstraint.activate([
            header.topAnchor.constraint(equalTo: content.topAnchor, constant: 12),
            header.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 12),
            stack.topAnchor.constraint(equalTo: header.bottomAnchor, constant: 8),
            stack.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 12),
            stack.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -12),
            card.bottomAnchor.constraint(equalTo: stack.bottomAnchor, constant: 12),
            card.heightAnchor.constraint(greaterThanOrEqualToConstant: 90)
        ])
        return card
    }

    private func updatePeriodControlLocalization() {
        periodControl.setLabel(loc.s("stats.period.all"), forSegment: StatsTimePeriod.all.rawValue)
        periodControl.setLabel(
            loc.s("stats.period.today"),
            forSegment: StatsTimePeriod.today.rawValue
        )
        periodControl.setLabel(
            loc.s("stats.period.sevenDays"),
            forSegment: StatsTimePeriod.sevenDays.rawValue
        )
        periodControl.setLabel(
            loc.s("stats.period.thirtyDays"),
            forSegment: StatsTimePeriod.thirtyDays.rawValue
        )
        periodControl.setAccessibilityLabel(loc.s("stats.period.accessibility.label"))
        updatePeriodControlAccessibilityValue()
    }

    private func updatePeriodControlAccessibilityValue() {
        let selectedLabel = periodControl.label(forSegment: selectedPeriod.rawValue)
        periodControl.setAccessibilityValue(selectedLabel)
    }
}

/// Custom lightweight activity sparkline visualizer.
final class StatsSparklineView: NSView, ThemeReactive {
    private var points: [Int] = []
    private var unbucketedUsageCount = 0
    private let formatter: StatsLocalizedFormatter
    private var lastSnapshot: ThemeSnapshot

    init(localization: LocalizationManager = .shared) {
        self.formatter = StatsLocalizedFormatter(localization: localization)
        self.lastSnapshot = ThemeEngine.shared.snapshot
        super.init(frame: .zero)
        dtSetAccessibilityElement(true)
        setAccessibilityRole(.image)
        updateAccessibility()
        ThemeEngine.shared.register(self, applyImmediately: false)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    var strokeAlpha: CGFloat {
        lastSnapshot.increaseContrast ? 1.0 : 0.6
    }

    var strokeLineWidth: CGFloat {
        lastSnapshot.increaseContrast ? 2.5 : 2.0
    }

    var showsPointMarkers: Bool {
        lastSnapshot.differentiateWithoutColor
    }

    func applyTheme(_ snapshot: ThemeSnapshot) {
        lastSnapshot = snapshot
        needsDisplay = true
    }

    func setPoints(_ points: [Int], unbucketedUsageCount: Int = 0) {
        self.points = points.map { max(0, $0) }
        self.unbucketedUsageCount = max(0, unbucketedUsageCount)
        updateAccessibility()
        needsDisplay = true
    }

    private func updateAccessibility() {
        setAccessibilityLabel(formatter.localization.s("stats.chart.accessibility.label"))
        setAccessibilityValue(formatter.sparklineAccessibilitySummary(
            points: points,
            unbucketedUsageCount: unbucketedUsageCount
        ))
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        guard points.count > 1 else { return }

        let maxVal = CGFloat(points.max() ?? 1)
        guard maxVal > 0 else { return }

        let path = NSBezierPath()
        let horizontalPadding: CGFloat = showsPointMarkers ? 4 : 0
        let drawableWidth = max(0, bounds.width - (horizontalPadding * 2))
        let stepX = drawableWidth / CGFloat(points.count - 1)
        let padding: CGFloat = 8
        var plottedPoints: [NSPoint] = []
        plottedPoints.reserveCapacity(points.count)

        for (i, p) in points.enumerated() {
            let x = horizontalPadding + CGFloat(i) * stepX
            let normalized = CGFloat(p) / maxVal
            let y = padding + normalized * (bounds.height - (padding * 2))
            let point = NSPoint(x: x, y: y)
            plottedPoints.append(point)
            if i == 0 {
                path.move(to: point)
            } else {
                path.line(to: point)
            }
        }

        DevTypeTheme.accent.withAlphaComponent(strokeAlpha).setStroke()
        path.lineWidth = strokeLineWidth
        path.stroke()

        if showsPointMarkers {
            let markerRadius: CGFloat = lastSnapshot.increaseContrast ? 3.0 : 2.5
            DevTypeTheme.accentBright.setFill()
            for point in plottedPoints {
                let markerRect = NSRect(
                    x: point.x - markerRadius,
                    y: point.y - markerRadius,
                    width: markerRadius * 2,
                    height: markerRadius * 2
                )
                NSBezierPath(ovalIn: markerRect).fill()
            }
        }
    }
}
