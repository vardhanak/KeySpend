import Foundation

public enum Formatting {
    // Formatters are expensive to build; rows re-render often, so share them.
    private static let decimalFormatter: NumberFormatter = {
        let f = NumberFormatter()
        f.numberStyle = .decimal
        f.minimumFractionDigits = 2
        f.maximumFractionDigits = 2
        return f
    }()
    private static let resetFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateStyle = .medium
        f.timeStyle = .short
        return f
    }()
    private static let shortResetFormatter: DateFormatter = {
        let f = DateFormatter()
        f.setLocalizedDateFormatFromTemplate("dMMM")
        return f
    }()

    /// Amounts are shown as plain decimals unless the provider states a
    /// currency. LiteLLM returns bare numbers, and stamping a currency symbol
    /// on them would be a guess the user might act on.
    public static func amount(_ value: Double, currencyCode: String?) -> String {
        let formatter = currencyCode.map(currencyFormatter) ?? decimalFormatter
        return formatter.string(from: NSNumber(value: value)) ?? String(format: "%.2f", value)
    }

    private static let currencyLock = NSLock()
    nonisolated(unsafe) private static var currencyFormatters: [String: NumberFormatter] = [:]

    /// One formatter per currency, built once.
    private static func currencyFormatter(_ code: String) -> NumberFormatter {
        currencyLock.lock(); defer { currencyLock.unlock() }
        if let cached = currencyFormatters[code] { return cached }
        let f = NumberFormatter()
        f.numberStyle = .currency
        f.currencyCode = code
        currencyFormatters[code] = f
        return f
    }

    /// Compact form for the menu bar, where width is scarce.
    public static func compact(_ value: Double) -> String {
        // Whole numbers (typical limits) drop the decimals; spend keeps
        // cents, so "43.37 of 100" and "50.99 of 50" read consistently.
        switch abs(value) {
        case 1000...: return String(format: "%.1fk", value / 1000)
        case _ where value == value.rounded(): return String(format: "%.0f", value)
        default: return String(format: "%.2f", value)
        }
    }

    /// Dollar amount in the compact style: "$43.37", "$100", "$5.8k".
    /// LiteLLM tracks all spend and budgets in US dollars.
    public static func dollars(_ value: Double) -> String {
        value < 0 ? "-$\(compact(-value))" : "$\(compact(value))"
    }

    /// The headline amount: "37% left". Below 1% with money still left the
    /// percentage gets decimals ("0.4% left", "0.04% left", "<0.01% left"),
    /// so a key that still works never reads as 0%.
    public static func left(_ budget: BudgetConstraint) -> String {
        let fraction = min(1, max(0, 1 - (budget.fractionUsed ?? 0)))
        let percent = fraction * 100
        let whole = Int(percent.rounded())
        guard whole == 0, let remaining = budget.remaining, remaining >= 0.005 else {
            return "\(whole)% left"
        }
        for digits in 1...2 {
            let text = String(format: "%.\(digits)f", percent)
            if Double(text) ?? 0 > 0 { return "\(text)% left" }
        }
        return "<0.01% left"
    }

    public static func age(since date: Date, now: Date = Date()) -> String {
        let seconds = max(0, now.timeIntervalSince(date))
        switch seconds {
        case ..<10: return "just now"
        case ..<60: return "\(Int(seconds))s ago"
        case ..<3600: return "\(Int(seconds / 60))m ago"
        case ..<86400: return "\(Int(seconds / 3600))h ago"
        default: return "\(Int(seconds / 86400))d ago"
        }
    }

    /// "Resets 1 Nov 2026 at 05:30", or "Resets around 1 Nov 2026 at 05:30
    /// (estimated)" when the date is assumed rather than reported.
    public static func resetDescription(_ date: Date?, estimated: Bool = false) -> String {
        guard let date else { return "Reset date not reported" }
        let when = resetFormatter.string(from: date)
        return estimated ? "Resets around \(when) (estimated)" : "Resets \(when)"
    }

    /// "Resets 1 Nov", or "Resets ~1 Nov" when assumed. The time of day
    /// rarely matters at a glance.
    public static func shortReset(_ date: Date?, estimated: Bool = false) -> String {
        guard let date else { return "Reset date not reported" }
        return "Resets \(estimated ? "~" : "")\(shortResetFormatter.string(from: date))"
    }

    /// The same for a budget: its date, else `other`, else the period when the
    /// service names one instead of a date ("Resets monthly").
    public static func shortReset(of budget: BudgetConstraint, or other: Date? = nil) -> String {
        if let date = budget.resetsAt ?? other { return shortReset(date, estimated: budget.resetIsEstimate) }
        return budget.namedPeriod.map { "Resets \($0)" } ?? shortReset(nil)
    }

    /// A balance in its own currency: "$12.40", "¥80.00", "12.40 EUR".
    public static func money(_ value: Double, _ currency: String) -> String {
        let text = String(format: "%.2f", abs(value))
        let sign = value < 0 && text != "0.00" ? "-" : ""
        switch currency {
        case "USD": return "\(sign)$\(text)"
        case "CNY": return "\(sign)¥\(text)"
        default: return "\(sign)\(text) \(currency)"
        }
    }

    // MARK: - Subscription limits

    private static let timeFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateStyle = .none
        f.timeStyle = .short
        return f
    }()

    /// "46%". Rounded down, so it never says 100% before the limit is reached.
    public static func percentUsed(_ window: BudgetConstraint) -> String {
        "\(Int((window.fractionUsed ?? 0) * 100 + 1e-9))%"
    }

    /// "Resets 17:40" within the next day, where the hour is what matters;
    /// "Resets 24 Dec" after that.
    public static func windowReset(_ date: Date?, now: Date = Date()) -> String {
        guard let date, date.timeIntervalSince(now) < 24 * 60 * 60 else { return shortReset(date) }
        return "Resets \(timeFormatter.string(from: date))"
    }
}

extension String {
    /// "Resets 24 Dec" → "resets 24 Dec", for use mid-sentence.
    var lowercasedFirst: String { prefix(1).lowercased() + dropFirst() }
}
