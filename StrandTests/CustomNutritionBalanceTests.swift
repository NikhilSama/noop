import XCTest
import WhoopStore
import StrandDesign
@testable import Strand

/// nikhil/custom — the Today nutrition card's in/out arithmetic.
final class CustomNutritionBalanceTests: XCTestCase {
    private let recipes: [String: NutritionRecipe] = [
        "lunch": NutritionRecipe(id: "lunch", name: "Standard Lunch", serving: "1", macros: NutritionMacros(kcal: 552), createdAt: 0, updatedAt: 0),
        "kefir": NutritionRecipe(id: "kefir", name: "Kefir smoothie", serving: "1", macros: NutritionMacros(kcal: 190), createdAt: 0, updatedAt: 0),
        "nuts": NutritionRecipe(id: "nuts", name: "Mixed nuts", serving: "1", macros: NutritionMacros(kcal: 145), createdAt: 0, updatedAt: 0),
    ]
    private let slots = [NutritionItem(id: "s1", label: "Lunch", minuteOfDay: 810, recipeId: "lunch"),
                         NutritionItem(id: "s2", label: "Kefir", minuteOfDay: 1140, recipeId: "kefir")]

    func testAnUntouchedDayIsAllStandardAndOutIsRestingPlusDigestionPlusActive() {
        let day = NutritionDay(day: "2026-11-09", state: .standard, items: slots)
        let b = NutritionBalance.make(day: day, standardSlots: slots, recipes: recipes, appleActiveKcal: 300,
                                      strapDayKcal: nil, dayFraction: 0.5, rmr: 1217, tefPercent: 10, target: -300)
        XCTAssertEqual(b.standardKcal, 742)
        XCTAssertEqual(b.extraKcal, 0)
        XCTAssertEqual(b.tefKcal, 74.2, accuracy: 0.001)
        XCTAssertEqual(b.outKcal, 1217 + 74.2 + 300, accuracy: 0.001)
        XCTAssertEqual(b.balance, 742 - 1591.2, accuracy: 0.001)
        XCTAssertTrue(b.hit)
    }

    func testEditsMoveTheStandardAndExtraSegments() {
        // Kefir halved (keeps its slot id), nuts added.
        let day = NutritionDay(day: "d", state: .edited, items: [
            slots[0], NutritionItem(id: "s2", label: "Kefir", minuteOfDay: 1140, recipeId: "kefir", portion: 0.5),
            NutritionItem(id: "x", label: "Snack", minuteOfDay: 1000, recipeId: "nuts")])
        let b = NutritionBalance.make(day: day, standardSlots: slots, recipes: recipes, appleActiveKcal: nil,
                                      strapDayKcal: nil, dayFraction: 1, rmr: 1217, tefPercent: 10, target: -300)
        XCTAssertEqual(b.standardKcal, 552 + 95)
        XCTAssertEqual(b.extraKcal, 145)
        XCTAssertEqual(b.fullStandardKcal, 742)
    }

    func testActiveAveragesAppleWithTheStrapLessRestingSoFar() {
        // Strap whole-day 1,000 at mid-day: 1,000 − 1,217 × 0.5 = 391.5; Apple 300 → average 345.75.
        XCTAssertEqual(NutritionBalance.active(apple: 300, strapDay: 1000, rmr: 1217, dayFraction: 0.5), 345.75, accuracy: 0.001)
        XCTAssertEqual(NutritionBalance.active(apple: nil, strapDay: 500, rmr: 1217, dayFraction: 1), 0)
        XCTAssertEqual(NutritionBalance.active(apple: 220, strapDay: nil, rmr: 1217, dayFraction: 1), 220)
        XCTAssertEqual(NutritionBalance.active(apple: nil, strapDay: nil, rmr: 1217, dayFraction: 1), 0)
    }

