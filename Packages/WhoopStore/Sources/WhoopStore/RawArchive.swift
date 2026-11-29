import Foundation
import GRDB

// nikhil/custom — bounded raw storage. The per-second sensor tables grow ~30 MB a day and nothing aged them
// out, so the database grew without limit. Three pieces live here:
//
//   1. ARCHIVE: a day older than the retention window is folded into `minuteSummary` (one row per minute:
//      HR avg/min/max, motion, skin temp, step counter, sleep state, and a 5-minute rMSSD the app computes)
//      and its per-second rows are deleted. `rawArchiveState.prunedBefore` records how far that has gone.
//      Scores for archived days are already persisted (dailyMetric / sleepSession / metricSeries), so only
//      charts read the summaries.
//   2. WITHOUT ROWID: each sensor table is rebuilt clustered on its primary key, which drops the separate
//      (deviceId, ts) autoindex that duplicated every key (~40 % of the file). Done one table per call, off
//      the launch path, because a whole-database migration at open could outrun the iOS launch watchdog.
//   3. INSERT REVISIONS: `analysisFingerprint` used each table's MAX(rowid) as an insert frontier. A
//      WITHOUT ROWID table has no rowid, so an AFTER INSERT trigger bumps a per-stream counter instead.
//      Inserts use ON CONFLICT DO NOTHING, so the trigger fires exactly when the rowid frontier would move.
//
// iOS-only fork behaviour: the Android twin has none of this.

/// One archived minute of a strap's sensor streams (see `WhoopStore.archiveRawRange`).
public struct MinuteSummary: Equatable, Sendable {
    /// Start of the minute (unix seconds, a multiple of 60).
    public let ts: Int
    public let hrAvg: Double?
    public let hrMin: Int?
    public let hrMax: Int?
    /// Per-second HR readings the minute was built from (0 when it had none).
    public let hrCount: Int
    /// RMS magnitude of the gravity vector over the minute (≈1 g at rest).
    public let motion: Double?
    /// Mean raw skin-temperature reading, in the strap's own units (convert like a raw sample).
    public let skinTempRaw: Double?
    /// The step counter at the minute's last reading.
    public let stepCounter: Int?
    /// The band sleep state at the minute's last reading.
    public let sleepState: Int?
    /// rMSSD (ms) of the trailing 5-minute window that ends in this minute, when the app could compute one.
    public let rmssd: Double?

    public init(ts: Int, hrAvg: Double?, hrMin: Int?, hrMax: Int?, hrCount: Int, motion: Double?,
                skinTempRaw: Double?, stepCounter: Int?, sleepState: Int?, rmssd: Double?) {
        self.ts = ts
        self.hrAvg = hrAvg
        self.hrMin = hrMin
        self.hrMax = hrMax
        self.hrCount = hrCount
        self.motion = motion
        self.skinTempRaw = skinTempRaw
        self.stepCounter = stepCounter
        self.sleepState = sleepState
        self.rmssd = rmssd
    }
}

extension WhoopStore {
    /// The per-second sensor tables that get archived and rebuilt WITHOUT ROWID.
    public static let rawSensorTables = ["hrSample", "rrInterval", "gravitySample", "skinTempSample",
                                         "stepSample", "sleepStateSample"]

    /// Fingerprint key for each table whose insert frontier `analysisFingerprint` tracks.
    static let streamRevisionKeys: [(table: String, key: String)] = [
        ("rrInterval", "r"), ("gravitySample", "g"), ("sleepStateSample", "s"),
        ("skinTempSample", "t"), ("stepSample", "z"),
    ]

    /// Creates the per-stream insert counters' triggers. Idempotent; also re-run after a table rebuild,
    /// since dropping a table drops its triggers (the rebuild recreates them from the schema anyway).
    static func installStreamRevisionTriggers(_ db: Database) throws {
        for (table, key) in streamRevisionKeys {
            try db.execute(sql: """
                CREATE TRIGGER IF NOT EXISTS "streamRevision_\(table)" AFTER INSERT ON "\(table)"
                BEGIN
                  INSERT INTO streamRevision (name, n) VALUES ('\(key)', 1)
                  ON CONFLICT(name) DO UPDATE SET n = n + 1;
                END
                """)
        }
    }

