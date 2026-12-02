import XCTest
@testable import StrandAnalytics

/// `SleepStageTotals.editTwinStarts`: an edited sleep row is paired with its re-detected night by overlap
/// when the detected onset has drifted, so the edit is substituted instead of counted beside it.
/// The Kotlin twin's test (`SleepEditTwinTest`) pins the same cases and outputs.
final class SleepEditTwinTests: XCTestCase {

    func testExactStartKeepsItsKey() {
        XCTAssertEqual(SleepStageTotals.editTwinStarts(edits: [(1000, 5000)], detected: [(1000, 5000)]),
                       [1000: 1000])
    }

    func testDriftedOnsetPairsByOverlap() {
        // Edited against a detection that started at 3_520; this pass re-detected the night from -6_000.
        XCTAssertEqual(SleepStageTotals.editTwinStarts(edits: [(3_520, 34_195)], detected: [(-6_000, 34_195)]),
                       [3_520: -6_000])
    }

    func testNoOverlapStaysManual() {
        // A hand-logged afternoon nap next to an overnight block: it has no twin.
        XCTAssertEqual(SleepStageTotals.editTwinStarts(edits: [(50_000, 53_000)], detected: [(0, 30_000)]),
                       [50_000: 50_000])
    }

    func testLargestOverlapWinsAndEachBlockIsClaimedOnce() {
        let r = SleepStageTotals.editTwinStarts(
            edits: [(100, 1_000), (900, 2_000)],
            detected: [(0, 950), (950, 2_100)])
        // 100–1000 overlaps 0–950 by 850 and 950–2100 by 50 → the first; 900–2000 then takes the second.
        XCTAssertEqual(r, [100: 0, 900: 950])
    }

    func testExactMatchClaimsBeforeAnOverlapCan() {
        let r = SleepStageTotals.editTwinStarts(
            edits: [(0, 3_000), (500, 2_500)],
            detected: [(500, 2_500)])
        // The exact twin keeps 500; the other edit's only overlap is claimed, so it stays manual.
        XCTAssertEqual(r, [500: 500, 0: 0])
    }

    /// Rashmi, night ending 1 Dec 2026 (IST): edited to 1:20 → 9:29 (≈ 467 min asleep). The pass that
    /// wrote the day re-detected the night from 22:20, so the edit (keyed by the old 00:58:40 detection)
    /// counted as a separate block and the longer re-detection set the day to 597 min. Re-keyed onto its
    /// twin, the edit is substituted and the day reads the corrected night.
    func testDriftedRedetectionNoLongerOverridesTheEdit() throws {
        let tz = 19_800                                      // IST
        let base = 1_796_000_000
        let redetectedStart = base, editKey = base + 9_640, end = base + 40_000
        let redetected = #"{"awake":73,"light":253,"deep":130,"rem":214}"#    // 597 asleep
        let edited = #"{"awake":22,"light":190,"deep":103,"rem":174}"#        // 467 asleep
        let twins = SleepStageTotals.editTwinStarts(edits: [(editKey, end)], detected: [(redetectedStart, end)])
        let key = try XCTUnwrap(twins[editKey])
        XCTAssertEqual(key, redetectedStart)

        let fixed = try XCTUnwrap(SleepStageTotals.dailyAggregateHonoringEdits(
            detected: [(startTs: redetectedStart, stagesJSON: redetected)],
            edited: [key: edited], manual: [],
            onsetByStart: [redetectedStart: base + 11_000], offsetSec: tz))
        XCTAssertTrue(fixed.editApplied)
        XCTAssertEqual(fixed.sleep.totalSleepMin, 467, accuracy: 0.001)

        // The old exact-key path: the edit rides as a manual block and the re-detection wins.
        let old = try XCTUnwrap(SleepStageTotals.dailyAggregateHonoringEdits(
            detected: [(startTs: redetectedStart, stagesJSON: redetected)],
            edited: [editKey: edited], manual: [(startTs: editKey, stagesJSON: edited)],
            onsetByStart: [redetectedStart: redetectedStart, editKey: base + 11_000], offsetSec: tz))
        XCTAssertEqual(old.sleep.totalSleepMin, 597, accuracy: 0.001)
    }
}