    func testAStrapWorkoutCountsItsActivePartWhenTheDayEstimateMissesIt() {
        // 2 Dec 2026: an 80-min lift at ~98 bpm, 511 kcal gross from the strap, while the whole-day estimate
        // (HR gate at 50% of reserve) left ~0 active. Workout active = 511 − 1,217 × 4,800 / 86,400 ≈ 443.4.
        let lift = NutritionBalance.workoutActive([.init(energyKcal: 511, durationS: 4_800)], rmr: 1217)
        XCTAssertEqual(lift, 511 - 1217.0 * 4800 / 86_400, accuracy: 0.001)
        // No Watch: Apple's 7.9 kcal is under a quarter of the strap's, so it is dropped, not averaged in.
        XCTAssertEqual(NutritionBalance.active(apple: 7.9, strapDay: 1088, rmr: 1217, dayFraction: 0.8,
                                               strapWorkoutActive: lift), lift, accuracy: 0.001)
        // Watch worn: Apple (which includes the lift) still averages with the strap.
        XCTAssertEqual(NutritionBalance.active(apple: 900, strapDay: 1088, rmr: 1217, dayFraction: 0.8,
                                               strapWorkoutActive: lift), (900 + lift) / 2, accuracy: 0.001)
        // A quiet morning, both near zero: Apple is never called missing below the floor.
        XCTAssertEqual(NutritionBalance.active(apple: 5, strapDay: 400, rmr: 1217, dayFraction: 0.3), (5 + 34.9) / 2,
                       accuracy: 0.001)
        // The day estimate wins when it is the larger.
        XCTAssertEqual(NutritionBalance.active(apple: nil, strapDay: 2000, rmr: 1217, dayFraction: 1,
                                               strapWorkoutActive: 300), 783, accuracy: 0.001)
        // A workout shorter than nothing's resting burn never goes negative.
        XCTAssertEqual(NutritionBalance.workoutActive([.init(energyKcal: 10, durationS: 3_600)], rmr: 1217), 0)
    }

    func testFoodAddedToAPastDayLandsAtItsEnd() {
        let cal = Calendar.current
        let day = NutritionHistory.date("2026-12-02")!
        // Today: the clock time.
        let tenThirty = cal.date(byAdding: .minute, value: 10 * 60 + 30, to: day)!
        XCTAssertEqual(NutritionDayEditor.addedMinute(day: "2026-12-02", now: tenThirty), 630)
        // 00:40 the next morning, logged on the 2nd: its last minute, after every meal that day.
        let afterMidnight = cal.date(byAdding: .minute, value: 24 * 60 + 40, to: day)!
        XCTAssertEqual(NutritionDayEditor.addedMinute(day: "2026-12-02", now: afterMidnight), 1439)
    }

    func testToGoAndTheTrimSuggestion() {
        let day = NutritionDay(day: "d", state: .standard, items: slots)
        let b = NutritionBalance.make(day: day, standardSlots: slots, recipes: recipes, appleActiveKcal: 0,
                                      strapDayKcal: nil, dayFraction: 0.2, rmr: 600, tefPercent: 10, target: -300)
        // in 742, out 600 + 74.2 → balance +67.8, target −300 → 367.8 to go.
        XCTAssertEqual(b.toGo, 367.8, accuracy: 0.001)
        XCTAssertFalse(b.hit)
        // Need 80: halving kefir (95) is the smallest half that covers it.
        XCTAssertEqual(NutritionBalance.trimSuggestion(items: slots, recipes: recipes, need: 80)?.name, "Kefir smoothie")
        // Need 500: nothing covers it, so the biggest half (lunch, 276).
        XCTAssertEqual(NutritionBalance.trimSuggestion(items: slots, recipes: recipes, need: 500)?.saves, 276)
    }
}