    /// Schema for the archive (migration `v48-raw-archive`).
    static func createRawArchiveSchema(_ db: Database) throws {
        try db.execute(sql: """
            CREATE TABLE minuteSummary (
              deviceId TEXT NOT NULL,
              ts INTEGER NOT NULL,
              hrAvg REAL,
              hrMin INTEGER,
              hrMax INTEGER,
              hrCount INTEGER NOT NULL DEFAULT 0,
              motion REAL,
              skinTempRaw REAL,
              stepCounter INTEGER,
              sleepState INTEGER,
              rmssd REAL,
              PRIMARY KEY (deviceId, ts)
            ) WITHOUT ROWID
            """)
        try db.execute(sql: "CREATE TABLE rawArchiveState (key TEXT PRIMARY KEY NOT NULL, value INTEGER NOT NULL)")
        try db.execute(sql: "CREATE TABLE streamRevision (name TEXT PRIMARY KEY NOT NULL, n INTEGER NOT NULL)")
        try installStreamRevisionTriggers(db)
    }

    // MARK: - Reads

    /// Archived minutes for `deviceId` whose start falls in `[from, to]`, ascending.
    public func minuteSummaries(deviceId: String, from: Int, to: Int) async throws -> [MinuteSummary] {
        try syncRead { db in
            try Row.fetchAll(db, sql: """
                SELECT ts, hrAvg, hrMin, hrMax, hrCount, motion, skinTempRaw, stepCounter, sleepState, rmssd
                FROM minuteSummary WHERE deviceId = ? AND ts >= ? AND ts <= ? ORDER BY ts
                """, arguments: [deviceId, from, to])
                .map { r in
                    MinuteSummary(ts: r["ts"], hrAvg: r["hrAvg"], hrMin: r["hrMin"], hrMax: r["hrMax"],
                                  hrCount: r["hrCount"], motion: r["motion"], skinTempRaw: r["skinTempRaw"],
                                  stepCounter: r["stepCounter"], sleepState: r["sleepState"], rmssd: r["rmssd"])
                }
        }
    }

    /// Everything before this instant (unix seconds) has had its per-second rows archived; nil if nothing has.
    public func rawPrunedBefore() async throws -> Int? {
        try syncRead { db in
            try Int.fetchOne(db, sql: "SELECT value FROM rawArchiveState WHERE key = 'prunedBefore'")
        }
    }

    /// Every device id holding per-second sensor rows. Walks each table's (deviceId, …) key with one
    /// index seek per id, so it never scans the millions of rows underneath.
    public func rawSensorDeviceIds() async throws -> [String] {
        try syncRead { db in
            var ids = Set<String>()
            for table in Self.rawSensorTables {
                var last = ""
                while let next = try String.fetchOne(db, sql: "SELECT MIN(deviceId) FROM \"\(table)\" WHERE deviceId > ?",
                                                     arguments: [last]) {
                    ids.insert(next)
                    last = next
                }
            }
            return ids.sorted()
        }
    }

    /// The oldest per-second sensor timestamp held for `deviceId`, across every sensor table.
    public func oldestRawSensorTs(deviceId: String) async throws -> Int? {
        try syncRead { db in
            try Self.rawSensorTables.compactMap { table in
                try Int.fetchOne(db, sql: "SELECT MIN(ts) FROM \"\(table)\" WHERE deviceId = ?", arguments: [deviceId])
            }.min()
        }
    }

    // MARK: - Archive

