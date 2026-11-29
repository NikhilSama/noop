import XCTest
import GRDB
import WhoopProtocol
@testable import WhoopStore

// nikhil/custom — bounded raw storage (RawArchive.swift): archive to minutes, read archived minutes back
// through the HR chart/stat reads, and the WITHOUT ROWID rebuild with its trigger-kept insert frontier.
final class CustomRawArchiveTests: XCTestCase {
    private let t0 = 1_800_000_000 - (1_800_000_000 % 60)   // a minute boundary

    /// Two minutes of every sensor at 1 Hz from `t0`, plus one HR second just after them.
    private func seed(_ store: WhoopStore, device: String = "dev1") async throws {
        var s = Streams()
        for i in 0..<120 {
            let ts = t0 + i
            s.hr.append(HRSample(ts: ts, bpm: i < 60 ? 60 + (i % 3) : 80))
            s.gravity.append(GravitySample(ts: ts, x: 0, y: 0.6, z: 0.8))
            s.skinTemp.append(SkinTempSample(ts: ts, raw: i < 60 ? 3300 : 3400))
            s.steps.append(StepSample(ts: ts, counter: 1000 + i))
            s.sleepState.append(SleepStateSample(ts: ts, state: i < 90 ? 1 : 2))
            s.rr.append(RRInterval(ts: ts, rrMs: 800 + (i % 2) * 20))
        }
        s.hr.append(HRSample(ts: t0 + 120, bpm: 99))
        try await store.upsertDevice(id: device, mac: nil, name: nil)
        _ = try await store.insert(s, deviceId: device)
    }

    func testArchiveFoldsMinutesAndDeletesOnlyTheRange() async throws {
        let store = try await WhoopStore.inMemory()
        try await seed(store)
        let deleted = try await store.archiveRawRange(deviceId: "dev1", from: t0, to: t0 + 120,
                                                      rmssdByMinute: [t0: 42.5])
        XCTAssertEqual(deleted, 120 * 6)

        let minutes = try await store.minuteSummaries(deviceId: "dev1", from: t0, to: t0 + 600)
        XCTAssertEqual(minutes.map(\.ts), [t0, t0 + 60])
        let first = minutes[0], second = minutes[1]
        XCTAssertEqual(first.hrAvg ?? 0, 61, accuracy: 0.001)      // 60, 61, 62 repeating
        XCTAssertEqual(first.hrMin, 60)
        XCTAssertEqual(first.hrMax, 62)
        XCTAssertEqual(first.hrCount, 60)
        XCTAssertEqual(first.motion ?? 0, 1, accuracy: 0.0001)      // |(0, 0.6, 0.8)| = 1 g
        XCTAssertEqual(first.skinTempRaw ?? 0, 3300, accuracy: 0.001)
        XCTAssertEqual(first.stepCounter, 1059)                     // the minute's last reading
        XCTAssertEqual(first.sleepState, 1)
        XCTAssertEqual(first.rmssd ?? 0, 42.5, accuracy: 0.001)
        XCTAssertEqual(second.hrAvg ?? 0, 80, accuracy: 0.001)
        XCTAssertEqual(second.stepCounter, 1119)
        XCTAssertEqual(second.sleepState, 2)
        XCTAssertNil(second.rmssd)

        // The range is gone; the second after it is untouched.
        let hr = try await store.hrSamples(deviceId: "dev1", from: t0, to: t0 + 1000, limit: 1000)
        XCTAssertEqual(hr.map(\.ts), [t0 + 120])
        let gravity = try await store.gravitySamples(deviceId: "dev1", from: t0, to: t0 + 1000, limit: 1000)
        XCTAssertTrue(gravity.isEmpty)
    }

