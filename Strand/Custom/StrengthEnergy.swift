import Foundation
import WhoopStore

// nikhil/custom — a strength session's energy, capped. Heart-rate calorie formulas are built for steady
// cardio; lifting (bracing against a load, heart rate staying up through rests, and any stress on top)
// drives heart rate far above the work done, so a 2 h session at 129 bpm read 1,547 kcal. A strength
// workout's energy is the lower of what was measured (strap or Watch) and 4.5 METs over its length, the
// table value for typical resistance training with rests. Read-time only: stored rows keep what was
// measured, so the cap can change without a migration and applies to every past session.
enum StrengthEnergy {
    static let met = 4.5

    /// 4.5 METs × body weight × hours (1 MET ≈ 1 kcal/kg/h).
    static func capKcal(durationS: Double, weightKg: Double) -> Double {
        met * weightKg * max(0, durationS) / 3600
    }

    /// The profile's body weight, as the rest of the app reads it (75 kg until set).
    static var weightKg: Double {
        let w = UserDefaults.standard.object(forKey: "profile.weightKg") as? Double ?? 75
        return w > 0 ? w : 75
    }

    /// The row's energy capped when it is a strength session, and how much the cap took off.
    static func capped(_ row: WorkoutRow, weightKg: Double = weightKg) -> (row: WorkoutRow, excessKcal: Double) {
        guard CardioZones.isStrength(row.sport), let kcal = row.energyKcal, kcal > 0 else { return (row, 0) }
        let duration = row.endTs > row.startTs ? Double(row.endTs - row.startTs) : (row.durationS ?? 0)
        let cap = capKcal(durationS: duration, weightKg: weightKg)
        guard duration > 0, kcal > cap else { return (row, 0) }
        let out = WorkoutRow(startTs: row.startTs, endTs: row.endTs, sport: row.sport, source: row.source,
                             durationS: row.durationS, energyKcal: cap, avgHr: row.avgHr, maxHr: row.maxHr,
                             strain: row.strain, distanceM: row.distanceM, zonesJSON: row.zonesJSON,
                             notes: row.notes, steps: row.steps)
        return (out, kcal - cap)
    }
}
