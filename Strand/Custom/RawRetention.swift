import Foundation
import os
import StrandAnalytics
import WhoopProtocol
import WhoopStore

// nikhil/custom — keeps the database at a bounded size. Per-second sensor rows are kept for `keepDays`; older
// days are folded into per-minute summaries (`WhoopStore.archiveRawRange`) and their raw rows deleted. Scores
// for those days are already persisted, so only charts read the summaries.
//
// Why 32 days: the scoring pass reads raw for its last `scoringDayLimit` days plus a 30-hour lookback, and the
// daytime-stress baseline reads 30 days of raw HR. 32 covers both with margin.
//
// iOS only. macOS keeps everything (and its scoring is not clamped), as does the Android twin.
enum RawRetention {
    static let keepDays = 32

    /// The most days a scoring pass may re-derive from raw. Two short of `keepDays`, so a pass (which also
    /// reads 30 h before its oldest day) never reaches an archived day. Without this clamp a full-history pass
    /// would find too few raw samples on an archived day, skip it, and a non-preserving pass would then evict
    /// that day's stored scores as stale.
    static let scoringDayLimit = keepDays - 2

    #if os(iOS)
    static let enabled = true
    #else
    static let enabled = false
    #endif

    /// The scoring window a pass may actually use.
    static func clampScoringDays(_ requested: Int) -> Int {
        enabled ? min(requested, scoringDayLimit) : requested
    }

    /// The start of the local day `keepDays` ago: everything before it gets archived.
    static func horizon(now: Date = Date(), calendar: Calendar = .current) -> Int {
        let today = calendar.startOfDay(for: now)
        let start = calendar.date(byAdding: .day, value: -keepDays, to: today) ?? today.addingTimeInterval(-Double(keepDays) * 86_400)
        return Int(start.timeIntervalSince1970)
    }

    private static let log = Logger(subsystem: "noop", category: "raw-retention")
    private static var running = false

    /// One maintenance pass: rebuild any sensor table still carrying a rowid, archive every whole local day
    /// older than the horizon, then VACUUM if that left a lot of free space. Each step is its own transaction,
    /// so a kill part-way loses nothing and the next pass resumes. Safe to call often; it returns at once
    /// when there's nothing to do.
    @MainActor
    static func run(store: WhoopStore, now: Date = Date()) async {
        guard enabled, !running else { return }
        running = true
        defer { running = false }
        do {
            while let table = try await store.convertNextSensorTableWithoutRowid() {
                log.notice("rebuilt \(table, privacy: .public) WITHOUT ROWID")
            }
            let archived = try await archiveOldDays(store: store, horizon: horizon(now: now))
            if archived > 0 { log.notice("archived \(archived) raw rows older than \(keepDays) days") }
            if try await store.vacuumIfFragmented() { log.notice("vacuumed the database") }
        } catch {
            log.error("raw retention stopped: \(error.localizedDescription, privacy: .public)")
        }
    }

    /// Archives each device's whole local days before `horizon`, oldest first. Returns rows deleted.
    static func archiveOldDays(store: WhoopStore, horizon: Int, calendar: Calendar = .current) async throws -> Int {
        var deleted = 0
        for id in try await store.rawSensorDeviceIds() {
            guard let oldest = try await store.oldestRawSensorTs(deviceId: id), oldest < horizon else { continue }
            var day = calendar.startOfDay(for: Date(timeIntervalSince1970: TimeInterval(oldest)))
            while Int(day.timeIntervalSince1970) < horizon {
                guard let next = calendar.date(byAdding: .day, value: 1, to: day) else { break }
                let from = Int(day.timeIntervalSince1970)
                let to = min(Int(next.timeIntervalSince1970), horizon)
                let rmssd = try await rmssdByMinute(store: store, deviceId: id, from: from, to: to)
                deleted += try await store.archiveRawRange(deviceId: id, from: from, to: to, rmssdByMinute: rmssd)
                day = next
            }
        }
        if deleted > 0 { try await store.markRawPrunedBefore(horizon) }
        return deleted
    }

    /// A 5-minute rMSSD every 5 minutes over `[from, to)`, through the same range and ectopic filtering the
    /// timeline's HRV line uses, keyed by the minute each window ends in.
    private static func rmssdByMinute(store: WhoopStore, deviceId: String, from: Int, to: Int) async throws -> [Int: Double] {
        let rr = try await store.rrIntervals(deviceId: deviceId, from: from, to: to - 1, limit: 400_000)
        var out: [Int: Double] = [:]
        for p in HRVAnalyzer.rollingRmssd(rr: rr, windowSec: 300, stepSec: 300) {
            out[(p.ts / 60) * 60] = p.rmssd
        }
        return out
    }
}