/// nikhil/custom — reading the estimator's reply and the evening top-up order.
final class CustomNutritionEstimatorTests: XCTestCase {
    func testParsesAFencedReplyAndTotalsTheParts() {
        let reply = """
        Here you go:
        ```json
        {"name": "Dal makhani", "serving": "1 bowl (250 g)", "notes": "assumed 1 tbsp butter",
         "parts": [{"name": "Dal", "kcal": 220, "proteinG": "11", "carbsG": 28, "fiberG": 8, "sugarG": 2, "fatG": 6, "satFatG": 2},
                   {"name": "Butter 1 tbsp", "kcal": 102, "proteinG": 0.1, "fatG": 11.5, "satFatG": 7.3, "sodiumMg": 90}]}
        ```
        """
        let e = NutritionEstimator.parse(reply)
        XCTAssertEqual(e?.name, "Dal makhani")
        XCTAssertEqual(e?.parts.count, 2)
        XCTAssertEqual(e?.totals.kcal, 322)
        XCTAssertEqual(e?.totals.proteinG ?? 0, 11.1, accuracy: 0.0001)
        XCTAssertEqual(e?.totals.sodiumMg, 90)
        XCTAssertNil(NutritionEstimator.parse("no json here"))
        XCTAssertNil(NutritionEstimator.parse(#"{"name": "x", "parts": []}"#))
    }

    func testTopUpsFitTheSpareAndFavourProteinAndFibre() {
        func r(_ id: String, _ kcal: Double, _ p: Double, _ f: Double, oneOff: Bool = false) -> NutritionRecipe {
            NutritionRecipe(id: id, name: id, serving: "1", macros: NutritionMacros(kcal: kcal, proteinG: p, fiberG: f),
                            oneOff: oneOff, createdAt: 0, updatedAt: 0)
        }
        let picks = NutritionView.topUps([r("chocolate", 150, 2, 2), r("brownie", 133, 11.3, 4), r("nuts", 145, 5, 2),
                                          r("burger", 600, 40, 5), r("samosa", 140, 3, 2, oneOff: true)], spare: 200)
        XCTAssertEqual(picks.map(\.id), ["brownie", "nuts", "chocolate"])
    }
}

final class CustomNutritionDayKeyTests: XCTestCase {
    func testDayOffsetsCrossMonthsAndYears() {
        XCTAssertEqual(Repository.dayKeys(offset: -1, from: "2026-03-01"), "2026-02-28")
        XCTAssertEqual(Repository.dayKeys(offset: 1, from: "2026-12-31"), "2027-01-01")
        XCTAssertEqual(Repository.dayKeys(from: "2026-10-30", to: "2026-11-02"),
                       ["2026-10-30", "2026-10-31", "2026-11-01", "2026-11-02"])
        XCTAssertEqual(Repository.dayKeys(from: "2026-11-02", to: "2026-11-01"), [])
    }
}

// nikhil/custom — the card's headline / equation and the colour bands it shares with the watch.
final class CustomNutritionEquationTests: XCTestCase {
    func testEquationIncludesPlannedDeficitAndAddsUpAsPrinted() {
        let b = NutritionBalance(standardKcal: 1428.4, extraKcal: 0, fullStandardKcal: 1428.4, rmrKcal: 1217,
                                 tefKcal: 142.84, activeKcal: 353.6, targetBalance: -300)
        let e = b.equation
        XCTAssertEqual(e.total, 1428 + 300 - (1217 + 143 + 354))
        XCTAssertEqual(NutritionTodayCard.equationText(e), "+14 = 1428 (1428 + 0) + 300 − 1714 (1217 + 143 + 354)")
        // A surplus target subtracts.
        var s = b; s.targetBalance = 200
        XCTAssertTrue(NutritionTodayCard.equationText(s.equation).contains(") − 200 − "))
    }

    func testBands() {
        XCTAssertEqual(NutritionBand.of(offPlan: 90, target: -300), .onPlan)
        XCTAssertEqual(NutritionBand.of(offPlan: -100, target: -300), .onPlan)
        XCTAssertEqual(NutritionBand.of(offPlan: 250, target: -300), .near)   // still a deficit, not the plan
        XCTAssertEqual(NutritionBand.of(offPlan: 301, target: -300), .off)    // a real surplus
        XCTAssertEqual(NutritionBand.of(offPlan: -450, target: -300), .off)   // eating far too little
        XCTAssertEqual(NutritionBand.of(offPlan: 150, target: 0), .off)       // no yellow without a deficit
        XCTAssertEqual(NutritionBand.of(offPlan: 700, target: -800), .near)
    }

    func testWatchTransferRationing() {
        let t0 = Date(timeIntervalSince1970: 1_000_000)
        func snap(_ n: Int, day: String = "2026-11-10") -> WatchNutritionSnapshot {
            WatchNutritionSnapshot(day: day, offPlanKcal: n, targetKcal: -300, inKcal: 0, outKcal: 0, asOf: t0)
        }
        let due = WatchNutritionSnapshot.transferDue
        XCTAssertTrue(due(nil, snap(20), t0))
        // Same band, small move: not worth one, however late.
        XCTAssertFalse(due((snap(20), t0), snap(55), t0.addingTimeInterval(3600)))
        // Band change (green to yellow): at once.
        XCTAssertTrue(due((snap(20), t0), snap(150), t0.addingTimeInterval(60)))
        // Same band, big move: only after 30 minutes.
        XCTAssertFalse(due((snap(150), t0), snap(200), t0.addingTimeInterval(600)))
        XCTAssertTrue(due((snap(150), t0), snap(200), t0.addingTimeInterval(1900)))
        XCTAssertTrue(due((snap(20), t0), snap(20, day: "2026-11-11"), t0))
    }
}

// nikhil/custom — the Portion menu's labels.
final class CustomNutritionPortionTests: XCTestCase {
    func testLabels() {
        XCTAssertEqual(NutritionDayEditor.portions.map(NutritionDayEditor.portionLabel), ["⅒", "⅕", "¼", "⅓", "½", "1×", "1½", "2×", "3×"])
        XCTAssertEqual(NutritionDayEditor.portionPrefix(1), "")
        XCTAssertEqual(NutritionDayEditor.portionPrefix(1.0 / 3), "⅓ ")
    }
}

/// nikhil/custom — the macro rings' bands and the "What should I eat?" request and reply.
final class CustomNutritionMacroTests: XCTestCase {
    private let recipes: [String: NutritionRecipe] = [
        "chicken": NutritionRecipe(id: "chicken", name: "Grilled chicken", serving: "150 g",
                                   macros: NutritionMacros(kcal: 240, proteinG: 45, fatG: 5, satFatG: 1.5),
                                   createdAt: 0, updatedAt: 0, lastUsedTs: 10),
        "choc": NutritionRecipe(id: "choc", name: "Dark chocolate 85%", serving: "20 g",
                                macros: NutritionMacros(kcal: 120, proteinG: 2, carbsG: 4, fiberG: 2, sugarG: 3, fatG: 10, satFatG: 6),
                                createdAt: 0, updatedAt: 0, lastUsedTs: 20),
        "old": NutritionRecipe(id: "old", name: "Archived thing", serving: "1", macros: NutritionMacros(kcal: 99),
                               archived: true, createdAt: 0, updatedAt: 0),
    ]

    func testTotalsScaleByPortionAndUnsaturatedIsFatLessSaturated() {
        let items = [NutritionItem(label: "Dinner", minuteOfDay: 1200, recipeId: "chicken", portion: 2),
                     NutritionItem(label: "Treat", minuteOfDay: 1300, recipeId: "choc", portion: 0.5),
                     NutritionItem(label: "Gone", minuteOfDay: nil, recipeId: "missing")]
        let t = NutritionMacro.totals(items, recipes: recipes)
        XCTAssertEqual(t.kcal, 540, accuracy: 0.001)
        XCTAssertEqual(NutritionMacro.protein.grams(t), 91, accuracy: 0.001)
        XCTAssertEqual(NutritionMacro.satFat.grams(t), 6, accuracy: 0.001)
        XCTAssertEqual(NutritionMacro.unsatFat.grams(t), 15 - 6, accuracy: 0.001)
    }

    func testFloorsCapsAndAimsBand() {
        XCTAssertEqual(NutritionMacro.protein.status(139, target: 140), .short)
        XCTAssertEqual(NutritionMacro.protein.status(140, target: 140), .good)
        XCTAssertEqual(NutritionMacro.satFat.status(11, target: 13), .good)
        XCTAssertEqual(NutritionMacro.satFat.status(11.1, target: 13), .near)
        XCTAssertEqual(NutritionMacro.satFat.status(13.1, target: 13), .over)
        XCTAssertEqual(NutritionMacro.carbs.status(100, target: 140), .short)
        XCTAssertEqual(NutritionMacro.carbs.status(150, target: 140), .good)
        XCTAssertEqual(NutritionMacro.carbs.status(175, target: 140), .near)
        XCTAssertEqual(NutritionMacro.carbs.status(190, target: 140), .over)
    }

    func testDefaultsAreTheVaultsTargets() {
        XCTAssertEqual(NutritionMacro.protein.defaultGrams, 140)
        XCTAssertEqual(NutritionMacro.satFat.defaultGrams, 13)
        XCTAssertEqual(NutritionMacro.allCases.map(\.kind), [.floor, .floor, .aim, .cap, .floor, .cap])
    }

    func testPromptCarriesGapsEatenFoodNoteAndOnlyTheActiveLibrary() {
        let items = [NutritionItem(label: "Lunch", minuteOfDay: 780, recipeId: "chicken")]
        var targets: [NutritionMacro: Int] = [:]
        for m in NutritionMacro.allCases { targets[m] = m.defaultGrams }
        let c = NutritionAdvisor.Context(now: Date(timeIntervalSince1970: 1_800_000_000), kcalLeft: 300, inKcal: 1400,
                                         outKcal: 2000, totals: NutritionMacro.totals(items, recipes: recipes),
                                         targets: targets, eaten: items, recipes: recipes, note: "craving sweet")
        let p = NutritionAdvisor.prompt(c)
        XCTAssertTrue(p.contains("kcal left to land on plan: 300"))
        XCTAssertTrue(p.contains("- protein: 45 g, min 140 (95 g to go)"))
        XCTAssertTrue(p.contains("- satFat: 1.5 g, max 13 (12 g left)"))
        XCTAssertTrue(p.contains("- 1× Grilled chicken (240 kcal)"))
        XCTAssertTrue(p.contains("Note from the user: craving sweet"))
        XCTAssertTrue(p.contains("choc | Dark chocolate 85% | 20 g | 120 2.0 4.0 2.0 3.0 10 6.0"))
        XCTAssertFalse(p.contains("Archived thing"))
        // Most recently used first.
        XCTAssertLessThan(p.range(of: "choc |")!.lowerBound, p.range(of: "chicken |")!.lowerBound)
    }

    func testReplyTakesLibraryNumbersSnapsPortionsAndDropsUnknownIds() {
        let reply = """
        Here you go:
        ```json
        {"summary": "Protein is done; 300 kcal left.",
         "suggestions": [
          {"recipeId": "choc", "name": "chocolate", "portion": 0.4, "kcal": 999, "proteinG": 99, "why": "sweet, fits"},
          {"recipeId": "nope", "name": "Oats with milk", "portion": 1, "kcal": 250, "proteinG": 10, "why": "complex carbs"},
          {"recipeId": null, "name": "", "kcal": 1}
         ]}
        ```
        """
        let a = NutritionAdvisor.parse(reply, recipes: recipes)
        XCTAssertEqual(a?.summary, "Protein is done; 300 kcal left.")
        XCTAssertEqual(a?.suggestions.count, 2)
        let choc = a?.suggestions[0]
        XCTAssertEqual(choc?.recipeId, "choc")
        XCTAssertEqual(choc?.name, "Dark chocolate 85%")
        XCTAssertEqual(choc?.portion ?? 0, 1.0 / 3, accuracy: 0.0001)
        XCTAssertEqual(choc?.kcal ?? 0, 40, accuracy: 0.001)
        let oats = a?.suggestions[1]
        XCTAssertNil(oats?.recipeId)
        XCTAssertEqual(oats?.kcal, 250)
        XCTAssertNil(NutritionAdvisor.parse("no json here", recipes: recipes))
    }
}

/// nikhil/custom — the Trends tab's weekly averages and on-target count.
final class CustomNutritionTrendsTests: XCTestCase {
    private func day(_ key: String, balance: Double, today: Bool = false) -> NutritionHistory.Day {
        let b = NutritionBalance(standardKcal: 1500 + balance, extraKcal: 0, fullStandardKcal: 1500, rmrKcal: 1500,
                                 tefKcal: 0, activeKcal: 0, targetBalance: -300)
        return NutritionHistory.Day(day: key, balance: b, macros: .zero, items: [], isToday: today)
    }

    func testWeeksRunMondayToSundayAndLeaveTodayOut() {
        // 2026-11-08 is a Sunday; 9–12 Nov are Mon–Thu, with the 12th still filling.
        let days = [day("2026-11-08", balance: -100), day("2026-11-09", balance: -400),
                    day("2026-11-10", balance: -200), day("2026-11-12", balance: 900, today: true)]
        let weeks = NutritionHistory.weeks(days)
        XCTAssertEqual(weeks.count, 2)
        XCTAssertEqual(weeks[0].start, NutritionHistory.date("2026-11-02"))
        XCTAssertEqual(weeks[0].averageBalance, -100, accuracy: 0.001)
        XCTAssertEqual(weeks[1].start, NutritionHistory.date("2026-11-09"))
        XCTAssertEqual(weeks[1].averageBalance, -300, accuracy: 0.001)
        XCTAssertEqual(weeks[1].totalBalance, -600, accuracy: 0.001)
        XCTAssertEqual(weeks[1].days, 2)
    }

    func testMondayOfASundayIsTheMondayBefore() {
        XCTAssertEqual(NutritionHistory.monday(of: NutritionHistory.date("2026-11-15")!), NutritionHistory.date("2026-11-09"))
        XCTAssertEqual(NutritionHistory.monday(of: NutritionHistory.date("2026-11-09")!), NutritionHistory.date("2026-11-09"))
    }

    func testOnTargetIsUnderOrWithinAHundredOver() {
        XCTAssertTrue(NutritionTrendsView.onTarget(day("d", balance: -900).balance))
        XCTAssertTrue(NutritionTrendsView.onTarget(day("d", balance: -200).balance))
        XCTAssertFalse(NutritionTrendsView.onTarget(day("d", balance: -150).balance))
    }
}

/// nikhil/custom — the Trends cardio zones card: weekly grouping, strength filter, target bands.
final class CustomCardioZonesTests: XCTestCase {
    private func row(_ day: String, hour: Int = 8, sport: String) -> WorkoutRow {
        let start = Int(NutritionHistory.date(day)!.timeIntervalSince1970) + hour * 3600
        return WorkoutRow(startTs: start, endTs: start + 1800, sport: sport, source: "test", durationS: 1800,
                          energyKcal: nil, avgHr: nil, maxHr: nil, strain: nil, distanceM: nil, zonesJSON: nil, notes: nil, steps: nil)
    }

    func testWindowsAreRollingSevenDaysEndingTodayAndCanSkipStrength() async {
        let now = NutritionHistory.date("2026-11-17")!.addingTimeInterval(20 * 3600)   // Tue evening
        let rows = [row("2026-11-11", sport: "Walking"), row("2026-11-17", sport: "Elliptical"),
                    row("2026-11-10", sport: "Walking"), row("2026-11-16", hour: 18, sport: "Strength Training"),
                    row("2026-10-01", sport: "Walking")]
        let weeks = await CardioZones.weeks(rows, count: 3, endDay: now, includeStrength: false) { _ in [1, 30, 2, 0, 0] }
        // Windows of seven days ending with the 17th: 28 Oct–3 Nov, 4–10 Nov, 11–17 Nov.
        XCTAssertEqual(weeks.map(\.start), ["2026-10-28", "2026-11-04", "2026-11-11"].map { NutritionHistory.date($0)! })
        XCTAssertEqual(weeks[2].sessions, 2)   // the 11th and the 17th, not the strength session
        XCTAssertEqual(weeks[2].minutes, [2, 60, 4, 0, 0])
        XCTAssertEqual(weeks[1].sessions, 1)   // the 10th
        XCTAssertEqual(weeks[0].sessions, 0)
        let withStrength = await CardioZones.weeks(rows, count: 3, endDay: now, includeStrength: true) { _ in [0, 10, 0, 0, 0] }
        XCTAssertEqual(withStrength[2].sessions, 3)
        // A window the review stepped back to ends with that day.
        let back = await CardioZones.weeks(rows, count: 1, endDay: NutritionHistory.date("2026-11-10")!, includeStrength: true) { _ in [0, 10, 0, 0, 0] }
        XCTAssertEqual(back.first?.start, NutritionHistory.date("2026-11-04"))
        XCTAssertEqual(back.first?.sessions, 1)
    }

    func testStatusBands() {
        let z2 = CardioZones.Target(low: 150, high: 180)
        XCTAssertEqual(CardioZones.status(120, z2), .short)
        XCTAssertEqual(CardioZones.status(160, z2), .good)
        XCTAssertEqual(CardioZones.status(220, z2), .near)
        XCTAssertEqual(CardioZones.status(240, z2), .over)
        let z5 = CardioZones.Target(low: 0, high: 0)
        XCTAssertEqual(CardioZones.status(0, z5), .good)
        XCTAssertEqual(CardioZones.status(4, z5), .near)
        XCTAssertEqual(CardioZones.status(8, z5), .over)
        XCTAssertEqual(CardioZones.status(30, nil), .none)
    }

    func testTargetsDefaultSaveAndReset() {
        let d = UserDefaults(suiteName: "cardio-zone-test")!
        d.removePersistentDomain(forName: "cardio-zone-test")
        XCTAssertNil(CardioZones.target(1, defaults: d))
        XCTAssertEqual(CardioZones.target(2, defaults: d), .init(low: 150, high: 180))
        CardioZones.save(2, .init(low: 100, high: 90), defaults: d)
        XCTAssertEqual(CardioZones.target(2, defaults: d), .init(low: 100, high: 100))
        CardioZones.save(4, nil, defaults: d)
        XCTAssertNil(CardioZones.target(4, defaults: d))
        CardioZones.resetTargets(defaults: d)
        XCTAssertEqual(CardioZones.target(4, defaults: d), .init(low: 0, high: 5))
    }

    func testStrengthSessionsCountUnlessSwitchedOff() {
        let d = UserDefaults.standard
        let saved = d.object(forKey: CardioZones.includeStrengthKey)
        defer { saved == nil ? d.removeObject(forKey: CardioZones.includeStrengthKey) : d.set(saved, forKey: CardioZones.includeStrengthKey) }
        d.removeObject(forKey: CardioZones.includeStrengthKey)
        XCTAssertTrue(CardioZones.includeStrength)
        d.set(false, forKey: CardioZones.includeStrengthKey)
        XCTAssertFalse(CardioZones.includeStrength)
    }

    func testStrengthSportsAreRecognised() {
        XCTAssertTrue(CardioZones.isStrength("Strength Training"))
        XCTAssertTrue(CardioZones.isStrength("Functional Fitness"))
        XCTAssertFalse(CardioZones.isStrength("Walking"))
        XCTAssertFalse(CardioZones.isStrength("Elliptical"))
    }
}

/// Today's strap day energy is only as fresh as the last scoring pass, so resting burn comes off it up to the
/// newest heart rate that pass read, not up to now.
final class CustomNutritionStrapCoverageTests: XCTestCase {
    private var cal: Calendar {
        var c = Calendar(identifier: .gregorian)
        c.timeZone = TimeZone(secondsFromGMT: 19_800)!
        return c
    }

    func testStaleStrapFigureIsMeasuredToItsLastHeartRate() {
        // 3 Dec 2026 (IST): looked at 17:00, the last pass read heart rate up to 09:00.
        let midnight = cal.startOfDay(for: Date(timeIntervalSince1970: 1_796_300_000))
        let now = midnight.addingTimeInterval(17 * 3600)
        let asOf = Int(midnight.timeIntervalSince1970) + 9 * 3600
        XCTAssertEqual(NutritionHistory.strapCoverage(now: now, asOf: asOf, calendar: cal), 9.0 / 24, accuracy: 1e-9)
        // Measured to the clock, the morning's 700 kcal lost 862 of resting burn and the walk counted half.
        let clock = NutritionBalance.active(apple: 661, strapDay: 700, rmr: 1217, dayFraction: 17.0 / 24)
        let fixed = NutritionBalance.active(apple: 661, strapDay: 700, rmr: 1217, dayFraction: 9.0 / 24)
        XCTAssertEqual(clock, 330.5, accuracy: 0.01)
        XCTAssertGreaterThan(fixed, 450)
    }

    func testNoStampOrYesterdaysStampFallsBackToTheClock() {
        let midnight = cal.startOfDay(for: Date(timeIntervalSince1970: 1_796_300_000))
        let now = midnight.addingTimeInterval(12 * 3600)
        XCTAssertEqual(NutritionHistory.strapCoverage(now: now, asOf: 0, calendar: cal), 0.5, accuracy: 1e-9)
        XCTAssertEqual(NutritionHistory.strapCoverage(now: now, asOf: Int(midnight.timeIntervalSince1970) - 60,
                                                      calendar: cal), 0.5, accuracy: 1e-9)
    }

    func testAStampAheadOfTheClockIsCappedAtNow() {
        let midnight = cal.startOfDay(for: Date(timeIntervalSince1970: 1_796_300_000))
        let now = midnight.addingTimeInterval(6 * 3600)
        XCTAssertEqual(NutritionHistory.strapCoverage(now: now, asOf: Int(now.timeIntervalSince1970) + 600,
                                                      calendar: cal), 0.25, accuracy: 1e-9)
    }
}

/// The last-seven-days line under the week bar: how far above or below the target the week is.
final class CustomNutritionWeekTextTests: XCTestCase {
    func testBehindAheadAndShortHistory() {
        XCTAssertEqual(NutritionTodayCard.weekText(balance: -1650, target: -2100, days: 7),
                       "Last 7 days: 450 above target, to catch up")
        XCTAssertEqual(NutritionTodayCard.weekText(balance: -2400, target: -2100, days: 7),
                       "Last 7 days: 300 below target, room to eat")
        XCTAssertEqual(NutritionTodayCard.weekText(balance: -900, target: -900, days: 3),
                       "Last 3 tracked days: on target")
    }
}

/// A strength session's energy is the lower of what was measured and 4.5 METs over its length.
final class CustomStrengthEnergyTests: XCTestCase {
    private func row(_ sport: String, kcal: Double?, minutes: Int) -> WorkoutRow {
        WorkoutRow(startTs: 1_000_000, endTs: 1_000_000 + minutes * 60, sport: sport, source: "manual",
                   durationS: Double(minutes * 60), energyKcal: kcal, avgHr: 129, maxHr: 166, strain: nil,
                   distanceM: nil, zonesJSON: nil, notes: nil, steps: nil)
    }

    func testLiftIsCappedAtFourAndAHalfMets() {
        // 4 Dec 2026: 115 min at 129 bpm read 1,547 kcal; 4.5 × 67.5 kg × 115/60 h = 582.2.
        let (capped, excess) = StrengthEnergy.capped(row("Strength Training", kcal: 1547, minutes: 115), weightKg: 67.5)
        XCTAssertEqual(capped.energyKcal ?? 0, 582.1875, accuracy: 0.001)
        XCTAssertEqual(excess, 1547 - 582.1875, accuracy: 0.001)
    }

    func testAMeasuredValueUnderTheCapAndCardioAreUntouched() {
        XCTAssertEqual(StrengthEnergy.capped(row("Strength Training", kcal: 300, minutes: 60), weightKg: 67.5).excessKcal, 0)
        XCTAssertEqual(StrengthEnergy.capped(row("Running", kcal: 1500, minutes: 60), weightKg: 67.5).row.energyKcal, 1500)
        XCTAssertNil(StrengthEnergy.capped(row("Strength Training", kcal: nil, minutes: 60), weightKg: 67.5).row.energyKcal)
    }

    func testTheExcessComesOffBothSidesOfTheActiveAverage() {
        // Apple counted a Watch lift's 1,000 kcal; capped it is 400, so Apple's day drops by 600. The strap's
        // day counted its own lift's heart rate the same way.
        let w = NutritionBalance.StrapWorkout(energyKcal: 582, durationS: 6900, excessKcal: 965)
        let b = NutritionBalance.make(day: NutritionDay(day: "2026-12-04", state: .none, items: []), standardSlots: [],
                                      recipes: [:], appleActiveKcal: 1134, strapDayKcal: 3000, dayFraction: 1,
                                      strapWorkouts: [w], appleExcessKcal: 600, rmr: 1217)
        // Apple 534; strap max(3000 − 965 − 1217, 582 − 1217·6900/86400) = 818; average 676.
        XCTAssertEqual(b.activeKcal, (534 + 818) / 2, accuracy: 0.001)
    }
}