    /// Folds `deviceId`'s per-second rows in `[from, to)` into `minuteSummary` and deletes them (including
    /// the PPG-derived HR rows that stand in for missing seconds), in ONE transaction, so a kill mid-way
    /// leaves the range either fully raw or fully archived. `rmssdByMinute` carries the app's windowed rMSSD
    /// (the store has no HRV filter of its own). A minute that was already archived keeps its values and
    /// only fills gaps, which covers a late offload of rows older than the horizon. Returns rows deleted.
    @discardableResult
    public func archiveRawRange(deviceId: String, from: Int, to: Int,
                                rmssdByMinute: [Int: Double]) async throws -> Int {
        guard to > from else { return 0 }
        return try syncWriteImmediate { db in
            var rows: [Int: (hrAvg: Double?, hrMin: Int?, hrMax: Int?, hrCount: Int, motion: Double?,
                             skin: Double?, steps: Int?, sleep: Int?, rmssd: Double?)] = [:]
            func touch(_ m: Int) {
                if rows[m] == nil { rows[m] = (nil, nil, nil, 0, nil, nil, nil, nil, nil) }
            }
            let args: StatementArguments = [deviceId, from, to]
            // HR: measured seconds, plus PPG estimates only where no measured second exists (the same
            // anti-join every HR read uses), so a minute is never double-counted.
            for r in try Row.fetchAll(db, sql: """
                SELECT (ts / 60) * 60 AS m, AVG(bpm) AS a, MIN(bpm) AS lo, MAX(bpm) AS hi, COUNT(*) AS n FROM (
                    SELECT ts, bpm FROM hrSample WHERE deviceId = ? AND ts >= ? AND ts < ?
                    UNION ALL
                    SELECT p.ts, p.bpm FROM ppgHrSample p
                    WHERE p.deviceId = ? AND p.ts >= ? AND p.ts < ?
                      AND NOT EXISTS (SELECT 1 FROM hrSample h WHERE h.deviceId = p.deviceId AND h.ts = p.ts)
                ) GROUP BY ts / 60
                """, arguments: [deviceId, from, to, deviceId, from, to]) {
                let m: Int = r["m"]
                touch(m)
                let lo: Double = r["lo"], hi: Double = r["hi"]
                rows[m]!.hrAvg = r["a"]
                rows[m]!.hrMin = Int(lo.rounded())
                rows[m]!.hrMax = Int(hi.rounded())
                rows[m]!.hrCount = r["n"]
            }
            // Motion as the RMS magnitude: SQLite's math functions are not guaranteed on iOS, so the mean
            // squared magnitude is aggregated here and rooted in Swift.
            for r in try Row.fetchAll(db, sql: """
                SELECT (ts / 60) * 60 AS m, AVG(x * x + y * y + z * z) AS sq FROM gravitySample
                WHERE deviceId = ? AND ts >= ? AND ts < ? GROUP BY ts / 60
                """, arguments: args) {
                let m: Int = r["m"]
                let sq: Double = r["sq"]
                touch(m)
                rows[m]!.motion = sq.squareRoot()
            }
            for r in try Row.fetchAll(db, sql: """
                SELECT (ts / 60) * 60 AS m, AVG(raw) AS v FROM skinTempSample
                WHERE deviceId = ? AND ts >= ? AND ts < ? GROUP BY ts / 60
                """, arguments: args) {
                let m: Int = r["m"]
                touch(m)
                rows[m]!.skin = r["v"]
            }
            // The step counter and the sleep state are taken at each minute's last reading (SQLite's
            // bare-column rule returns the row that supplied MAX(ts)).
            for r in try Row.fetchAll(db, sql: """
                SELECT (ts / 60) * 60 AS m, counter, MAX(ts) FROM stepSample
                WHERE deviceId = ? AND ts >= ? AND ts < ? GROUP BY ts / 60
                """, arguments: args) {
                let m: Int = r["m"]
                touch(m)
                rows[m]!.steps = r["counter"]
            }
            for r in try Row.fetchAll(db, sql: """
                SELECT (ts / 60) * 60 AS m, state, MAX(ts) FROM sleepStateSample
                WHERE deviceId = ? AND ts >= ? AND ts < ? GROUP BY ts / 60
                """, arguments: args) {
                let m: Int = r["m"]
                touch(m)
                rows[m]!.sleep = r["state"]
            }
            for (m, v) in rmssdByMinute where m >= from && m < to {
                touch(m)
                rows[m]!.rmssd = v
            }

            let insert = try db.cachedStatement(sql: """
                INSERT INTO minuteSummary
                  (deviceId, ts, hrAvg, hrMin, hrMax, hrCount, motion, skinTempRaw, stepCounter, sleepState, rmssd)
                VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                ON CONFLICT(deviceId, ts) DO UPDATE SET
                  hrAvg = CASE WHEN minuteSummary.hrCount > 0 THEN minuteSummary.hrAvg ELSE excluded.hrAvg END,
                  hrMin = CASE WHEN minuteSummary.hrCount > 0 THEN minuteSummary.hrMin ELSE excluded.hrMin END,
                  hrMax = CASE WHEN minuteSummary.hrCount > 0 THEN minuteSummary.hrMax ELSE excluded.hrMax END,
                  hrCount = MAX(minuteSummary.hrCount, excluded.hrCount),
                  motion = COALESCE(minuteSummary.motion, excluded.motion),
                  skinTempRaw = COALESCE(minuteSummary.skinTempRaw, excluded.skinTempRaw),
                  stepCounter = COALESCE(minuteSummary.stepCounter, excluded.stepCounter),
                  sleepState = COALESCE(minuteSummary.sleepState, excluded.sleepState),
                  rmssd = COALESCE(minuteSummary.rmssd, excluded.rmssd)
                """)
            for (m, v) in rows {
                try insert.execute(arguments: [deviceId, m, v.hrAvg, v.hrMin, v.hrMax, v.hrCount, v.motion,
                                               v.skin, v.steps, v.sleep, v.rmssd])
            }

            var deleted = 0
            for table in Self.rawSensorTables + ["ppgHrSample"] {
                try db.execute(sql: "DELETE FROM \"\(table)\" WHERE deviceId = ? AND ts >= ? AND ts < ?", arguments: args)
                deleted += db.changesCount
            }
            return deleted
        }
    }

