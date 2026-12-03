import SwiftUI
import StrandDesign
import WhoopStore

// nikhil/custom — the Today nutrition card: the equation as two bars on one scale.
//   IN   standard day │ extras │ planned deficit │ room to spare
//   OUT  resting (RMR) │ digestion (TEF) │ active so far │ over plan
// The headline is in + planned deficit − out, so 0 is on plan, coloured by `NutritionBand`: the gap between
// the bars' ends, drawn on the shorter one. Every term is printed in its segment where it fits, and under the
// bars the same sum as an equation. One line names both levers; a third bar, centred on the target for the
// last seven finished days, shows how far above or below it they ran.
struct NutritionTodayCard: View {
    /// On Today the card opens the Nutrition screen; on that screen it doesn't link to itself.
    var linksToScreen = true
    /// The day to show (yyyy-MM-dd); nil is today. Today passes the day it is showing, so a past day (or the
    /// small hours before Today rolls over at 04:00) shows that day's food and burn.
    var day: String? = nil
    @EnvironmentObject private var repo: Repository
    @AppStorage(NutritionPrefs.enabledKey) private var enabled = false
    @ObservedObject private var changes = NutritionChanges.shared
    @State private var snapshot: Snapshot?
    /// The recipe picker behind the header's +, adding to the day shown.
    @State private var adding = false
    @State private var recipes: [String: NutritionRecipe] = [:]

    struct Snapshot: Equatable {
        var balance: NutritionBalance
        var trim: (name: String, saves: Double)?
        var weekBalance: Double
        var weekTarget: Double
        /// Tracked days among the last seven finished ones; `weekTarget` is the target times this.
        var weekDays: Int
        var hasStandard: Bool

        static func == (a: Snapshot, b: Snapshot) -> Bool {
            a.balance == b.balance && a.trim?.name == b.trim?.name && a.trim?.saves == b.trim?.saves
                && a.weekBalance == b.weekBalance && a.weekTarget == b.weekTarget && a.weekDays == b.weekDays && a.hasStandard == b.hasStandard
        }
    }

    var body: some View {
        // The load runs on a view that exists as soon as Nutrition is on: on an empty Group the task would
        // never run, and the card would wait forever for the load that makes it appear. Off, nothing renders.
        if enabled {
            ZStack {
                Color.clear.frame(height: 0)
                if let snapshot {
                    if linksToScreen {
                        NavigationLink { NutritionView(day: day) } label: {
                            NoopCard(tint: StrandPalette.metricAmber) { content(snapshot) }
                        }
                        .buttonStyle(.plain)
                    } else {
                        NoopCard(tint: StrandPalette.metricAmber) { content(snapshot) }
                    }
                }
            }
            .task(id: "\(repo.refreshSeq)-\(changes.seq)-\(day ?? "")") { snapshot = await Self.load(repo, day: day) }
            .sheet(isPresented: $adding) {
                NutritionRecipePicker(recipes: recipes, preferred: [], title: "Add food") { recipeId, justCreated in
                    adding = false
                    let key = shownDay
                    Task { await NutritionDayEditor.addFood(repo, day: key, recipeId: recipeId, justCreated: justCreated) }
                }
                .environmentObject(repo)
            }
        }
    }

    /// The day this card shows and adds to.
    private var shownDay: String { min(day ?? Repository.localDayKey(Date()), Repository.localDayKey(Date())) }

    // MARK: Drawing

    /// One bar segment: its kcal, fill, and the ink its number is printed in.
    private struct Segment {
        var kcal: Double
        var fill: Color
        var ink: Color
        var label: String
    }

