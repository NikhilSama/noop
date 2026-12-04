import Foundation
import WhoopStore

// nikhil/custom — every tracked day's balance and macros over a span, the one resolver behind the Today
// card (today and the Mon–Sun week) and the Nutrition Trends tab, so the two cannot disagree. A day counts
// when it is the standard or edited; untracked days and days before the first standard are left out.
// Past days use the whole day's active energy; today uses what has been recorded so far.

enum NutritionHistory {
    struct Day: Identifiable, Equatable {
        var day: String
        var balance: NutritionBalance
        var macros: NutritionMacros
        var items: [NutritionItem]
        var isToday: Bool
        var id: String { day }
    }

    struct Loaded {
        var days: [Day]
        var recipes: [String: NutritionRecipe]
        var hasStandard: Bool
    }

    static func load(_ repo: Repository, from: String, to: String, now: Date = Date()) async -> Loaded? {
        guard let store = await repo.nutritionStore() else { return nil }
        let todayKey = Repository.localDayKey(now)
        let recipes = (try? await store.nutritionRecipes()) ?? [:]
        let versions = (try? await store.nutritionStandardVersions()) ?? []
        let days = await repo.nutritionDays(from: from, to: to)
        let metrics = await repo.mergedDailyMetrics(fromDay: from, toDay: to)
        let apple = (try? await store.appleDaily(deviceId: "apple-health", from: from, to: to)) ?? []
        let strapByDay = Dictionary(metrics.map { ($0.day, $0.activeKcalEst) }, uniquingKeysWith: { a, _ in a })
        let appleByDay = Dictionary(apple.map { ($0.day, $0.activeKcal) }, uniquingKeysWith: { a, _ in a })
        let elapsed = strapCoverage(now: now)
        let workoutsByDay = await strapWorkouts(repo, from: from, now: now)
        let appleExcessByDay = await appleStrengthExcess(repo, from: from, now: now)

        let out = days.filter { $0.state == .standard || $0.state == .edited }.map { day -> Day in
            let slots = NutritionResolve.standardSlots(on: day.day, versions: versions) ?? []
            let b = NutritionBalance.make(day: day, standardSlots: slots, recipes: recipes,
                                          appleActiveKcal: appleByDay[day.day] ?? nil,
                                          strapDayKcal: strapByDay[day.day] ?? nil,
                                          dayFraction: day.day == todayKey ? elapsed : 1,
                                          strapWorkouts: workoutsByDay[day.day] ?? [],
                                          appleExcessKcal: appleExcessByDay[day.day] ?? 0)
            return Day(day: day.day, balance: b, macros: NutritionMacro.totals(day.items, recipes: recipes),
                       items: day.items, isToday: day.day == todayKey)
        }
        return Loaded(days: out, recipes: recipes, hasStandard: !versions.isEmpty)
    }

    /// The share of today that today's stored strap day energy covers: from midnight to the newest heart rate
    /// the last scoring pass read, never past now. The figure only moves when a pass runs, and passes are
    /// deferred for battery and skipped in the background, so measuring resting burn to the wall clock
    /// instead took hours of it off a figure that didn't include them and zeroed the strap's active energy
    /// (a 500 kcal walk then counted half, averaged against that zero).
    static func strapCoverage(now: Date, asOf: Int? = nil, calendar: Calendar = .current) -> Double {
        let midnight = calendar.startOfDay(for: now)
        let elapsed = now.timeIntervalSince(midnight) / 86_400
        let stamp = asOf ?? UserDefaults.standard.integer(forKey: IntelligenceEngine.strapEnergyAsOfKey)
        let covered = (Double(stamp) - midnight.timeIntervalSince1970) / 86_400
        guard stamp > 0, covered > 0 else { return elapsed }
        return min(covered, elapsed)
    }

    /// The strap-measured workouts (Lift Log / manual, WHOOP-imported, detected) with an energy figure, by the
    /// local day they started, from `from` through `now`. Read from the same deduped, dismissal-filtered list
    /// the Workouts screen shows, so a session the Watch also recorded collapses to one row; an Apple Health
    /// row is left out because its energy is already in Apple's active total.
    static func strapWorkouts(_ repo: Repository, from: String, now: Date = Date())
        async -> [String: [NutritionBalance.StrapWorkout]] {
        let start = date(from) ?? now
        let days = max(1, Int(now.timeIntervalSince(start) / 86_400) + 2)
        let rows = await repo.workoutRows(days: days, capStrength: false)
        let nowTs = Int(now.timeIntervalSince1970)
        var out: [String: [NutritionBalance.StrapWorkout]] = [:]
        for raw in rows {
            switch WorkoutSource.classify(raw.source) {
            case .manual, .whoop, .detected: break
            default: continue
            }
            let (row, excess) = StrengthEnergy.capped(raw)
            guard let kcal = row.energyKcal, kcal > 0, row.endTs > row.startTs, row.startTs <= nowTs else { continue }
            let day = Repository.localDayKey(Date(timeIntervalSince1970: TimeInterval(row.startTs)))
            guard day >= from else { continue }
            out[day, default: []].append(.init(energyKcal: kcal, durationS: Double(row.endTs - row.startTs),
                                               excessKcal: excess))
        }
        return out
    }

    /// Per local day, what the strength cap takes off Apple Health strength workouts (a Watch-recorded
    /// lift): Apple's active total counted their full measured energy, so the excess comes off it.
    static func appleStrengthExcess(_ repo: Repository, from: String, now: Date = Date()) async -> [String: Double] {
        let start = date(from) ?? now
        let days = max(1, Int(now.timeIntervalSince(start) / 86_400) + 2)
        var out: [String: Double] = [:]
        for raw in await repo.workoutRows(days: days, capStrength: false)
        where WorkoutSource.isAppleHealth(raw.source) {
            let excess = StrengthEnergy.capped(raw).excessKcal
            guard excess > 0 else { continue }
            let day = Repository.localDayKey(Date(timeIntervalSince1970: TimeInterval(raw.startTs)))
            if day >= from { out[day, default: 0] += excess }
        }
        return out
    }

    /// The Monday on or before `date` (the vault's ledger week, whatever the locale).
    static func monday(of date: Date, calendar cal: Calendar = .current) -> Date {
        var d = cal.startOfDay(for: date)
        while cal.component(.weekday, from: d) != 2 { d = cal.date(byAdding: .day, value: -1, to: d) ?? d }
        return d
    }

    /// yyyy-MM-dd as local midnight.
    static func date(_ key: String) -> Date? {
        let f = DateFormatter()
        f.calendar = Calendar(identifier: .gregorian)
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = .current
        f.dateFormat = "yyyy-MM-dd"
        return f.date(from: key)
    }

    struct Week: Identifiable, Equatable {
        /// The week's Monday.
        var start: Date
        /// Average balance (in − out) over the week's complete tracked days.
        var averageBalance: Double
        /// Sum of those days' balances.
        var totalBalance: Double
        var days: Int
        var id: Date { start }
    }

    /// Mon–Sun weeks over complete days (today, still filling, is left out), oldest first.
    static func weeks(_ days: [Day], calendar cal: Calendar = .current) -> [Week] {
        var groups: [Date: [Double]] = [:]
        for d in days where !d.isToday {
            guard let date = date(d.day) else { continue }
            groups[monday(of: date, calendar: cal), default: []].append(d.balance.balance)
        }
        return groups.map { start, v in
            Week(start: start, averageBalance: v.reduce(0, +) / Double(v.count), totalBalance: v.reduce(0, +), days: v.count)
        }
        .sorted { $0.start < $1.start }
    }
}
