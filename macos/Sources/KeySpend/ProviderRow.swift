import SwiftUI
import KeySpendKit

/// One provider, with every useful budget fact visible at rest.
///
/// The old tap-to-expand design kept the panel short, but made checking a
/// handful of keys into a sequence of clicks. These are deliberately compact
/// compact rows instead: remaining balance, use/limit and reset/update age
/// are all visible without interaction.
struct ProviderRow: View {
    let provider: Provider
    let title: String
    let state: ProviderState
    var onOpen: (() -> Void)?

    @State private var isHovering = false

    var body: some View {
        HStack(alignment: .center, spacing: 10) {
            content
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .background(
            isHovering ? AnyShapeStyle(.quaternary) : AnyShapeStyle(.clear),
            in: .rect(cornerRadius: 8)
        )
        .contentShape(.rect)
        .onHover { isHovering = $0 }
        .onTapGesture { onOpen?() }
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isButton)
    }

    private var content: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 8) {
                Text(title)
                    .font(.system(size: 12, weight: .medium))
                    .lineLimit(1)
                    .truncationMode(.tail)

                Spacer(minLength: 4)

                if state.isRefreshing {
                    ProgressView().controlSize(.mini).scaleEffect(0.7)
                }
                headline
            }

            if !state.isInvalidKey, let shown = displayed(state.lastReading), shown.limit != nil {
                GaugeBar(fraction: shown.fractionUsed ?? 0, blocked: state.isBlocked)
            }

            details
        }
    }

    // MARK: - Resting line

    @ViewBuilder
    private var headline: some View {
        switch state {
        case .unconfigured:
            tag("No key", .secondary)
        case .idle:
            tag("Checking…", .secondary)
        case .blocked:
            tag("Exhausted", .orange)
        case .failed(.unauthorized, _):
            // A deleted or expired key: its old number would make a dead key
            // look alive, so don't show it.
            tag("Key not valid", .red)
        case .failed(_, let previous):
            if let previous, let binding = displayed(previous), binding.fractionUsed != nil {
                // Stale beats blank: the same "% left" as a healthy row,
                // dimmed, with a warning.
                HStack(spacing: 4) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.system(size: 9))
                        .foregroundStyle(.orange)
                    amountLeft(binding, previous.currencyCode).opacity(0.6)
                }
            } else if let balance = previous?.balance {
                HStack(spacing: 4) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.system(size: 9))
                        .foregroundStyle(.orange)
                    balanceText(balance).opacity(0.6)
                }
            } else if let remaining = displayed(previous)?.remaining {
                HStack(spacing: 4) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.system(size: 9))
                        .foregroundStyle(.orange)
                    amountText(remaining, previous?.currencyCode).foregroundStyle(.secondary)
                }
            } else {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.system(size: 10))
                    .foregroundStyle(.orange)
            }
        case .ready(let reading), .refreshing(.some(let reading)):
            if let binding = displayed(reading), binding.fractionUsed != nil {
                amountLeft(binding, reading.currencyCode)
            } else if let remaining = displayed(reading)?.remaining {
                amountText(remaining, reading.currencyCode)
            } else if let balance = reading.balance {
                balanceText(balance)
            } else {
                // No limit reported is not the same as nothing left.
                tag("No limit", .secondary)
            }
        case .refreshing(.none):
            tag("Checking…", .secondary)
        }
    }

    /// The budget this row is about: the one chosen on the Add/Edit screen
    /// (account budget or key limit). If a different limit is what blocks
    /// the key, the detail line says so.
    private func displayed(_ reading: UsageReading?) -> BudgetConstraint? {
        reading?.shown(provider.displayLevel)
    }

    private func amountLeft(_ binding: BudgetConstraint, _ currency: String?) -> some View {
        let left = min(1, max(0, 1 - (binding.fractionUsed ?? 0)))
        return HStack(spacing: 5) {
            RemainingRing(fractionLeft: left)
            Text(Formatting.left(binding))
                .font(.system(size: 12, weight: .semibold).monospacedDigit())
        }
    }

    private func balanceText(_ balance: Balance) -> some View {
        Text("\(Formatting.money(balance.amount, balance.currency)) left")
            .font(.system(size: 12, weight: .semibold).monospacedDigit())
            .foregroundStyle(balance.amount <= 0 ? AnyShapeStyle(.red) : AnyShapeStyle(.primary))
    }

    private func amountText(_ value: Double, _ currency: String?) -> some View {
        Text(Formatting.amount(value, currencyCode: currency))
            .font(.system(size: 12, weight: .semibold).monospacedDigit())
    }

    private func tag(_ text: String, _ style: Color) -> some View {
        Text(text).font(.system(size: 11)).foregroundStyle(style)
    }

    // MARK: - Always-visible detail

    /// One short line; the rules are in `RowDetail` (KeySpendKit).
    @ViewBuilder
    private var details: some View {
        if let detail = RowDetail.make(for: provider, state: state) {
            line(detail.text, icon: detail.showsIcon ? "exclamationmark.circle" : nil,
                 style: detail.isWarning ? AnyShapeStyle(.orange) : AnyShapeStyle(.secondary))
        }
    }

    /// The colour is passed in rather than applied outside: an outer
    /// foregroundStyle can't override the one set here, which is how the
    /// exhausted line used to render grey.
    private func line(_ text: String, icon: String? = nil,
                      style: AnyShapeStyle = AnyShapeStyle(.secondary)) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 4) {
            if let icon {
                Image(systemName: icon).font(.system(size: 8))
            }
            Text(text)
        }
        .font(.system(size: 10))
        .foregroundStyle(style)
        .lineLimit(1)
    }
}