    private func content(_ s: Snapshot) -> some View {
        let b = s.balance
        let eq = b.equation
        // IN carries the planned deficit as its third segment, so the two bars are the two sides of the
        // equation and the headline is the gap between their ends. That gap rides the shorter bar: room to
        // spare on IN (under plan), a red overshoot on OUT (over it).
        let total = Double(eq.total)
        let inSide = Double(eq.inKcal + eq.deficit), outSide = Double(eq.outKcal)
        let scale = max(inSide + max(0, -total), outSide + max(0, total), 1)
        let dark = StrandPalette.inkOnBright, light = StrandPalette.onDarkPrimary
        return VStack(alignment: .leading, spacing: NoopMetrics.space3) {
            HStack(spacing: NoopMetrics.space2) {
                Image(systemName: "fork.knife").foregroundStyle(StrandPalette.metricAmber)
                Text("Nutrition").font(StrandFont.headline).foregroundStyle(StrandPalette.textPrimary)
                if let label = Self.pastDayLabel(day) {
                    Text(label).font(StrandFont.caption).foregroundStyle(StrandPalette.textTertiary)
                }
                Spacer()
                Text(Self.signed(total)).font(StrandFont.headline).monospacedDigit()
                    .foregroundStyle(NutritionBand.of(offPlan: total, target: b.targetBalance).color)
                // Add food without opening the screen (which has its own Add food). Borderless, so inside the
                // card's link it takes its own tap.
                if linksToScreen { Button {
                    Task {
                        recipes = await repo.nutritionRecipeList()
                        adding = true
                    }
                } label: {
                    Image(systemName: "plus.circle.fill").font(StrandFont.title2)
                        .foregroundStyle(StrandPalette.metricAmber)
                }
                .buttonStyle(.borderless)
                .accessibilityLabel("Add food") }
            }
            if !s.hasStandard {
                Text("Import your vault file in Settings → Features to set up your standard day.")
                    .font(StrandFont.caption).foregroundStyle(StrandPalette.textTertiary)
            }
            // IN is green / yellow / grey and OUT blues and cyan, so no colour means two things.
            bar(label: "In", scale: scale, segments: [
                Segment(kcal: Double(eq.standard), fill: StrandPalette.statusPositive, ink: dark, label: "\(eq.standard)"),
                Segment(kcal: Double(eq.extra), fill: StrandPalette.metricAmber, ink: dark, label: "\(eq.extra)"),
                Segment(kcal: Double(eq.deficit), fill: StrandPalette.textTertiary.opacity(0.55), ink: StrandPalette.textPrimary,
                        label: Self.signed(Double(eq.deficit))),
                Segment(kcal: max(0, -total), fill: StrandPalette.statusPositive.opacity(0.25), ink: StrandPalette.textPrimary,
                        label: Self.signed(total)),
            ], ticks: b.fullStandardKcal > b.standardKcal + 1 ? [(b.fullStandardKcal, StrandPalette.textTertiary)] : [])
            bar(label: "Out", scale: scale, segments: [
                Segment(kcal: Double(eq.rmr), fill: StrandPalette.metricPurple, ink: light, label: "\(eq.rmr)"),
                Segment(kcal: Double(eq.tef), fill: StrandPalette.xyloBlueBright, ink: dark, label: "\(eq.tef)"),
                Segment(kcal: Double(eq.active), fill: StrandPalette.metricCyan, ink: dark, label: "\(eq.active)"),
                Segment(kcal: max(0, total), fill: StrandPalette.statusCritical, ink: light, label: Self.signed(total)),
            ], ticks: [])
            Text(Self.equationText(eq))
                .font(StrandFont.caption).monospacedDigit().foregroundStyle(StrandPalette.textTertiary)
                .fixedSize(horizontal: false, vertical: true)
            Text(lever(s)).font(StrandFont.subhead).foregroundStyle(StrandPalette.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
            weekBar(s)
        }
    }

    /// The last seven finished days against the deficit the target asked of them, as one bar centred on the
    /// target: green to the left for under it (eaten less than planned, room to eat), red to the right for
    /// over it (to catch up). The target itself is printed at the centre.
    @ViewBuilder
    private func weekBar(_ s: Snapshot) -> some View {
        if s.weekDays > 0 {
            let off = s.weekBalance - s.weekTarget      // > 0 over the target, < 0 under it
            let reach = max(abs(off), abs(s.weekTarget), 1)
            VStack(spacing: NoopMetrics.space1) {
                HStack(spacing: NoopMetrics.space2) {
                    Color.clear.frame(width: 30, height: 1)
                    Text("Target \(Self.signed(s.weekTarget))")
                        .font(StrandFont.caption).monospacedDigit().foregroundStyle(StrandPalette.textTertiary)
                        .frame(maxWidth: .infinity)
                }
                HStack(spacing: NoopMetrics.space2) {
                    Text(s.weekDays == 7 ? "7 d" : "\(s.weekDays) d").font(StrandFont.caption.weight(.semibold))
                        .foregroundStyle(StrandPalette.textSecondary).frame(width: 30, alignment: .leading)
                    GeometryReader { geo in
                        let half = geo.size.width / 2
                        let width = max(2, half * abs(off) / reach)
                        let label = Self.signed(off)
                        ZStack(alignment: .leading) {
                            Capsule().fill(StrandPalette.textTertiary.opacity(0.12))
                            Rectangle().fill(off > 0 ? StrandPalette.statusCritical : StrandPalette.statusPositive)
                                .frame(width: width)
                                .overlay {
                                    if width >= CGFloat(label.count) * 7 + 6 {
                                        Text(label).font(StrandFont.captionNumber).lineLimit(1)
                                            .foregroundStyle(off > 0 ? StrandPalette.onDarkPrimary : StrandPalette.inkOnBright)
                                    }
                                }
                                .offset(x: off > 0 ? half : half - width)
                            Rectangle().fill(StrandPalette.textPrimary).frame(width: 2, height: 26).offset(x: half - 1)
                        }
                        .clipShape(Capsule())
                    }
                    .frame(height: 20)
                }
            }
            Text(Self.weekText(balance: s.weekBalance, target: s.weekTarget, days: s.weekDays))
                .font(StrandFont.caption).monospacedDigit().foregroundStyle(StrandPalette.textTertiary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    /// "Last 7 days: 450 above target, to catch up" / "300 below target, room to eat" / "on target".
    static func weekText(balance: Double, target: Double, days: Int) -> String {
        let span = days == 7 ? String(localized: "Last 7 days") : String(localized: "Last \(days) tracked days")
        let off = Int((balance - target).rounded())
        let tail = off > 0 ? String(localized: "\(off) above target, to catch up")
            : (off < 0 ? String(localized: "\(-off) below target, room to eat") : String(localized: "on target"))
        return "\(span): \(tail)"
    }

    private func bar(label: LocalizedStringKey, scale: Double, segments: [Segment],
                     ticks: [(Double, Color)]) -> some View {
        HStack(spacing: NoopMetrics.space2) {
            Text(label).font(StrandFont.caption.weight(.semibold)).foregroundStyle(StrandPalette.textSecondary)
                .frame(width: 30, alignment: .leading)
            GeometryReader { geo in
                let w = geo.size.width
                ZStack(alignment: .leading) {
                    Capsule().fill(StrandPalette.textTertiary.opacity(0.12))
                    HStack(spacing: 1) {
                        ForEach(Array(segments.enumerated()), id: \.offset) { _, seg in
                            if seg.kcal > 0.5 {
                                let width = max(2, w * seg.kcal / scale)
                                Rectangle().fill(seg.fill).frame(width: width)
                                    .overlay {
                                        // A number only where it fits; the equation below carries every one.
                                        if width >= CGFloat(seg.label.count) * 7 + 6 {
                                            Text(seg.label).font(StrandFont.captionNumber)
                                                .foregroundStyle(seg.ink).lineLimit(1)
                                        }
                                    }
                            }
                        }
                    }
                    .clipShape(Capsule())
                    ForEach(Array(ticks.enumerated()), id: \.offset) { _, tick in
                        Rectangle().fill(tick.1).frame(width: 2, height: 26)
                            .offset(x: min(w - 2, max(0, w * tick.0 / scale - 1)))
                    }
                }
            }
            .frame(height: 20)
        }
    }

    /// "+15 = 1428 (1428 + 0) + 300 − 1713 (1217 + 143 + 353)": total = in (standard + extra) + planned
    /// deficit − out (resting + digestion + active).
    static func equationText(_ e: NutritionBalance.Equation) -> String {
        let deficit = e.deficit >= 0 ? "+ \(e.deficit)" : "− \(-e.deficit)"
        return "\(signed(Double(e.total))) = \(e.inKcal) (\(e.standard) + \(e.extra)) \(deficit) − \(e.outKcal) (\(e.rmr) + \(e.tef) + \(e.active))"
    }

    private func lever(_ s: Snapshot) -> String {
        let b = s.balance
        if b.hit { return String(localized: "Target hit, \(Int(b.spare.rounded())) to spare") }
        let toGo = Int(b.toGo.rounded())
        if let trim = s.trim {
            return String(localized: "\(toGo) to go: burn it, or drop ½ \(trim.name) (−\(Int(trim.saves.rounded())))")
        }
        return String(localized: "\(toGo) to go: burn it, or eat less")
    }

    static func signed(_ v: Double) -> String {
        let n = Int(v.rounded())
        return n > 0 ? "+\(n)" : (n < 0 ? "−\(-n)" : "0")
    }

    // MARK: Loading

    /// "Tue 2 Dec" for a day other than today, nil for today.
    static func pastDayLabel(_ day: String?) -> String? {
        guard let day, day != Repository.localDayKey(Date()), let date = NutritionHistory.date(day) else { return nil }
        return date.formatted(.dateTime.weekday(.abbreviated).day().month(.abbreviated))
    }

    /// The card for `day` (nil = today): that day's balance and the Mon–Sun week up to it.
    static func load(_ repo: Repository, day: String? = nil) async -> Snapshot? {
        let now = Date()
        let todayKey = Repository.localDayKey(now)
        let key = min(day ?? todayKey, todayKey)
        let weekFrom = Repository.dayKeys(offset: -7, from: key)
        guard let loaded = await NutritionHistory.load(repo, from: weekFrom, to: key, now: now) else { return nil }
        // The seven finished days before the one shown (today is still filling, so it would read as a surplus).
        let week = loaded.days.filter { $0.day < key }
        let weekBalance = week.reduce(0) { $0 + $1.balance.balance }
        let shown = loaded.days.first { $0.day == key }
        let balance: NutritionBalance
        if let shown {
            balance = shown.balance
        } else {
            // Untracked or before the first standard: nothing in, the burn (so far, for today) out.
            guard let store = await repo.nutritionStore() else { return nil }
            let strap = await repo.mergedDailyMetrics(fromDay: key, toDay: key).first?.activeKcalEst
            let apple = (try? await store.appleDaily(deviceId: "apple-health", from: key, to: key))?.first?.activeKcal
            let elapsed = key == todayKey ? NutritionHistory.strapCoverage(now: now) : 1
            let workouts = await NutritionHistory.strapWorkouts(repo, from: key, now: now)[key] ?? []
            balance = NutritionBalance.make(
                day: NutritionDay(day: key, state: .none, items: []), standardSlots: [], recipes: loaded.recipes,
                appleActiveKcal: apple, strapDayKcal: strap, dayFraction: elapsed, strapWorkouts: workouts)
        }
        let trim = shown.flatMap { NutritionBalance.trimSuggestion(items: $0.items, recipes: loaded.recipes, need: balance.toGo) }
        return Snapshot(balance: balance, trim: trim.map { ($0.name, $0.saves) }, weekBalance: weekBalance,
                        weekTarget: Double(NutritionPlan.targetBalance) * Double(week.count), weekDays: week.count,
                        hasStandard: loaded.hasStandard)
    }
}