    func testArchivedMinutesFeedHrBucketsAndWindowStats() async throws {
        let store = try await WhoopStore.inMemory()
        try await seed(store)
        let rawBuckets = try await store.hrBuckets(deviceId: "dev1", from: t0, to: t0 + 119, bucketSeconds: 300)
        let rawStats = try await store.hrWindowStats(primaryId: "dev1", secondaryId: "dev1", from: t0, to: t0 + 119)
        try await store.archiveRawRange(deviceId: "dev1", from: t0, to: t0 + 120, rmssdByMinute: [:])

        let buckets = try await store.hrBuckets(deviceId: "dev1", from: t0, to: t0 + 119, bucketSeconds: 300)
        XCTAssertEqual(buckets.count, 1)
        XCTAssertEqual(buckets[0].bpm, rawBuckets[0].bpm, accuracy: 0.001)   // equal-weight minutes here
        XCTAssertEqual(buckets[0].minBpm, 60)
        XCTAssertEqual(buckets[0].maxBpm, 80)

        let stats = try await store.hrWindowStats(primaryId: "dev1", secondaryId: "dev1", from: t0, to: t0 + 119)
        XCTAssertEqual(stats.n, rawStats.n)
        XCTAssertEqual(stats.avg ?? 0, rawStats.avg ?? -1, accuracy: 0.001)
        XCTAssertEqual(stats.max, rawStats.max)

        // A window spanning archived minutes and a live second combines both, weighted by seconds.
        let mixed = try await store.hrWindowStats(primaryId: "dev1", secondaryId: "dev1", from: t0, to: t0 + 120)
        XCTAssertEqual(mixed.n, 121)
        XCTAssertEqual(mixed.max, 99)
        let expected: Double = (61.0 * 60.0 + 80.0 * 60.0 + 99.0) / 121.0
        XCTAssertEqual(mixed.avg ?? 0, expected, accuracy: 0.001)
    }

    func testReArchivingAMinuteKeepsItsValuesAndFillsGaps() async throws {
        let store = try await WhoopStore.inMemory()
        try await seed(store)
        try await store.archiveRawRange(deviceId: "dev1", from: t0, to: t0 + 60, rmssdByMinute: [:])
        // A late offload brings back one second of the archived minute.
        var late = Streams()
        late.hr.append(HRSample(ts: t0 + 5, bpm: 150))
        _ = try await store.insert(late, deviceId: "dev1")
        try await store.archiveRawRange(deviceId: "dev1", from: t0, to: t0 + 60, rmssdByMinute: [t0: 30])
        let m = try await store.minuteSummaries(deviceId: "dev1", from: t0, to: t0)
        XCTAssertEqual(m.first?.hrMax, 62)
        XCTAssertEqual(m.first?.hrCount, 60)
        XCTAssertEqual(m.first?.rmssd ?? 0, 30, accuracy: 0.001)
    }

    func testPrunedBeforeOnlyMovesForward() async throws {
        let store = try await WhoopStore.inMemory()
        let none = try await store.rawPrunedBefore()
        XCTAssertNil(none)
        try await store.markRawPrunedBefore(500)
        try await store.markRawPrunedBefore(300)
        let marked = try await store.rawPrunedBefore()
        XCTAssertEqual(marked, 500)
    }

    func testDeviceIdsAndOldestTs() async throws {
        let store = try await WhoopStore.inMemory()
        try await seed(store, device: "b")
        try await seed(store, device: "a")
        let ids = try await store.rawSensorDeviceIds()
        XCTAssertEqual(ids, ["a", "b"])
        let oldest = try await store.oldestRawSensorTs(deviceId: "a")
        XCTAssertEqual(oldest, t0)
    }

    func testWithoutRowidRebuildKeepsRowsIndexesAndInsertFrontier() async throws {
        let store = try await WhoopStore.inMemory()
        try await seed(store)
        let before = try await store.analysisFingerprint()

        var converted: [String] = []
        // A tiny chunk forces many copy transactions per table.
        while let t = try await store.convertNextSensorTableWithoutRowid(chunkRows: 7) { converted.append(t) }
        XCTAssertEqual(converted, WhoopStore.rawSensorTables)
        let again = try await store.convertNextSensorTableWithoutRowid()
        XCTAssertNil(again)

        let schema = try await store.registryWriter.read { db in
            try Row.fetchAll(db, sql: "SELECT type, name, sql FROM sqlite_master")
        }
        for table in WhoopStore.rawSensorTables {
            let sql: String? = schema.first { $0["type"] == "table" && $0["name"] == table }?["sql"]
            XCTAssertTrue(sql?.contains("WITHOUT ROWID") ?? false, table)
            XCTAssertFalse(schema.contains { ($0["name"] as String?) == "sqlite_autoindex_\(table)_1" }, table)
        }
        XCTAssertTrue(schema.contains { ($0["name"] as String?) == "rrInterval_source_suspect" })
        for (table, _) in WhoopStore.streamRevisionKeys {
            XCTAssertTrue(schema.contains { ($0["name"] as String?) == "streamRevision_\(table)" }, table)
        }

        let hr = try await store.hrSamples(deviceId: "dev1", from: t0, to: t0 + 1000, limit: 1000)
        XCTAssertEqual(hr.count, 121)
        let rr = try await store.rrIntervals(deviceId: "dev1", from: t0, to: t0 + 1000, limit: 1000)
        XCTAssertEqual(rr.count, 120)
        let unchanged = try await store.analysisFingerprint()
        XCTAssertEqual(unchanged, before)

        // A duplicate insert moves nothing; a new row moves the frontier, as MAX(rowid) used to.
        var dup = Streams()
        dup.gravity.append(GravitySample(ts: t0, x: 0, y: 0.6, z: 0.8))
        _ = try await store.insert(dup, deviceId: "dev1")
        let afterDup = try await store.analysisFingerprint()
        XCTAssertEqual(afterDup, before)
        var fresh = Streams()
        fresh.gravity.append(GravitySample(ts: t0 - 3600, x: 0, y: 0, z: 1))   // an OLD backfill
        _ = try await store.insert(fresh, deviceId: "dev1")
        let afterFresh = try await store.analysisFingerprint()
        XCTAssertNotEqual(afterFresh, before)

        // Archive still works on the rebuilt tables.
        let deleted = try await store.archiveRawRange(deviceId: "dev1", from: t0, to: t0 + 60, rmssdByMinute: [:])
        XCTAssertEqual(deleted, 60 * 6)   // the duplicate was never stored; the backfill is outside the range
    }