    /// Records that everything before `ts` has been archived. Only ever moves forward.
    public func markRawPrunedBefore(_ ts: Int) async throws {
        try syncWriteImmediate { db in
            try db.execute(sql: """
                INSERT INTO rawArchiveState (key, value) VALUES ('prunedBefore', ?)
                ON CONFLICT(key) DO UPDATE SET value = MAX(value, excluded.value)
                """, arguments: [ts])
        }
    }

    // MARK: - WITHOUT ROWID rebuild

    /// Rebuilds the next sensor table that still has a rowid as a WITHOUT ROWID table clustered on its
    /// primary key. Returns the table rebuilt, or nil once every sensor table is converted.
    ///
    /// The app holds TWO connection pools on this file (the BLE backfill's and the repository's), and a
    /// write on one waits at most 5 s for the other's lock before failing (a failed offload write holds
    /// its ack and stalls that session's history). So no step here holds the write lock for long:
    ///   1. Create the empty WITHOUT ROWID twin, plus mirror triggers on the original that copy every
    ///      insert / update / delete made while the copy runs.
    ///   2. Copy the existing rows across in `chunkRows`-sized transactions, in rowid order.
    ///   3. Swap: drop the original (its mirror triggers go with it), rename the twin, and recreate the
    ///      original's indexes and triggers from the schema.
    /// A kill at any point leaves the original intact and still authoritative; the next call removes the
    /// partial twin and its triggers and starts that table again. The twin is created from the table's
    /// own current CREATE statement, so columns added by later migrations carry over.
    public func convertNextSensorTableWithoutRowid(chunkRows: Int = 100_000) async throws -> String? {
        guard let table = try syncRead({ db in try Self.nextTableWithRowid(db) }) else { return nil }
        let quoted = "\"\(table)\""
        let temp = "\"\(table)_norowid\""

        // 1. Twin + mirror triggers (removing whatever an interrupted run left behind first).
        let extras: [String] = try syncWriteImmediate { db in
            try Self.dropConversionLeftovers(db, table: table)
            guard let create = try String.fetchOne(db, sql: "SELECT sql FROM sqlite_master WHERE type = 'table' AND name = ?",
                                                   arguments: [table]),
                  let nameRange = create.range(of: quoted) else {
                throw DatabaseError(message: "unexpected CREATE statement for \(table)")
            }
            let extras = try String.fetchAll(db, sql: """
                SELECT sql FROM sqlite_master
                WHERE tbl_name = ? AND type IN ('index', 'trigger') AND sql IS NOT NULL
                """, arguments: [table])
            try db.execute(sql: create.replacingCharacters(in: nameRange, with: temp) + " WITHOUT ROWID")

            let info = try Row.fetchAll(db, sql: "SELECT name, pk FROM pragma_table_info(?)", arguments: [table])
            let cols = info.map { "\"\($0["name"] as String)\"" }
            let pkCols = info.filter { ($0["pk"] as Int) > 0 }
                .sorted { ($0["pk"] as Int) < ($1["pk"] as Int) }
                .map { "\"\($0["name"] as String)\"" }
            let colList = cols.joined(separator: ", ")
            let newVals = cols.map { "NEW.\($0)" }.joined(separator: ", ")
            let matchOld = pkCols.map { "\($0) = OLD.\($0)" }.joined(separator: " AND ")
            let prefix = Self.mirrorTriggerPrefix(table)
            try db.execute(sql: """
                CREATE TRIGGER "\(prefix)insert" AFTER INSERT ON \(quoted) BEGIN
                  INSERT OR REPLACE INTO \(temp) (\(colList)) VALUES (\(newVals));
                END
                """)
            try db.execute(sql: """
                CREATE TRIGGER "\(prefix)update" AFTER UPDATE ON \(quoted) BEGIN
                  DELETE FROM \(temp) WHERE \(matchOld);
                  INSERT OR REPLACE INTO \(temp) (\(colList)) VALUES (\(newVals));
                END
                """)
            try db.execute(sql: """
                CREATE TRIGGER "\(prefix)delete" AFTER DELETE ON \(quoted) BEGIN
                  DELETE FROM \(temp) WHERE \(matchOld);
                END
                """)
            return extras
        }

        // 2. Existing rows, a chunk per transaction. Rows written meanwhile reach the twin through the
        //    mirror triggers; one that a later chunk copies again is the same row, so OR IGNORE keeps it.
        var after: Int64 = 0
        while true {
            let next: Int64? = try syncWriteImmediate { db in
                guard let last = try Int64.fetchOne(db, sql: """
                    SELECT MAX(rowid) FROM (SELECT rowid FROM \(quoted) WHERE rowid > ? ORDER BY rowid LIMIT ?)
                    """, arguments: [after, chunkRows]) else { return nil }
                try db.execute(sql: "INSERT OR IGNORE INTO \(temp) SELECT * FROM \(quoted) WHERE rowid > ? AND rowid <= ?",
                               arguments: [after, last])
                return last
            }
            guard let next else { break }
            after = next
        }

        // 3. Swap.
        try syncWriteImmediate { db in
            try db.execute(sql: "DROP TABLE \(quoted)")
            try db.execute(sql: "ALTER TABLE \(temp) RENAME TO \(quoted)")
            for sql in extras { try db.execute(sql: sql) }
            try Self.installStreamRevisionTriggers(db)
        }
        return table
    }

