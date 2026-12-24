import Foundation

/// Runs the main run loop for `seconds`, and on until work already sent to the main queue has run.
///
/// A fixed wait alone is a guess about the machine: on a loaded one the loop can come back after a
/// single slow pass with a `DispatchQueue.main.async` still queued, and the assertion after the
/// wait then reads the old state. Three trips through the queue also cover work that queues more.
///
/// The extra wait is bounded, so work that can never run still fails the caller's assertion.
func runMainLoop(for seconds: TimeInterval) {
    RunLoop.main.run(until: Date(timeIntervalSinceNow: seconds))

    final class Marker: @unchecked Sendable { var hasRun = false }
    let limit = Date(timeIntervalSinceNow: 5)
    for _ in 0..<3 {
        let marker = Marker()
        DispatchQueue.main.async { marker.hasRun = true }
        while !marker.hasRun, Date() < limit {
            RunLoop.main.run(mode: .default, before: Date(timeIntervalSinceNow: 0.01))
        }
    }
}
