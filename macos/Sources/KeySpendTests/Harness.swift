import Foundation

/// Minimal assertion harness. Collects failures instead of trapping, so one
/// bad case doesn't hide the rest of the run.
@MainActor
final class Harness {
    private var failures: [String] = []
    private var checks = 0
    private var currentGroup = ""

    func group(_ name: String) {
        currentGroup = name
        print("\n\(name)")
    }

    func check(_ label: String, _ condition: Bool) {
        checks += 1
        if condition {
            print("  ok   \(label)")
        } else {
            print("  FAIL \(label)")
            failures.append("\(currentGroup) / \(label)")
        }
    }

    func equal<T: Equatable>(_ label: String, _ actual: T?, _ expected: T?) {
        let passed = actual == expected
        check(passed ? label : "\(label) (got \(String(describing: actual)), "
              + "expected \(String(describing: expected)))", passed)
    }

    func close(_ label: String, _ actual: Double?, _ expected: Double, tolerance: Double) {
        guard let actual else { return check("\(label) (got nil)", false) }
        check(label, abs(actual - expected) <= tolerance)
    }

    func finish() -> Never {
        print("\n\(checks - failures.count)/\(checks) checks passed")
        if failures.isEmpty {
            print("PASS")
            exit(0)
        }
        print("FAILED:")
        for failure in failures { print("  - \(failure)") }
        exit(1)
    }
}
