import XCTest

final class MainRunLoopWaitTests: XCTestCase {
    /// One slow run-loop source outlasting the whole wait, with an update still queued behind it.
    /// This is how a loaded runner failed tests that waited a fixed 50 ms.
    private func stallThenQueue(_ update: @escaping @Sendable () -> Void) {
        var context = CFRunLoopSourceContext()
        context.perform = { _ in Thread.sleep(forTimeInterval: 0.1) }
        let source = CFRunLoopSourceCreate(nil, 0, &context)
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .defaultMode)
        CFRunLoopSourceSignal(source)
        addTeardownBlock { CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .defaultMode) }
        DispatchQueue.main.async(execute: update)
    }

    private final class Counter: @unchecked Sendable { var value = 0 }

    func testWaitOutlastsAStalledPass() {
        let counter = Counter()
        stallThenQueue { counter.value += 1 }
        runMainLoop(for: 0.05)
        XCTAssertEqual(counter.value, 1)
    }

    func testWaitCoversWorkThatQueuesMoreWork() {
        let counter = Counter()
        stallThenQueue {
            counter.value += 1
            DispatchQueue.main.async { counter.value += 1 }
        }
        runMainLoop(for: 0.05)
        XCTAssertEqual(counter.value, 2)
    }
}