struct GaugeBar: View {
    let fraction: Double
    let blocked: Bool

    /// Same colours as the ring, so bar and ring always agree.
    private var tint: Color {
        if blocked { return .orange }
        return BudgetColor.forLeft(1 - fraction)
    }

    var body: some View {
        GeometryReader { geometry in
            ZStack(alignment: .leading) {
                Capsule().fill(.quaternary)
                Capsule()
                    .fill(tint)
                    .frame(width: max(2, geometry.size.width * min(1, max(0, fraction))))
            }
        }
        .frame(height: 3)
        .accessibilityLabel("\(Int(fraction * 100)) percent used")
    }
}

extension ProviderState {
    /// True when the API looks dead (key rejected or not allowed), the only
    /// case where a quick-remove affordance is worth showing.
    /// The gateway no longer accepts the key (deleted or expired).
    var isInvalidKey: Bool {
        if case .failed(.unauthorized, _) = self { return true }
        return false
    }

    var isFailing: Bool {
        if case .failed(let error, _) = self { return error == .unauthorized || error == .forbidden }
        return false
    }
}

/// Ring showing how much budget is left: green when plentiful, amber getting
/// low, red under 20%.
struct RemainingRing: View {
    let fractionLeft: Double

    private var clamped: Double { min(1, max(0, fractionLeft)) }
    private var tint: Color { BudgetColor.forLeft(clamped) }

    /// Sized to sit inline with the 10pt detail text.
    var body: some View {
        ZStack {
            // Unfilled track: faint, dark in light mode and light in dark mode.
            Circle().stroke(Color.primary.opacity(0.18), lineWidth: 2)
            Circle()
                .trim(from: 0, to: max(0.03, clamped))
                .stroke(
                    AngularGradient(
                        colors: [tint.opacity(0.75), tint],
                        center: .center,
                        startAngle: .degrees(0),
                        endAngle: .degrees(360 * max(0.03, clamped))
                    ),
                    style: StrokeStyle(lineWidth: 2, lineCap: .round)
                )
                .rotationEffect(.degrees(-90))
                .shadow(color: tint.opacity(0.45), radius: 1.5)
        }
        .frame(width: 11, height: 11)
        .animation(.easeOut(duration: 0.35), value: clamped)
        .accessibilityHidden(true)
    }
}

/// One colour scale for budget left, shared by the ring and the bar:
/// green when plentiful, orange under half, red under a fifth.
enum BudgetColor {
    static func forLeft(_ left: Double) -> Color {
        if left < 0.2 { return .red }
        if left < 0.5 { return .orange }
        return .green
    }
}