    private static func mirrorTriggerPrefix(_ table: String) -> String { "norowidMirror_\(table)_" }

    private static func nextTableWithRowid(_ db: Database) throws -> String? {
        for table in rawSensorTables {
            guard let create = try String.fetchOne(db, sql: "SELECT sql FROM sqlite_master WHERE type = 'table' AND name = ?",
                                                   arguments: [table]) else { continue }
            if !create.uppercased().contains("WITHOUT ROWID") { return table }
        }
        return nil
    }

    /// The mirror triggers must go before the twin they write into, or the next insert into the original
    /// would fail on a missing table.
    private static func dropConversionLeftovers(_ db: Database, table: String) throws {
        let prefix = mirrorTriggerPrefix(table)
        for suffix in ["insert", "update", "delete"] {
            try db.execute(sql: "DROP TRIGGER IF EXISTS \"\(prefix)\(suffix)\"")
        }
        try db.execute(sql: "DROP TABLE IF EXISTS \"\(table)_norowid\"")
    }

    /// VACUUMs the file when at least `minFreeFraction` of its pages are free (after the rebuild, or a
    /// first archive of a long history), so the file and its backups actually shrink. Steady-state
    /// archiving frees about a day's pages that the next day's inserts reuse, so this rarely fires again.
    /// Returns whether it ran.
    @discardableResult
    public func vacuumIfFragmented(minFreeFraction: Double = 0.2) async throws -> Bool {
        let (free, total) = try syncRead { db in
            (try Int.fetchOne(db, sql: "PRAGMA freelist_count") ?? 0,
             try Int.fetchOne(db, sql: "PRAGMA page_count") ?? 0)
        }
        guard total > 0, Double(free) / Double(total) >= minFreeFraction else { return false }
        try syncVacuum()
        return true
    }

    /// `syncWrite`, but in a `BEGIN IMMEDIATE` transaction. GRDB pools default to DEFERRED, and the app holds
    /// two pools on this file: a deferred transaction that reads before it writes fails at once with
    /// SQLITE_BUSY (no busy wait) when the other pool committed in between. IMMEDIATE takes the write lock
    /// up front, so it waits out the busy timeout instead. Non-async on purpose, like `syncWrite`.
    func syncWriteImmediate<T>(_ block: (Database) throws -> T) throws -> T {
        try dbWriter.writeWithoutTransaction { db in
            var result: T?
            try db.inTransaction(.immediate) {
                result = try block(db)
                return .commit
            }
            return result!
        }
    }

    /// Non-async on purpose, like `syncWrite`: it makes overload resolution pick GRDB's synchronous API.
    private func syncVacuum() throws {
        try dbWriter.writeWithoutTransaction { db in try db.execute(sql: "VACUUM") }
    }
}
