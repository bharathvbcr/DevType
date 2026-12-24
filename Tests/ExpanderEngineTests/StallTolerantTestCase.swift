import XCTest

/// For scenarios that race a real clock the test cannot replace, such as a paste made while the
/// previous payload is still inside its 0.45 s lease. If the machine freezes for longer than the
/// window, the scenario under test never happened and its result says nothing either way.
class StallTolerantTestCase: XCTestCase {
    private let lock = NSLock()
    private var held: [XCTIssue]?

    override func record(_ issue: XCTIssue) {
        let isHeld = lock.withLock { () -> Bool in
            guard held != nil else { return false }
            held?.append(issue)
            return true
        }
        if !isHeld { super.record(issue) }
    }

    /// Runs `scenario`, and runs it again only if it failed *and* the process was frozen for more
    /// than `limit` during it. The last attempt always counts, so a real defect still fails: it
    /// fails every attempt.
    ///
    /// `measuredStall` replaces the measurement in this helper's own tests.
    func againIfStalled(
        attempts: Int = 6,
        limit: TimeInterval = 0.04,
        measuredStall: TimeInterval? = nil,
        _ scenario: () throws -> Void
    ) throws {
        for attempt in 1...attempts {
            lock.withLock { held = [] }
            let watch = StallWatch()
            let result = Result { try scenario() }
            let measured = watch.stop()
            let stall = measuredStall ?? measured
            let issues = lock.withLock { () -> [XCTIssue] in
                defer { held = nil }
                return held ?? []
            }
            var failed = !issues.isEmpty
            if case .failure = result { failed = true }
            if failed, stall > limit, attempt < attempts {
                print("[stall] attempt \(attempt) discarded: frozen for \(Int(stall * 1_000)) ms, \(issues.count) failure(s)")
                continue
            }
            issues.forEach { record($0) }
            return try result.get()
        }
    }
}

/// Measures the longest time a background thread, or the main queue, was kept from running.
private final class StallWatch: @unchecked Sendable {
    private let lock = NSLock()
    private var worst: TimeInterval = 0
    private var stopped = false
    private var pingSentAt: TimeInterval?

    init() {
        let thread = Thread { [self] in
            var last = Self.now()
            while true {
                Thread.sleep(forTimeInterval: 0.005)
                let now = Self.now()
                let (isStopped, sendsPing) = lock.withLock { () -> (Bool, Bool) in
                    worst = max(worst, now - last - 0.005)
                    let sends = !stopped && pingSentAt == nil
                    if sends { pingSentAt = now }
                    return (stopped, sends)
                }
                if isStopped { return }
                if sendsPing { DispatchQueue.main.async { self.pingArrived() } }
                last = now
            }
        }
        thread.qualityOfService = .userInteractive
        thread.start()
    }

    private func pingArrived() {
        lock.withLock {
            if let pingSentAt { worst = max(worst, Self.now() - pingSentAt) }
            pingSentAt = nil
        }
    }

    func stop() -> TimeInterval {
        lock.withLock {
            stopped = true
            if let pingSentAt { worst = max(worst, Self.now() - pingSentAt) }
            return worst
        }
    }

    private static func now() -> TimeInterval { ProcessInfo.processInfo.systemUptime }
}

final class StallTolerantTestCaseTests: StallTolerantTestCase {
    func testAFailureWithoutAStallIsReportedAtOnce() throws {
        var runs = 0
        XCTExpectFailure("the failure must reach XCTest")
        try againIfStalled(measuredStall: 0) {
            runs += 1
            XCTFail("a real defect")
        }
        XCTAssertEqualOutsideExpectation(runs, 1)
    }

    func testAFailureOnEveryStalledAttemptIsStillReported() throws {
        var runs = 0
        XCTExpectFailure("the last attempt must count")
        try againIfStalled(attempts: 3, measuredStall: 1) {
            runs += 1
            XCTFail("a real defect")
        }
        XCTAssertEqualOutsideExpectation(runs, 3)
    }

    func testAStalledAttemptIsRunAgain() throws {
        var runs = 0
        try againIfStalled {
            runs += 1
            guard runs == 1 else { return }
            // Freezes the main queue the way an overloaded runner does.
            Thread.sleep(forTimeInterval: 0.2)
            XCTFail("the scenario missed its window")
        }
        XCTAssertEqual(runs, 2)
    }

    /// `XCTExpectFailure` covers the rest of its test, so a plain assertion there could not fail.
    private func XCTAssertEqualOutsideExpectation(_ actual: Int, _ expected: Int) {
        precondition(actual == expected, "ran \(actual) times, expected \(expected)")
    }
}
