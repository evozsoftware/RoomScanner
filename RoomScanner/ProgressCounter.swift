import Foundation

/// Thread-safe step counter for work split across threads. Maps its steps onto a slice
/// (`start...end`) of the overall progress and reports each new whole percent.
final class ProgressCounter: @unchecked Sendable {
    private let lock = NSLock()
    private let total: Int
    private let start: Double
    private let end: Double
    private let report: @Sendable (Double) -> Void
    private var done = 0
    private var lastPercent = -1

    init(total: Int, from start: Double, to end: Double, report: @escaping @Sendable (Double) -> Void) {
        self.total = max(total, 1)
        self.start = start
        self.end = end
        self.report = report
    }

    func advance(by steps: Int = 1) {
        lock.lock()
        done = min(done + steps, total)
        let value = start + (end - start) * Double(done) / Double(total)
        let percent = Int(value * 100)
        let changed = percent != lastPercent
        if changed { lastPercent = percent }
        lock.unlock()
        if changed { report(value) }
    }
}