    func testRebuildRecoversFromAnInterruptedRun() async throws {
        let store = try await WhoopStore.inMemory()
        try await seed(store)
        // What a kill after step 1 leaves: a partial twin and a mirror trigger writing into it.
        try await store.registryWriter.write { db in
            try db.execute(sql: """
                CREATE TABLE "hrSample_norowid" ("deviceId" TEXT NOT NULL, "ts" INTEGER NOT NULL,
                  "bpm" INTEGER NOT NULL, "synced" INTEGER NOT NULL DEFAULT 0, PRIMARY KEY ("deviceId", "ts")) WITHOUT ROWID
                """)
            try db.execute(sql: """
                CREATE TRIGGER "norowidMirror_hrSample_insert" AFTER INSERT ON "hrSample" BEGIN
                  INSERT OR REPLACE INTO "hrSample_norowid" (deviceId, ts, bpm, synced)
                  VALUES (NEW.deviceId, NEW.ts, NEW.bpm, NEW.synced);
                END
                """)
            try db.execute(sql: "INSERT INTO hrSample_norowid (deviceId, ts, bpm) VALUES ('dev1', 1, 1)")
        }
        let first = try await store.convertNextSensorTableWithoutRowid(chunkRows: 50)
        XCTAssertEqual(first, "hrSample")
        let hr = try await store.hrSamples(deviceId: "dev1", from: 0, to: t0 + 1000, limit: 1000)
        XCTAssertEqual(hr.count, 121)                 // the stray partial row is gone
        XCTAssertEqual(hr.first?.ts, t0)
        let leftovers = try await store.registryWriter.read { db in
            try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM sqlite_master WHERE name LIKE '%norowid%'") ?? -1
        }
        XCTAssertEqual(leftovers, 0)
    }

    /// Two pools on one file, as in the app: one rebuilds in small chunks while the other keeps writing.
    /// Every row written by either survives, whichever way the two interleave.
    func testRebuildKeepsRowsWrittenThroughAnotherConnection() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let path = dir.appendingPathComponent("db.sqlite").path
        let a = try await WhoopStore(path: path)
        let b = try await WhoopStore(path: path)
        var bulk = Streams()
        for i in 0..<20_000 { bulk.gravity.append(GravitySample(ts: t0 + i, x: 0, y: 0, z: 1)) }
        try await a.upsertDevice(id: "dev1", mac: nil, name: nil)
        _ = try await a.insert(bulk, deviceId: "dev1")

        async let writes: Void = {
            for i in 0..<200 {
                var s = Streams()
                s.gravity.append(GravitySample(ts: t0 - 1 - i, x: 1, y: 0, z: 0))   // older than the bulk
                s.gravity.append(GravitySample(ts: t0 + 20_000 + i, x: 1, y: 0, z: 0))
                _ = try await b.insert(s, deviceId: "dev1")
            }
        }()
        while try await a.convertNextSensorTableWithoutRowid(chunkRows: 500) != nil {}
        try await writes

        let rows = try await a.gravitySamples(deviceId: "dev1", from: 0, to: Int.max, limit: 100_000)
        XCTAssertEqual(rows.count, 20_000 + 400)
    }
}
