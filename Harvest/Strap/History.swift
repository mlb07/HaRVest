import Foundation
import SQLite3

struct HeartBucket: Identifiable {
    let time: Date
    let minimum: Int
    let maximum: Int
    let samples: Int
    let intervals: Int
    let bpmSum: Int
    var id: Date { time }

    static func average(_ buckets: [Self]) -> Int? {
        let samples = buckets.reduce(0) { $0 + $1.samples }
        guard samples > 0 else { return nil }
        let total = buckets.reduce(0) { $0 + $1.bpmSum }
        return Int((Double(total) / Double(samples)).rounded())
    }
}

struct HeartDay: Identifiable {
    let day: Date
    let average: Int
    let minimum: Int
    let maximum: Int
    let samples: Int
    let intervals: Int
    let minutesWithData: Int
    var id: Date { day }
}

struct StrapConnectionEvent: Identifiable, Equatable {
    enum Kind: String {
        case connected, disconnected, reconnected, readingsResumed, heartStreamRestart

        var title: String {
            switch self {
            case .connected: "Strap connected"
            case .disconnected: "Strap disconnected"
            case .reconnected: "Strap reconnected"
            case .readingsResumed: "Heart readings resumed"
            case .heartStreamRestart: "Heart stream restart requested"
            }
        }
    }

    var id = UUID()
    let strap: UUID
    let time: Date
    let kind: Kind
    var detail: String?
}

enum LiveSensorSample {
    case heart(HeartReading, observed: Date, deduplicate: Bool, background: Bool? = nil,
               protectedDataUnavailable: Bool? = nil)
    case motion(MotionReading)
    case r10Counter(R10StepCounterSample, strap: UUID, observed: Date)
    case connection(StrapConnectionEvent)

    var observed: Date {
        switch self {
        case let .heart(_, time, _, _, _): time
        case let .motion(reading): reading.time
        case let .r10Counter(_, _, time): time
        case let .connection(event): event.time
        }
    }
}

/// Normally drains with every Bluetooth delivery. If the database briefly
/// becomes unavailable, keep the readings in order for the next delivery.
struct LiveSampleBuffer {
    private(set) var pending: [LiveSensorSample] = []
    private(set) var dropped = 0

    mutating func append(_ sample: LiveSensorSample) {
        if pending.count >= 1_200 {
            pending.removeFirst()
            dropped += 1
        }
        pending.append(sample)
    }

    mutating func flush(to history: HeartHistory) throws {
        try history.saveLiveSamples(pending)
        pending.removeAll(keepingCapacity: true)
    }
}

/// Keeps data saved before the app was renamed. The old folder is used where it is,
/// so the health database never has to move.
enum StoredData {
    static let prefix = "harvest."
    static let pairedIDKey = "harvest.pairedStrapID"
    static let pairedNameKey = "harvest.pairedStrapName"

    static func folder(in support: URL) -> URL {
        if let earlier = LegacyNames.folder.map({ support.appendingPathComponent($0, isDirectory: true) }),
           FileManager.default.fileExists(atPath: earlier.path) { return earlier }
        return support.appendingPathComponent("Harvest", isDirectory: true)
    }

    /// Copies settings to their new names once, without replacing anything already set.
    static func adoptEarlierSettings(_ defaults: UserDefaults) {
        if let earlierPrefix = LegacyNames.settingsPrefix {
            for (key, value) in defaults.dictionaryRepresentation() where key.hasPrefix(earlierPrefix) {
                let renamed = prefix + key.dropFirst(earlierPrefix.count)
                if defaults.object(forKey: renamed) == nil { defaults.set(value, forKey: renamed) }
            }
        }
        // The strap's ID and name belong together, so an old name never joins a newer ID.
        if let oldID = LegacyNames.pairedStrapID, defaults.object(forKey: pairedIDKey) == nil,
           let id = defaults.string(forKey: oldID) {
            if let oldName = LegacyNames.pairedStrapName, let name = defaults.string(forKey: oldName),
               defaults.object(forKey: pairedNameKey) == nil {
                defaults.set(name, forKey: pairedNameKey)
            }
            defaults.set(id, forKey: pairedIDKey)
        }
    }

    /// Clears the old names too, so a forgotten strap isn't copied back at the next launch.
    static func forgetPairedStrap(_ defaults: UserDefaults) {
        for key in [pairedIDKey, pairedNameKey, LegacyNames.pairedStrapID, LegacyNames.pairedStrapName] {
            if let key { defaults.removeObject(forKey: key) }
        }
    }
}

final class HeartHistory {
    private let db: OpaquePointer
    private let insert: OpaquePointer

    init(directory: URL? = nil) throws {
        var directory = try directory ?? StoredData.folder(in: FileManager.default.url(
            for: .applicationSupportDirectory, in: .userDomainMask,
            appropriateFor: nil, create: true
        ))
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        #if os(iOS)
        if try directory.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup != true {
            var values = URLResourceValues()
            values.isExcludedFromBackup = true
            try directory.setResourceValues(values)
        }
        try Self.protectForOvernightAccess(directory)
        try Self.protectStoreFiles(in: directory)
        #endif
        let databaseURL = directory.appendingPathComponent("heart.sqlite")
        var opened: OpaquePointer?
        let status = sqlite3_open_v2(databaseURL.path, &opened,
                                    SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX, nil)
        guard status == SQLITE_OK, let opened else {
            if let opened { sqlite3_close(opened) }
            throw CocoaError(.fileWriteUnknown)
        }
        sqlite3_busy_timeout(opened, 1500)
        let statement: OpaquePointer
        do {
            try Self.execute(opened, """
                PRAGMA journal_mode=WAL;
                PRAGMA synchronous=FULL;
                CREATE TABLE IF NOT EXISTS readings (
                    id INTEGER PRIMARY KEY,
                    observed REAL NOT NULL,
                    bpm INTEGER NOT NULL CHECK (bpm BETWEEN 1 AND 240),
                    rr_count INTEGER NOT NULL,
                    rr_ms TEXT NOT NULL,
                    device_observed REAL,
                    source TEXT NOT NULL DEFAULT 'legacy', background INTEGER,
                    protected_data_unavailable INTEGER
                );
                CREATE INDEX IF NOT EXISTS readings_observed ON readings(observed);
                CREATE TABLE IF NOT EXISTS strap_connections (
                    id TEXT PRIMARY KEY NOT NULL, strap TEXT NOT NULL, observed REAL NOT NULL,
                    kind TEXT NOT NULL, detail TEXT
                );
                CREATE INDEX IF NOT EXISTS strap_connections_time ON strap_connections(observed DESC);
                CREATE INDEX IF NOT EXISTS strap_connections_by_strap ON strap_connections(strap, observed DESC);
                CREATE TABLE IF NOT EXISTS strap_battery (
                    strap TEXT NOT NULL, observed REAL NOT NULL, percent INTEGER NOT NULL CHECK (percent BETWEEN 0 AND 100),
                    PRIMARY KEY (strap, observed)
                ) WITHOUT ROWID;
                CREATE TABLE IF NOT EXISTS strap_history (
                    strap TEXT NOT NULL, frame BLOB NOT NULL, observed REAL, bpm INTEGER,
                    rr_count INTEGER NOT NULL, rr_ms TEXT NOT NULL,
                    PRIMARY KEY (strap, frame)
                ) WITHOUT ROWID;
                CREATE INDEX IF NOT EXISTS strap_history_observed ON strap_history(observed)
                    WHERE bpm IS NOT NULL;
                CREATE TABLE IF NOT EXISTS straps (id INTEGER PRIMARY KEY, strap TEXT NOT NULL UNIQUE);
                CREATE TABLE IF NOT EXISTS strap_records (
                    observed REAL NOT NULL, strap INTEGER NOT NULL, checksum INTEGER NOT NULL,
                    bpm INTEGER, rr_ms TEXT NOT NULL, axis BLOB,
                    PRIMARY KEY (observed, strap)
                ) WITHOUT ROWID;
                CREATE TABLE IF NOT EXISTS strap_record_packs (
                    id INTEGER PRIMARY KEY, strap INTEGER NOT NULL, first REAL NOT NULL, last REAL NOT NULL,
                    records BLOB NOT NULL
                );
                CREATE INDEX IF NOT EXISTS strap_record_packs_time ON strap_record_packs(last, first);
                CREATE TABLE IF NOT EXISTS motion_readings (
                    observed REAL NOT NULL, activity REAL NOT NULL, impact REAL, rotation REAL, cadence REAL,
                    acceleration_change REAL
                );
                CREATE INDEX IF NOT EXISTS motion_time ON motion_readings(observed);
                CREATE TABLE IF NOT EXISTS strap_motion (
                    strap TEXT NOT NULL, observed REAL NOT NULL, x REAL NOT NULL, y REAL NOT NULL, z REAL NOT NULL,
                    PRIMARY KEY (strap, observed)
                ) WITHOUT ROWID;
                CREATE INDEX IF NOT EXISTS strap_motion_time ON strap_motion(observed);
                CREATE TABLE IF NOT EXISTS skin_temperature (
                    strap TEXT NOT NULL, minute INTEGER NOT NULL, total REAL NOT NULL, samples INTEGER NOT NULL,
                    PRIMARY KEY (strap, minute)
                ) WITHOUT ROWID;
                CREATE TABLE IF NOT EXISTS strap_r10_counters (
                    strap TEXT NOT NULL, device_observed REAL NOT NULL, frame_sequence INTEGER NOT NULL,
                    observed REAL NOT NULL, raw_counter INTEGER NOT NULL,
                    PRIMARY KEY (strap, device_observed, frame_sequence)
                ) WITHOUT ROWID;
                CREATE TABLE IF NOT EXISTS sleep_nights (
                    window_end REAL PRIMARY KEY, onset REAL NOT NULL, wake REAL NOT NULL,
                    asleep INTEGER NOT NULL, awake INTEGER NOT NULL, unknown INTEGER NOT NULL,
                    uncertain_timing INTEGER NOT NULL DEFAULT 0, detail BLOB
                );
                CREATE TABLE IF NOT EXISTS app_records (
                    key TEXT PRIMARY KEY, payload BLOB NOT NULL
                ) WITHOUT ROWID;
                CREATE TABLE IF NOT EXISTS sleep_need_comparisons (
                    window_end REAL NOT NULL, model_version INTEGER NOT NULL, payload BLOB NOT NULL,
                    PRIMARY KEY (window_end, model_version)
                ) WITHOUT ROWID;
                CREATE TABLE IF NOT EXISTS sleep_edits (
                    window_end REAL PRIMARY KEY, started REAL NOT NULL, ended REAL NOT NULL CHECK (ended > started)
                );
                CREATE TABLE IF NOT EXISTS sleep_naps (
                    started REAL PRIMARY KEY, ended REAL NOT NULL, asleep INTEGER NOT NULL,
                    status INTEGER NOT NULL DEFAULT 0, CHECK (ended > started)
                );
                CREATE TABLE IF NOT EXISTS vital_signals (
                    kind TEXT NOT NULL, observed REAL NOT NULL, token TEXT NOT NULL, frame BLOB NOT NULL,
                    PRIMARY KEY (kind, token, observed)
                );
                CREATE INDEX IF NOT EXISTS vitals_observed ON vital_signals(kind, observed DESC);
                CREATE TABLE IF NOT EXISTS breathing_estimates (
                    observed REAL PRIMARY KEY, rate REAL NOT NULL, duration REAL NOT NULL
                );
                CREATE TABLE IF NOT EXISTS recovery_sleep (
                    window_end REAL PRIMARY KEY, minutes REAL NOT NULL
                );
                CREATE TABLE IF NOT EXISTS recovery_nights (
                    window_end REAL PRIMARY KEY, hrv REAL NOT NULL, resting_hr REAL NOT NULL,
                    minutes INTEGER NOT NULL, hrv_windows INTEGER NOT NULL,
                    score REAL NOT NULL, historical_baseline INTEGER NOT NULL
                );
                CREATE TABLE IF NOT EXISTS hrv_nights (
                    window_end REAL PRIMARY KEY, milliseconds REAL NOT NULL, usable_windows INTEGER NOT NULL
                );
                CREATE TABLE IF NOT EXISTS rides (
                    id INTEGER PRIMARY KEY, started REAL NOT NULL, ended REAL,
                    resting_bpm INTEGER, maximum_bpm INTEGER,
                    activity_kind TEXT NOT NULL DEFAULT 'cycling', activity_name TEXT,
                    records_route INTEGER NOT NULL DEFAULT 0, detection_status INTEGER NOT NULL DEFAULT 0,
                    CHECK (ended IS NULL OR ended >= started)
                );
                CREATE UNIQUE INDEX IF NOT EXISTS rides_one_active ON rides((1)) WHERE ended IS NULL;
                CREATE INDEX IF NOT EXISTS rides_time ON rides(started);
                CREATE TABLE IF NOT EXISTS workout_gps (
                    workout_id INTEGER NOT NULL, observed REAL NOT NULL, latitude REAL NOT NULL,
                    longitude REAL NOT NULL, accuracy REAL NOT NULL,
                    PRIMARY KEY (workout_id, observed)
                ) WITHOUT ROWID;
                """)
            try Self.migrate(opened)
            try Self.execute(opened, """
                CREATE INDEX IF NOT EXISTS readings_device_observed ON readings(device_observed);
                """)
            // The strap measures every 0.96 s. A stored record within half a second of a
            // live one is the same moment, and using both would count its beats twice.
            try Self.replaceView("merged_heart_readings", in: opened, with: """
                CREATE VIEW merged_heart_readings AS
                    SELECT observed, bpm, rr_count, rr_ms, device_observed FROM readings
                    UNION ALL
                    SELECT observed, bpm, rr_count, rr_ms, observed FROM strap_history AS stored
                    WHERE bpm IS NOT NULL AND NOT EXISTS (
                        SELECT 1 FROM readings AS live
                        WHERE live.device_observed BETWEEN stored.observed - 0.5 AND stored.observed + 0.5
                    )
                    UNION ALL
                    SELECT observed, bpm,
                           CASE rr_ms WHEN '' THEN 0 ELSE 1 + length(rr_ms) - length(replace(rr_ms, ',', '')) END,
                           rr_ms, observed
                    FROM strap_records AS stored
                    WHERE bpm IS NOT NULL AND NOT EXISTS (
                        SELECT 1 FROM readings AS live
                        WHERE live.device_observed BETWEEN stored.observed - 0.5 AND stored.observed + 0.5
                    )
                """)
            #if os(iOS)
            try Self.protectStoreFiles(in: directory)
            #endif
            statement = try Self.prepare(opened, """
                INSERT INTO readings (observed, bpm, rr_count, rr_ms, device_observed, source, background,
                                      protected_data_unavailable)
                SELECT ?, ?, ?, ?, ?, ?, ?, ? WHERE ? = 0 OR NOT EXISTS (
                    SELECT 1 FROM readings WHERE device_observed = ?
                )
                """)
        } catch {
            sqlite3_close(opened)
            throw error
        }
        db = opened
        insert = statement
    }

    deinit {
        sqlite3_finalize(insert)
        sqlite3_close(db)
    }

    func add(_ reading: HeartReading, at time: Date = Date(), deduplicate: Bool = false,
             background: Bool? = nil, protectedDataUnavailable: Bool? = nil) throws {
        defer { sqlite3_reset(insert) }
        let text = reading.intervals.map { String($0) }.joined(separator: ",")
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        sqlite3_bind_double(insert, 1, time.timeIntervalSince1970)
        sqlite3_bind_int(insert, 2, Int32(reading.bpm))
        sqlite3_bind_int(insert, 3, Int32(reading.intervals.filter { (250...2500).contains($0) }.count))
        sqlite3_bind_text(insert, 4, text, -1, transient)
        if let deviceTime = reading.deviceTime { sqlite3_bind_double(insert, 5, deviceTime) }
        else { sqlite3_bind_null(insert, 5) }
        sqlite3_bind_text(insert, 6, reading.source.rawValue, -1, transient)
        if let background { sqlite3_bind_int(insert, 7, background ? 1 : 0) }
        else { sqlite3_bind_null(insert, 7) }
        if let protectedDataUnavailable { sqlite3_bind_int(insert, 8, protectedDataUnavailable ? 1 : 0) }
        else { sqlite3_bind_null(insert, 8) }
        sqlite3_bind_int(insert, 9, deduplicate ? 1 : 0)
        if let deviceTime = reading.deviceTime { sqlite3_bind_double(insert, 10, deviceTime) }
        else { sqlite3_bind_null(insert, 10) }
        guard sqlite3_step(insert) == SQLITE_DONE else { throw Self.error(db) }
    }

    func saveLiveSamples(_ samples: [LiveSensorSample]) throws {
        let retryingBatch = samples.count > 1
        if retryingBatch { try Self.execute(db, "BEGIN IMMEDIATE") }
        do {
            for sample in samples {
                switch sample {
                case let .heart(reading, observed, deduplicate, background, protectedDataUnavailable):
                    try add(reading, at: observed, deduplicate: deduplicate, background: background,
                            protectedDataUnavailable: protectedDataUnavailable)
                case let .motion(reading):
                    try saveMotion(reading)
                case let .r10Counter(reading, strap, observed):
                    try saveR10Counter(reading, strap: strap, observed: observed)
                case let .connection(event):
                    try saveConnectionEvent(event)
                }
            }
            if retryingBatch { try Self.execute(db, "COMMIT") }
        } catch {
            if retryingBatch { try? Self.execute(db, "ROLLBACK") }
            throw error
        }
    }

    func connectionEvents(for strap: UUID? = nil, limit: Int = 40) throws -> [StrapConnectionEvent] {
        let query = try Self.prepare(db, """
            SELECT id, strap, observed, kind, detail FROM strap_connections
            WHERE ?1 IS NULL OR strap = ?1 ORDER BY observed DESC, rowid DESC LIMIT ?2
            """)
        defer { sqlite3_finalize(query) }
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        if let strap { sqlite3_bind_text(query, 1, strap.uuidString, -1, transient) }
        sqlite3_bind_int(query, 2, Int32(limit))
        var result: [StrapConnectionEvent] = []
        var step = sqlite3_step(query)
        while step == SQLITE_ROW {
            if let id = sqlite3_column_text(query, 0).flatMap({ UUID(uuidString: String(cString: $0)) }),
               let strap = sqlite3_column_text(query, 1).flatMap({ UUID(uuidString: String(cString: $0)) }),
               let kind = sqlite3_column_text(query, 3).flatMap({ StrapConnectionEvent.Kind(rawValue: String(cString: $0)) }) {
                result.append(StrapConnectionEvent(id: id, strap: strap,
                    time: Date(timeIntervalSince1970: sqlite3_column_double(query, 2)), kind: kind,
                    detail: sqlite3_column_text(query, 4).map { String(cString: $0) }))
            }
            step = sqlite3_step(query)
        }
        guard step == SQLITE_DONE else { throw Self.error(db) }
        return result
    }

    private func saveConnectionEvent(_ event: StrapConnectionEvent) throws {
        let query = try Self.prepare(db, """
            INSERT INTO strap_connections (id, strap, observed, kind, detail) VALUES (?, ?, ?, ?, ?)
            ON CONFLICT(id) DO NOTHING
            """)
        defer { sqlite3_finalize(query) }
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        sqlite3_bind_text(query, 1, event.id.uuidString, -1, transient)
        sqlite3_bind_text(query, 2, event.strap.uuidString, -1, transient)
        sqlite3_bind_double(query, 3, event.time.timeIntervalSince1970)
        sqlite3_bind_text(query, 4, event.kind.rawValue, -1, transient)
        if let detail = event.detail { sqlite3_bind_text(query, 5, detail, -1, transient) }
        guard sqlite3_step(query) == SQLITE_DONE else { throw Self.error(db) }
    }

    /// Keeps every change in level, and an unchanged level every ten minutes at most.
    func saveBattery(_ reading: StrapBatteryReading, strap: UUID) throws {
        let query = try Self.prepare(db, """
            INSERT OR REPLACE INTO strap_battery (strap, observed, percent) SELECT ?1, ?2, ?3
            WHERE NOT EXISTS (SELECT 1 FROM (
                SELECT observed, percent FROM strap_battery WHERE strap = ?1 AND observed <= ?2 ORDER BY observed DESC LIMIT 1
            ) WHERE percent = ?3 AND observed > ?2 - 600)
            """)
        defer { sqlite3_finalize(query) }
        sqlite3_bind_text(query, 1, strap.uuidString, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
        sqlite3_bind_double(query, 2, reading.checkedAt.timeIntervalSince1970)
        sqlite3_bind_int(query, 3, Int32(reading.percent))
        guard sqlite3_step(query) == SQLITE_DONE else { throw Self.error(db) }
    }

    func batteryReadings(for strap: UUID, since start: Date) throws -> [StrapBatteryReading] {
        let query = try Self.prepare(db, """
            SELECT observed, percent FROM strap_battery WHERE strap = ? AND observed >= ? ORDER BY observed
            """)
        defer { sqlite3_finalize(query) }
        sqlite3_bind_text(query, 1, strap.uuidString, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
        sqlite3_bind_double(query, 2, start.timeIntervalSince1970)
        var result: [StrapBatteryReading] = []
        var step = sqlite3_step(query)
        while step == SQLITE_ROW {
            result.append(.init(percent: Int(sqlite3_column_int(query, 1)),
                                checkedAt: Date(timeIntervalSince1970: sqlite3_column_double(query, 0))))
            step = sqlite3_step(query)
        }
        guard step == SQLITE_DONE else { throw Self.error(db) }
        return result
    }

    #if os(iOS)
    private static func protectStoreFiles(in directory: URL) throws {
        for name in ["heart.sqlite", "heart.sqlite-wal", "heart.sqlite-shm", "heart.sqlite-journal"] {
            let url = directory.appendingPathComponent(name)
            do { try protectForOvernightAccess(url) }
            catch CocoaError.fileNoSuchFile { continue }
            catch CocoaError.fileReadNoSuchFile { continue }
        }
    }

    private static func protectForOvernightAccess(_ url: URL) throws {
        let files = FileManager.default
        let desired = FileProtectionType.completeUntilFirstUserAuthentication
        let attributes = try files.attributesOfItem(atPath: url.path)
        let value = attributes[.protectionKey]
        let protection = (value as? FileProtectionType)?.rawValue ?? (value as? String)
        if protection != desired.rawValue {
            try files.setAttributes([.protectionKey: desired], ofItemAtPath: url.path)
        }
    }
    #endif

    /// Commits the original packets, including unfamiliar layouts and logs,
    /// in the same fully durable transaction as their decoded heart readings.
    func saveHistoryBatch(_ batch: StrapHistoryBatch, strap: UUID) throws -> Int {
        var motionCount = 0
        return try saveHistoryBatch(batch, strap: strap, importedMotion: &motionCount)
    }

    func saveHistoryBatch(_ batch: StrapHistoryBatch, strap: UUID,
                          importedMotion: inout Int) throws -> Int {
        let packets = batch.frames + (batch.end.map { [$0] } ?? [])
        guard !packets.isEmpty else { return 0 }
        let insert = try Self.prepare(db, """
            INSERT INTO strap_records (observed, strap, checksum, bpm, rr_ms, axis)
            VALUES (?, ?, ?, ?, ?, ?) ON CONFLICT (observed, strap) DO NOTHING
            """)
        defer { sqlite3_finalize(insert) }
        let saved = try Self.prepare(db, "SELECT checksum FROM strap_records WHERE observed = ? AND strap = ?")
        defer { sqlite3_finalize(saved) }
        let other = try Self.prepare(db, """
            INSERT INTO strap_history (strap, frame, rr_count, rr_ms) VALUES (?, ?, 0, '') ON CONFLICT (strap, frame) DO NOTHING
            """)
        defer { sqlite3_finalize(other) }
        let warmth = try Self.prepare(db, """
            INSERT INTO skin_temperature (strap, minute, total, samples) VALUES (?, ?, ?, 1)
            ON CONFLICT (strap, minute) DO UPDATE SET total = total + excluded.total, samples = samples + 1
            """)
        defer { sqlite3_finalize(warmth) }
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        try Self.execute(db, "BEGIN IMMEDIATE")
        do {
            let number = try strapNumber(strap)
            var imported = 0
            var motionCount = 0
            var new: [Int: [(time: Double, frame: Data)]] = [:]
            /// Events, logs and records the app can't read are kept whole.
            func keepWhole(_ packet: Data) throws {
                sqlite3_bind_text(other, 1, strap.uuidString, -1, transient)
                _ = packet.withUnsafeBytes { sqlite3_bind_blob(other, 2, $0.baseAddress, Int32($0.count), transient) }
                guard sqlite3_step(other) == SQLITE_DONE else { throw Self.error(db) }
                sqlite3_reset(other)
            }
            for packet in packets {
                let heart = StoredHistoryReading(packet), motion = StoredHistoryMotion(packet)
                guard let time = heart?.time ?? motion?.time else {
                    try keepWhole(packet)
                    continue
                }
                let checksum = Self.checksum(packet)
                sqlite3_bind_double(insert, 1, time)
                sqlite3_bind_int64(insert, 2, number)
                sqlite3_bind_int64(insert, 3, checksum)
                if let heart {
                    sqlite3_bind_int(insert, 4, Int32(heart.heart.bpm))
                } else {
                    sqlite3_bind_null(insert, 4)
                }
                sqlite3_bind_text(insert, 5, (heart?.heart.intervals ?? []).map { String(Int($0)) }.joined(separator: ","),
                                  -1, transient)
                if let axis = motion?.axis {
                    let values = [Float(axis.x), Float(axis.y), Float(axis.z)]
                    _ = values.withUnsafeBytes { sqlite3_bind_blob(insert, 6, $0.baseAddress, Int32($0.count), transient) }
                } else {
                    sqlite3_bind_null(insert, 6)
                }
                guard sqlite3_step(insert) == SQLITE_DONE else { throw Self.error(db) }
                let isNew = sqlite3_changes(db) > 0
                sqlite3_reset(insert)
                // The strap can send a batch again. Count each record once, but keep a
                // different record that claims the same time.
                guard isNew else {
                    sqlite3_bind_double(saved, 1, time)
                    sqlite3_bind_int64(saved, 2, number)
                    guard sqlite3_step(saved) == SQLITE_ROW else { throw Self.error(db) }
                    let same = sqlite3_column_int64(saved, 0) == checksum
                    sqlite3_reset(saved)
                    if !same { try keepWhole(packet) }
                    continue
                }
                new[packet.count, default: []].append((time, packet))
                if heart != nil { imported += 1 }
                if motion != nil { motionCount += 1 }
                if let skin = StoredSkinTemperature(packet) {
                    sqlite3_bind_text(warmth, 1, strap.uuidString, -1, transient)
                    sqlite3_bind_int64(warmth, 2, Int64(skin.time / 60))
                    sqlite3_bind_double(warmth, 3, skin.celsius)
                    guard sqlite3_step(warmth) == SQLITE_DONE else { throw Self.error(db) }
                    sqlite3_reset(warmth)
                }
            }
            for records in new.values {
                guard let packed = FramePacking.pack(records: records.map(\.frame)) else {
                    for record in records { try keepWhole(record.frame) }
                    continue
                }
                let pack = try Self.prepare(db, """
                    INSERT INTO strap_record_packs (strap, first, last, records) VALUES (?, ?, ?, ?)
                    """)
                defer { sqlite3_finalize(pack) }
                sqlite3_bind_int64(pack, 1, number)
                sqlite3_bind_double(pack, 2, records.map(\.time).min()!)
                sqlite3_bind_double(pack, 3, records.map(\.time).max()!)
                _ = packed.withUnsafeBytes { sqlite3_bind_blob(pack, 4, $0.baseAddress, Int32($0.count), transient) }
                guard sqlite3_step(pack) == SQLITE_DONE else { throw Self.error(db) }
            }
            try Self.execute(db, "COMMIT")
            importedMotion += motionCount
            return imported
        } catch {
            for statement in [insert, saved, other, warmth] { sqlite3_reset(statement) }
            try? Self.execute(db, "ROLLBACK")
            throw error
        }
    }

    /// A short number for each strap, so a million rows don't repeat its long ID.
    private func strapNumber(_ strap: UUID) throws -> Int64 {
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        for sql in ["INSERT OR IGNORE INTO straps (strap) VALUES (?)", "SELECT id FROM straps WHERE strap = ?"] {
            let query = try Self.prepare(db, sql)
            defer { sqlite3_finalize(query) }
            sqlite3_bind_text(query, 1, strap.uuidString, -1, transient)
            switch sqlite3_step(query) {
            case SQLITE_ROW: return sqlite3_column_int64(query, 0)
            case SQLITE_DONE: continue
            default: throw Self.error(db)
            }
        }
        throw Self.error(db)
    }

    /// Tells apart two records with the same time (FNV-1a).
    private static func checksum(_ frame: Data) -> Int64 {
        Int64(frame.reduce(UInt32(2_166_136_261)) { ($0 ^ UInt32($1)) &* 16_777_619 })
    }

    /// The strap's stored records exactly as sent, for anything the app learns to read later.
    func storedRecords(in window: DateInterval) throws -> [Data] {
        let query = try Self.prepare(db, """
            SELECT records FROM strap_record_packs WHERE last >= ? AND first < ? ORDER BY first
            """)
        defer { sqlite3_finalize(query) }
        sqlite3_bind_double(query, 1, window.start.timeIntervalSince1970)
        sqlite3_bind_double(query, 2, window.end.timeIntervalSince1970)
        var found: [Data] = []
        var step = sqlite3_step(query)
        while step == SQLITE_ROW {
            let packed = Data(UnsafeRawBufferPointer(start: sqlite3_column_blob(query, 0), count: Int(sqlite3_column_bytes(query, 0))))
            guard let records = FramePacking.unpackRecords(packed) else { throw CocoaError(.fileReadCorruptFile) }
            found += records.filter {
                guard let time = StoredHistoryReading($0)?.time ?? StoredHistoryMotion($0)?.time else { return false }
                return window.start.timeIntervalSince1970 <= time && time < window.end.timeIntervalSince1970
            }
            step = sqlite3_step(query)
        }
        guard step == SQLITE_DONE else { throw Self.error(db) }
        return found
    }

    func buckets(from start: Date, to end: Date, seconds: Int) throws -> [HeartBucket] {
        precondition(seconds > 0)
        let query = try Self.prepare(db, """
            SELECT CAST(observed / ? AS INTEGER) * ?, min(bpm), max(bpm), count(*), sum(rr_count), sum(bpm)
            FROM merged_heart_readings WHERE observed >= ? AND observed < ?
            GROUP BY 1 ORDER BY 1
            """)
        defer { sqlite3_finalize(query) }
        sqlite3_bind_int(query, 1, Int32(seconds))
        sqlite3_bind_int(query, 2, Int32(seconds))
        sqlite3_bind_double(query, 3, start.timeIntervalSince1970)
        sqlite3_bind_double(query, 4, end.timeIntervalSince1970)
        var buckets: [HeartBucket] = []
        var step = sqlite3_step(query)
        while step == SQLITE_ROW {
            buckets.append(HeartBucket(
                time: Date(timeIntervalSince1970: sqlite3_column_double(query, 0)),
                minimum: Int(sqlite3_column_int(query, 1)), maximum: Int(sqlite3_column_int(query, 2)),
                samples: Int(sqlite3_column_int(query, 3)), intervals: Int(sqlite3_column_int(query, 4)),
                bpmSum: Int(sqlite3_column_int64(query, 5))
            ))
            step = sqlite3_step(query)
        }
        guard step == SQLITE_DONE else { throw Self.error(db) }
        return buckets
    }

    func heartReading(near time: Date, in window: DateInterval) throws -> WorkoutHeartSample? {
        let radius: TimeInterval = 15
        let start = max(window.start, time.addingTimeInterval(-radius))
        let end = min(window.end, time.addingTimeInterval(radius))
        return try nearestHeartReading(to: time, from: start, to: end)
    }

    func heartReading(inMinute minute: Date, in window: DateInterval) throws -> WorkoutHeartSample? {
        let start = max(window.start, minute)
        let end = min(window.end, minute.addingTimeInterval(60))
        return try nearestHeartReading(to: start.addingTimeInterval(end.timeIntervalSince(start) / 2),
                                       from: start, to: end)
    }

    private func nearestHeartReading(to time: Date, from start: Date, to end: Date) throws -> WorkoutHeartSample? {
        guard start < end else { return nil }
        let query = try Self.prepare(db, """
            SELECT observed, bpm FROM merged_heart_readings
            WHERE observed >= ? AND observed < ?
            ORDER BY abs(observed - ?), observed LIMIT 1
            """)
        defer { sqlite3_finalize(query) }
        sqlite3_bind_double(query, 1, start.timeIntervalSince1970)
        sqlite3_bind_double(query, 2, end.timeIntervalSince1970)
        sqlite3_bind_double(query, 3, time.timeIntervalSince1970)
        switch sqlite3_step(query) {
        case SQLITE_ROW:
            return .init(time: Date(timeIntervalSince1970: sqlite3_column_double(query, 0)),
                         bpm: Int(sqlite3_column_int(query, 1)))
        case SQLITE_DONE:
            return nil
        default:
            throw Self.error(db)
        }
    }

    func days(now: Date = Date(), calendar: Calendar = .current, count: Int = 14) throws -> [HeartDay] {
        let midnight = calendar.startOfDay(for: now)
        let query = try Self.prepare(db, """
            SELECT avg(bpm), min(bpm), max(bpm), count(*), sum(rr_count),
                   count(DISTINCT CAST(observed / 60 AS INTEGER))
            FROM merged_heart_readings WHERE observed >= ? AND observed < ?
            """)
        defer { sqlite3_finalize(query) }
        return try (0..<count).compactMap { offset in
            guard let start = calendar.date(byAdding: .day, value: -offset, to: midnight),
                  let end = calendar.date(byAdding: .day, value: 1, to: start) else { return nil }
            defer { sqlite3_reset(query) }
            sqlite3_bind_double(query, 1, start.timeIntervalSince1970)
            sqlite3_bind_double(query, 2, end.timeIntervalSince1970)
            guard sqlite3_step(query) == SQLITE_ROW else { throw Self.error(db) }
            let samples = Int(sqlite3_column_int(query, 3))
            guard samples > 0 else { return nil }
            return HeartDay(
                day: start, average: Int(sqlite3_column_double(query, 0).rounded()),
                minimum: Int(sqlite3_column_int(query, 1)), maximum: Int(sqlite3_column_int(query, 2)),
                samples: samples, intervals: Int(sqlite3_column_int(query, 4)),
                minutesWithData: Int(sqlite3_column_int(query, 5))
            )
        }
    }

    func overnightReadings(in window: DateInterval, liveOnly: Bool = false) throws -> [OvernightReading] {
        let table = liveOnly ? "readings" : "merged_heart_readings"
        let query = try Self.prepare(db, """
            SELECT observed, bpm, rr_ms, device_observed FROM \(table)
            WHERE observed >= ? AND observed < ? ORDER BY observed
            """)
        defer { sqlite3_finalize(query) }
        sqlite3_bind_double(query, 1, window.start.timeIntervalSince1970)
        sqlite3_bind_double(query, 2, window.end.timeIntervalSince1970)
        var readings: [OvernightReading] = []
        var step = sqlite3_step(query)
        while step == SQLITE_ROW {
            let raw = sqlite3_column_text(query, 2).map { String(cString: $0) } ?? ""
            readings.append(.init(time: Date(timeIntervalSince1970: sqlite3_column_double(query, 0)),
                                  bpm: Int(sqlite3_column_int(query, 1)),
                                  intervals: raw.split(separator: ",").compactMap { Double($0) },
                                  deviceTime: sqlite3_column_type(query, 3) == SQLITE_NULL
                                      ? nil : sqlite3_column_double(query, 3)))
            step = sqlite3_step(query)
        }
        guard step == SQLITE_DONE else { throw Self.error(db) }
        return readings
    }

    func phoneLockMinutes(in window: DateInterval, since: Date) throws -> [Int: Bool] {
        let query = try Self.prepare(db, """
            SELECT CAST((observed - ?) / 60 AS INTEGER),
                   sum(protected_data_unavailable = 1), sum(protected_data_unavailable = 0)
            FROM readings WHERE observed >= ? AND observed < ? AND protected_data_unavailable IS NOT NULL
            GROUP BY 1
            """)
        defer { sqlite3_finalize(query) }
        sqlite3_bind_double(query, 1, window.start.timeIntervalSince1970)
        sqlite3_bind_double(query, 2, max(window.start, since).timeIntervalSince1970)
        sqlite3_bind_double(query, 3, window.end.timeIntervalSince1970)
        var result: [Int: Bool] = [:]
        var step = sqlite3_step(query)
        while step == SQLITE_ROW {
            let minute = Int(sqlite3_column_int(query, 0))
            let locked = Int(sqlite3_column_int(query, 1))
            let unlocked = Int(sqlite3_column_int(query, 2))
            if locked >= 10 && locked >= 2 * unlocked { result[minute] = true }
            if unlocked >= 10 && unlocked >= 2 * locked { result[minute] = false }
            step = sqlite3_step(query)
        }
        guard step == SQLITE_DONE else { throw Self.error(db) }
        return result
    }

    func startWorkout(_ activity: WorkoutActivity, at start: Date, profile: WorkoutHeartRateProfile?,
                      recordsRoute: Bool = false) throws {
        let query = try Self.prepare(db, """
            INSERT INTO rides (started, resting_bpm, maximum_bpm, activity_kind, activity_name, records_route)
            VALUES (?, ?, ?, ?, ?, ?)
            """)
        defer { sqlite3_finalize(query) }
        sqlite3_bind_double(query, 1, start.timeIntervalSince1970)
        if let profile {
            sqlite3_bind_int(query, 2, Int32(profile.restingBPM))
            sqlite3_bind_int(query, 3, Int32(profile.maximumBPM))
        }
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        sqlite3_bind_text(query, 4, activity.kind.rawValue, -1, transient)
        if let name = activity.customTitle { sqlite3_bind_text(query, 5, name, -1, transient) }
        sqlite3_bind_int(query, 6, recordsRoute && activity.kind.supportsGPS ? 1 : 0)
        guard sqlite3_step(query) == SQLITE_DONE else { throw Self.error(db) }
    }

    func endWorkout(_ workout: Workout, at end: Date) throws {
        let query = try Self.prepare(db, "UPDATE rides SET ended = max(?, started) WHERE id = ? AND ended IS NULL")
        defer { sqlite3_finalize(query) }
        sqlite3_bind_double(query, 1, end.timeIntervalSince1970)
        sqlite3_bind_int64(query, 2, workout.id)
        guard sqlite3_step(query) == SQLITE_DONE else { throw Self.error(db) }
    }

    func saveCompletedWorkout(_ activity: WorkoutActivity, in interval: DateInterval,
                              profile: WorkoutHeartRateProfile?) throws {
        guard interval.duration > 0 else { throw CocoaError(.validationMissingMandatoryProperty) }
        let query = try Self.prepare(db, """
            INSERT INTO rides (started, ended, resting_bpm, maximum_bpm, activity_kind, activity_name)
            SELECT ?1, ?2, ?3, ?4, ?5, ?6
            WHERE NOT EXISTS (
                SELECT 1 FROM rides WHERE detection_status <> 2
                AND started < ?2 AND (ended IS NULL OR ended > ?1)
            )
            """)
        defer { sqlite3_finalize(query) }
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        sqlite3_bind_double(query, 1, interval.start.timeIntervalSince1970)
        sqlite3_bind_double(query, 2, interval.end.timeIntervalSince1970)
        if let profile {
            sqlite3_bind_int(query, 3, Int32(profile.restingBPM))
            sqlite3_bind_int(query, 4, Int32(profile.maximumBPM))
        }
        sqlite3_bind_text(query, 5, activity.kind.rawValue, -1, transient)
        if let title = activity.customTitle { sqlite3_bind_text(query, 6, title, -1, transient) }
        guard sqlite3_step(query) == SQLITE_DONE else { throw Self.error(db) }
    }

    func activeWorkout() throws -> Workout? {
        try workouts(active: true).first
    }

    func savedWorkouts() throws -> [Workout] {
        try workouts(active: false)
    }

    private func workouts(active: Bool) throws -> [Workout] {
        let condition = active ? "ended IS NULL" : "ended IS NOT NULL"
        let query = try Self.prepare(db, """
            SELECT id, started, ended, resting_bpm, maximum_bpm, activity_kind, activity_name, records_route, detection_status FROM rides
            WHERE \(condition) AND detection_status <> 2 ORDER BY started DESC, id DESC
            """)
        defer { sqlite3_finalize(query) }
        var result: [Workout] = []
        var step = sqlite3_step(query)
        while step == SQLITE_ROW {
            let end = sqlite3_column_type(query, 2) == SQLITE_NULL ? nil :
                Date(timeIntervalSince1970: sqlite3_column_double(query, 2))
            let profile = WorkoutHeartRateProfile(restingBPM: Int(sqlite3_column_int(query, 3)),
                                                maximumBPM: Int(sqlite3_column_int(query, 4)))
            let kind = sqlite3_column_text(query, 5).flatMap { WorkoutKind(rawValue: String(cString: $0)) } ?? .other
            let customName = sqlite3_column_text(query, 6).map { String(cString: $0) }
            result.append(Workout(id: sqlite3_column_int64(query, 0),
                               activity: WorkoutActivity(kind, customTitle: customName),
                               start: Date(timeIntervalSince1970: sqlite3_column_double(query, 1)),
                               end: end, heartRateProfile: profile,
                               recordsRoute: sqlite3_column_int(query, 7) == 1,
                               isAutomatic: sqlite3_column_int(query, 8) == 1))
            step = sqlite3_step(query)
        }
        guard step == SQLITE_DONE else { throw Self.error(db) }
        return result
    }

    func saveDetectedWorkouts(_ workouts: [DetectedWorkout], profile: WorkoutHeartRateProfile) throws {
        guard !workouts.isEmpty else { return }
        // The overlap check and insert are one statement, including dismissed
        // results and manually started sessions in the duplicate check.
        let query = try Self.prepare(db, """
            INSERT INTO rides (started, ended, resting_bpm, maximum_bpm, activity_kind, activity_name, detection_status)
            SELECT ?, ?, ?, ?, ?, ?, 1
            WHERE NOT EXISTS (
                SELECT 1 FROM rides WHERE started < ? AND (ended IS NULL OR ended > ?)
            )
            """)
        defer { sqlite3_finalize(query) }
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        for workout in workouts {
            sqlite3_reset(query)
            sqlite3_clear_bindings(query)
            let start = workout.start.timeIntervalSince1970
            let end = workout.end.timeIntervalSince1970
            if let kind = workout.kind { try nameMatchingUnclassified(start: start, end: end, as: kind, title: workout.title) }
            sqlite3_bind_double(query, 1, start)
            sqlite3_bind_double(query, 2, end)
            sqlite3_bind_int(query, 3, Int32(profile.restingBPM))
            sqlite3_bind_int(query, 4, Int32(profile.maximumBPM))
            sqlite3_bind_text(query, 5, (workout.kind ?? .other).rawValue, -1, transient)
            if let title = workout.title ?? (workout.kind == nil ? "Unclassified workout" : nil) {
                sqlite3_bind_text(query, 6, title, -1, transient)
            }
            sqlite3_bind_double(query, 7, end + 60)
            sqlite3_bind_double(query, 8, start - 60)
            guard sqlite3_step(query) == SQLITE_DONE else { throw Self.error(db) }
        }
    }

    /// A workout saved before it had a name takes one found later, while it is
    /// still unreviewed. Pickleball also replaces the activity model's sport names.
    private func nameMatchingUnclassified(start: TimeInterval, end: TimeInterval, as kind: WorkoutKind,
                                          title: String?) throws {
        let query = try Self.prepare(db, """
            UPDATE rides SET activity_kind = ?3, activity_name = ?4
            WHERE id = (
                SELECT id FROM rides WHERE detection_status = 1 AND activity_kind = 'other'
                AND (activity_name = 'Unclassified workout'
                     OR (?3 = 'pickleball' AND activity_name IN ('Racket sport', 'Sport')))
                AND min(ended, ?2) - max(started, ?1) >= max(600, 0.55 * (ended - started))
                ORDER BY min(ended, ?2) - max(started, ?1) DESC LIMIT 1
            )
            """)
        defer { sqlite3_finalize(query) }
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        sqlite3_bind_double(query, 1, start)
        sqlite3_bind_double(query, 2, end)
        sqlite3_bind_text(query, 3, kind.rawValue, -1, transient)
        if let title { sqlite3_bind_text(query, 4, title, -1, transient) }
        guard sqlite3_step(query) == SQLITE_DONE else { throw Self.error(db) }
    }

    func reviewDetectedWorkout(_ workout: Workout, as kind: WorkoutKind?, customTitle: String? = nil) throws {
        let query = try Self.prepare(db, """
            UPDATE rides SET detection_status = ?1, activity_kind = coalesce(?2, activity_kind),
                             activity_name = CASE WHEN ?2 IS NULL THEN activity_name ELSE ?3 END
            WHERE id = ?4 AND detection_status = 1
            """)
        defer { sqlite3_finalize(query) }
        sqlite3_bind_int(query, 1, kind == nil ? 2 : 3)
        if let kind {
            let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
            sqlite3_bind_text(query, 2, kind.rawValue, -1, transient)
            if let title = WorkoutActivity(kind, customTitle: customTitle).customTitle {
                sqlite3_bind_text(query, 3, title, -1, transient)
            }
        }
        sqlite3_bind_int64(query, 4, workout.id)
        guard sqlite3_step(query) == SQLITE_DONE else { throw Self.error(db) }
    }

    func dayStrain(now: Date, profile: WorkoutHeartRateProfile?, calendar: Calendar = .current,
                   count: Int = 14) throws -> [DayStrain] {
        let today = calendar.startOfDay(for: now)
        return try (0..<count).compactMap { offset in
            guard let day = calendar.date(byAdding: .day, value: -offset, to: today),
                  let next = calendar.date(byAdding: .day, value: 1, to: day) else { return nil }
            let end = min(next, now)
            let interval = DateInterval(start: day, end: end)
            let strain = try dayStrain(in: interval, profile: profile)
            return offset == 0 || strain.measuredSeconds > 0 ? strain : nil
        }
    }

    func dayStrain(in interval: DateInterval, profile: WorkoutHeartRateProfile?) throws -> DayStrain {
        let samples = try workoutHeartSamples(in: interval, merged: true)
        let cardio = CardioLoad(samples: samples, profile: profile)
        return DayStrain(day: interval.start, measuredSeconds: cardio.seconds, elapsedSeconds: interval.duration,
                         score: profile != nil && cardio.seconds >= 60 ? WorkoutStrain.score(load: cardio.load) : nil,
                         zoneSeconds: cardio.zoneSeconds)
    }

    func cycleStrain(now: Date, profile: WorkoutHeartRateProfile?, count: Int) throws -> [DayStrain] {
        let starts = try sleepNights().filter { $0.minutesForRecovery != nil && $0.onset < now }
            .map(\.onset).sorted(by: >)
        guard let latest = starts.first, now.timeIntervalSince(latest) <= 36 * 3600 else { return [] }
        let boundaries = [now] + Array(starts.prefix(count))
        return try zip(boundaries, boundaries.dropFirst()).compactMap { end, start in
            let window = DateInterval(start: start, end: end)
            guard window.duration <= 36 * 3600 else { return nil }
            let samples = try workoutHeartSamples(in: window, merged: true)
            let load = CardioLoad(samples: samples, profile: profile)
            return DayStrain(day: start, measuredSeconds: load.seconds, elapsedSeconds: window.duration,
                             score: profile != nil && load.seconds >= 60 ? WorkoutStrain.score(load: load.load) : nil,
                             zoneSeconds: load.zoneSeconds)
        }
    }

    func workoutHeartSamples(in window: DateInterval, merged: Bool = false) throws -> [WorkoutHeartSample] {
        let table = merged ? "merged_heart_readings" : "readings"
        let query = try Self.prepare(db, """
            SELECT min(observed), round(avg(bpm)) FROM \(table)
            WHERE observed >= ? AND observed < ? AND bpm BETWEEN 25 AND 240
            GROUP BY CAST(observed AS INTEGER) ORDER BY 1
            """)
        defer { sqlite3_finalize(query) }
        sqlite3_bind_double(query, 1, window.start.timeIntervalSince1970)
        sqlite3_bind_double(query, 2, window.end.timeIntervalSince1970)
        var result: [WorkoutHeartSample] = []
        var step = sqlite3_step(query)
        while step == SQLITE_ROW {
            result.append(.init(time: Date(timeIntervalSince1970: sqlite3_column_double(query, 0)),
                                bpm: Int(sqlite3_column_int(query, 1))))
            step = sqlite3_step(query)
        }
        guard step == SQLITE_DONE else { throw Self.error(db) }
        return result
    }

    func saveWorkoutGPS(_ fixes: [WorkoutGPSFix], workoutID: Int64) throws {
        guard !fixes.isEmpty else { return }
        let query = try Self.prepare(db, """
            INSERT OR IGNORE INTO workout_gps (workout_id, observed, latitude, longitude, accuracy)
            SELECT id, ?1, ?2, ?3, ?4 FROM rides
            WHERE id = ?5 AND records_route = 1 AND started <= ?1 AND (ended IS NULL OR ?1 < ended)
            """)
        defer { sqlite3_finalize(query) }
        try Self.execute(db, "BEGIN IMMEDIATE")
        do {
            for fix in fixes {
                sqlite3_bind_double(query, 1, fix.time.timeIntervalSince1970)
                sqlite3_bind_double(query, 2, fix.latitude)
                sqlite3_bind_double(query, 3, fix.longitude)
                sqlite3_bind_double(query, 4, fix.accuracy)
                sqlite3_bind_int64(query, 5, workoutID)
                guard sqlite3_step(query) == SQLITE_DONE else { throw Self.error(db) }
                sqlite3_reset(query)
            }
            try Self.execute(db, "COMMIT")
        } catch {
            sqlite3_reset(query)
            try? Self.execute(db, "ROLLBACK")
            throw error
        }
    }

    func workoutGPS(for workout: Workout, before end: Date) throws -> [WorkoutGPSFix] {
        let query = try Self.prepare(db, """
            SELECT observed, latitude, longitude, accuracy FROM workout_gps
            WHERE workout_id = ? AND observed >= ? AND observed < ? ORDER BY observed
            """)
        defer { sqlite3_finalize(query) }
        sqlite3_bind_int64(query, 1, workout.id)
        sqlite3_bind_double(query, 2, workout.start.timeIntervalSince1970)
        sqlite3_bind_double(query, 3, end.timeIntervalSince1970)
        var fixes: [WorkoutGPSFix] = []
        var step = sqlite3_step(query)
        while step == SQLITE_ROW {
            if let fix = WorkoutGPSFix(time: Date(timeIntervalSince1970: sqlite3_column_double(query, 0)),
                                       latitude: sqlite3_column_double(query, 1), longitude: sqlite3_column_double(query, 2),
                                       accuracy: sqlite3_column_double(query, 3)) {
                fixes.append(fix)
            }
            step = sqlite3_step(query)
        }
        guard step == SQLITE_DONE else { throw Self.error(db) }
        return fixes
    }

    private func saveR10Counter(_ reading: R10StepCounterSample, strap: UUID, observed: Date) throws {
        let query = try Self.prepare(db, """
            INSERT INTO strap_r10_counters (strap, device_observed, frame_sequence, observed, raw_counter)
            VALUES (?, ?, ?, ?, ?) ON CONFLICT (strap, device_observed, frame_sequence) DO NOTHING
            """)
        defer { sqlite3_finalize(query) }
        sqlite3_bind_text(query, 1, strap.uuidString, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
        sqlite3_bind_double(query, 2, reading.deviceTime)
        sqlite3_bind_int(query, 3, Int32(reading.sequence))
        sqlite3_bind_double(query, 4, observed.timeIntervalSince1970)
        sqlite3_bind_int(query, 5, Int32(reading.counter))
        guard sqlite3_step(query) == SQLITE_DONE else { throw Self.error(db) }
    }

    func saveMotion(_ reading: MotionReading) throws {
        let query = try Self.prepare(db, """
            INSERT INTO motion_readings (observed, activity, impact, rotation, cadence, acceleration_change)
            VALUES (?, ?, ?, ?, ?, ?)
            """)
        defer { sqlite3_finalize(query) }
        sqlite3_bind_double(query, 1, reading.time.timeIntervalSince1970)
        sqlite3_bind_double(query, 2, reading.activity)
        if let pattern = reading.pattern {
            sqlite3_bind_double(query, 3, pattern.impact)
            sqlite3_bind_double(query, 4, pattern.rotation)
            if let cadence = pattern.cadence { sqlite3_bind_double(query, 5, cadence) }
            if let change = pattern.accelerationChange { sqlite3_bind_double(query, 6, change) }
        }
        guard sqlite3_step(query) == SQLITE_DONE else { throw Self.error(db) }
    }

    func motionReadings(in window: DateInterval, includingBackfill: Bool = true) throws -> [MotionReading] {
        let query = try Self.prepare(db,
            """
            SELECT observed, activity, impact, rotation, cadence, acceleration_change
            FROM motion_readings WHERE observed >= ? AND observed < ? ORDER BY observed
            """)
        defer { sqlite3_finalize(query) }
        sqlite3_bind_double(query, 1, window.start.timeIntervalSince1970)
        sqlite3_bind_double(query, 2, window.end.timeIntervalSince1970)
        var result: [MotionReading] = []
        var step = sqlite3_step(query)
        while step == SQLITE_ROW {
            result.append(.init(time: Date(timeIntervalSince1970: sqlite3_column_double(query, 0)),
                                activity: sqlite3_column_double(query, 1),
                                pattern: sqlite3_column_type(query, 2) == SQLITE_NULL ? nil :
                                    .init(impact: sqlite3_column_double(query, 2),
                                          rotation: sqlite3_column_double(query, 3),
                                          cadence: sqlite3_column_type(query, 4) == SQLITE_NULL ? nil :
                                              sqlite3_column_double(query, 4),
                                          accelerationChange: sqlite3_column_type(query, 5) == SQLITE_NULL ? nil :
                                              sqlite3_column_double(query, 5))))
            step = sqlite3_step(query)
        }
        guard step == SQLITE_DONE else { throw Self.error(db) }
        if includingBackfill {
            let stored = try storedMovement(in: window, excluding: result)
            if !stored.isEmpty { result = (result + stored).sorted { $0.time < $1.time } }
        }
        return result
    }

    func strapPickleballReferences(before end: Date) throws -> [StrapPickleball.Reference] {
        let cutoff = end.addingTimeInterval(-60 * 86_400)
        let confirmed = try savedWorkouts().filter { workout in
            !workout.isAutomatic && (workout.end.map { $0 >= cutoff && $0 <= end } ?? false)
        }
        let positive = confirmed.filter { $0.activity.kind == .pickleball }
        guard positive.count >= 2 else { return [] }
        let contrast = confirmed.filter { $0.activity.kind != .pickleball }
        guard contrast.count >= 2 else { return [] }
        return try (Array(positive.prefix(8)) + Array(contrast.prefix(16))).compactMap { workout in
            guard let end = workout.end, end > workout.start else { return nil }
            let window = DateInterval(start: workout.start, end: end)
            let motion = try motionReadings(in: window, includingBackfill: false)
            guard let signature = StrapPickleball.Signature(window: window, motion: motion) else { return nil }
            return .init(end: end, kind: workout.activity.kind, signature: signature)
        }
    }

    /// How far the strap turned between the seconds it stored itself.
    func orientationChanges(in window: DateInterval) throws -> [MotionReading] {
        try storedMovement(in: window, excluding: [])
    }

    private func storedMovement(in window: DateInterval, excluding live: [MotionReading]) throws -> [MotionReading] {
        let query = try Self.prepare(db, """
            SELECT strap, observed, x, y, z, NULL FROM strap_motion WHERE observed >= ?1 AND observed < ?2
            UNION ALL
            SELECT straps.strap, observed, 0, 0, 0, axis FROM strap_records JOIN straps ON straps.id = strap_records.strap
            WHERE observed >= ?1 AND observed < ?2 AND axis IS NOT NULL
            ORDER BY 2
            """)
        defer { sqlite3_finalize(query) }
        sqlite3_bind_double(query, 1, window.start.timeIntervalSince1970)
        sqlite3_bind_double(query, 2, window.end.timeIntervalSince1970)
        let liveMinutes = Set(live.map { Int($0.time.timeIntervalSince(window.start) / 60) })
        var previous: [String: (Double, SIMD3<Double>)] = [:]
        var results: [MotionReading] = []
        var step = sqlite3_step(query)
        while step == SQLITE_ROW {
            guard let source = sqlite3_column_text(query, 0) else { throw Self.error(db) }
            let strap = String(cString: source)
            let stamp = sqlite3_column_double(query, 1)
            var axis = SIMD3(sqlite3_column_double(query, 2), sqlite3_column_double(query, 3),
                             sqlite3_column_double(query, 4))
            if let packed = sqlite3_column_blob(query, 5), sqlite3_column_bytes(query, 5) == 12 {
                let values = (0..<3).map { UnsafeRawPointer(packed).loadUnaligned(fromByteOffset: 4 * $0, as: Float.self) }
                axis = SIMD3(Double(values[0]), Double(values[1]), Double(values[2]))
            }
            if let prior = previous[strap], (0.45...2.0).contains(stamp - prior.0),
               !liveMinutes.contains(Int((stamp - window.start.timeIntervalSince1970) / 60)) {
                let delta = axis - prior.1
                let change = sqrt(delta.x * delta.x + delta.y * delta.y + delta.z * delta.z)
                results.append(.init(time: Date(timeIntervalSince1970: stamp), activity: change))
            }
            previous[strap] = (stamp, axis)
            step = sqlite3_step(query)
        }
        guard step == SQLITE_DONE else { throw Self.error(db) }
        return results
    }

    func sleepNights() throws -> [NightSleep] {
        let query = try Self.prepare(db, """
            SELECT window_end, onset, wake, asleep, awake, unknown, uncertain_timing, detail
            FROM sleep_nights ORDER BY window_end DESC
            """)
        defer { sqlite3_finalize(query) }
        var result: [NightSleep] = []
        var step = sqlite3_step(query)
        while step == SQLITE_ROW {
            let detail = sqlite3_column_blob(query, 7).flatMap { buffer in
                try? JSONDecoder().decode(SleepDetail.self,
                    from: Data(bytes: buffer, count: Int(sqlite3_column_bytes(query, 7))))
            }
            result.append(.init(endOfWindow: Date(timeIntervalSince1970: sqlite3_column_double(query, 0)),
                                onset: Date(timeIntervalSince1970: sqlite3_column_double(query, 1)),
                                wake: Date(timeIntervalSince1970: sqlite3_column_double(query, 2)),
                                asleepMinutes: Int(sqlite3_column_int(query, 3)),
                                awakeMinutes: Int(sqlite3_column_int(query, 4)),
                                unknownMinutes: Int(sqlite3_column_int(query, 5)),
                                uncertainTiming: sqlite3_column_int(query, 6) != 0, detail: detail))
            step = sqlite3_step(query)
        }
        guard step == SQLITE_DONE else { throw Self.error(db) }
        return result
    }

    func saveSleep(_ night: NightSleep) throws {
        let query = try Self.prepare(db, """
            INSERT INTO sleep_nights (window_end, onset, wake, asleep, awake, unknown, uncertain_timing, detail)
            VALUES (?, ?, ?, ?, ?, ?, ?, ?) ON CONFLICT(window_end) DO UPDATE SET
                onset=excluded.onset, wake=excluded.wake, asleep=excluded.asleep,
                awake=excluded.awake, unknown=excluded.unknown, uncertain_timing=excluded.uncertain_timing,
                detail=excluded.detail
            """)
        defer { sqlite3_finalize(query) }
        sqlite3_bind_double(query, 1, night.endOfWindow.timeIntervalSince1970)
        sqlite3_bind_double(query, 2, night.onset.timeIntervalSince1970)
        sqlite3_bind_double(query, 3, night.wake.timeIntervalSince1970)
        sqlite3_bind_int(query, 4, Int32(night.asleepMinutes))
        sqlite3_bind_int(query, 5, Int32(night.awakeMinutes))
        sqlite3_bind_int(query, 6, Int32(night.unknownMinutes))
        sqlite3_bind_int(query, 7, night.uncertainTiming ? 1 : 0)
        if let detail = night.detail {
            let data = try JSONEncoder().encode(detail)
            let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
            _ = data.withUnsafeBytes {
                sqlite3_bind_blob(query, 8, $0.baseAddress, Int32(data.count), transient)
            }
        }
        guard sqlite3_step(query) == SQLITE_DONE else { throw Self.error(db) }
    }

    func sleepNeedComparisons(version: Int) throws -> [SleepNeedComparison] {
        let query = try Self.prepare(db, """
            SELECT payload FROM sleep_need_comparisons WHERE model_version = ? ORDER BY window_end DESC
            """)
        defer { sqlite3_finalize(query) }
        sqlite3_bind_int(query, 1, Int32(version))
        var result: [SleepNeedComparison] = []
        var step = sqlite3_step(query)
        while step == SQLITE_ROW {
            guard let bytes = sqlite3_column_blob(query, 0) else { throw Self.error(db) }
            let data = Data(bytes: bytes, count: Int(sqlite3_column_bytes(query, 0)))
            result.append(try JSONDecoder().decode(SleepNeedComparison.self, from: data))
            step = sqlite3_step(query)
        }
        guard step == SQLITE_DONE else { throw Self.error(db) }
        return result
    }

    func saveSleepNeedComparison(_ comparison: SleepNeedComparison?, windowEnd: Date, version: Int) throws {
        let sql = comparison == nil ? "DELETE FROM sleep_need_comparisons WHERE window_end = ? AND model_version = ?" : """
            INSERT INTO sleep_need_comparisons (window_end, model_version, payload) VALUES (?, ?, ?)
            ON CONFLICT (window_end, model_version) DO UPDATE SET payload=excluded.payload
            """
        let query = try Self.prepare(db, sql)
        defer { sqlite3_finalize(query) }
        sqlite3_bind_double(query, 1, windowEnd.timeIntervalSince1970)
        sqlite3_bind_int(query, 2, Int32(version))
        if let comparison {
            let data = try JSONEncoder().encode(comparison)
            let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
            _ = data.withUnsafeBytes {
                sqlite3_bind_blob(query, 3, $0.baseAddress, Int32(data.count), transient)
            }
        }
        guard sqlite3_step(query) == SQLITE_DONE else { throw Self.error(db) }
    }

    /// SQLite snapshots include committed WAL data while capture keeps writing.
    func makeBackup(at destination: URL) throws {
        let files = FileManager.default
        let staging = destination.deletingLastPathComponent().appendingPathComponent(UUID().uuidString + ".sqlite")
        defer { try? files.removeItem(at: staging) }
        var opened: OpaquePointer?
        let open = sqlite3_open_v2(staging.path, &opened, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE, nil)
        guard open == SQLITE_OK, let target = opened else {
            if let opened { sqlite3_close(opened) }
            throw CocoaError(.fileWriteUnknown)
        }
        let status: Int32
        if let copy = sqlite3_backup_init(target, "main", db, "main") {
            status = sqlite3_backup_step(copy, -1)
            sqlite3_backup_finish(copy)
        } else { status = sqlite3_errcode(target) }
        sqlite3_close(target)
        guard status == SQLITE_DONE else { throw CocoaError(.fileWriteUnknown) }
        #if os(iOS)
        try Self.protectForOvernightAccess(staging)
        #endif
        if files.fileExists(atPath: destination.path) {
            _ = try files.replaceItemAt(destination, withItemAt: staging)
        } else {
            try files.moveItem(at: staging, to: destination)
        }
    }

    func appRecord<T: Decodable>(_ type: T.Type, key: String) throws -> T? {
        let query = try Self.prepare(db, "SELECT payload FROM app_records WHERE key = ?")
        defer { sqlite3_finalize(query) }
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        sqlite3_bind_text(query, 1, key, -1, transient)
        let result = sqlite3_step(query)
        if result == SQLITE_DONE { return nil }
        guard result == SQLITE_ROW, let bytes = sqlite3_column_blob(query, 0) else { throw Self.error(db) }
        return try JSONDecoder().decode(type, from: Data(bytes: bytes, count: Int(sqlite3_column_bytes(query, 0))))
    }

    func saveAppRecord<T: Encodable>(_ value: T, key: String) throws {
        let query = try Self.prepare(db, """
            INSERT INTO app_records (key,payload) VALUES (?,?)
            ON CONFLICT(key) DO UPDATE SET payload=excluded.payload
            """)
        defer { sqlite3_finalize(query) }
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        sqlite3_bind_text(query, 1, key, -1, transient)
        let data = try JSONEncoder().encode(value)
        _ = data.withUnsafeBytes { sqlite3_bind_blob(query, 2, $0.baseAddress, Int32(data.count), transient) }
        guard sqlite3_step(query) == SQLITE_DONE else { throw Self.error(db) }
    }

    func saveSleepEdit(windowEnd: Date, interval: DateInterval?) throws {
        let sql = interval == nil ? "DELETE FROM sleep_edits WHERE window_end = ?" : """
            INSERT INTO sleep_edits (window_end, started, ended) VALUES (?, ?, ?)
            ON CONFLICT(window_end) DO UPDATE SET started=excluded.started, ended=excluded.ended
            """
        let query = try Self.prepare(db, sql)
        defer { sqlite3_finalize(query) }
        sqlite3_bind_double(query, 1, windowEnd.timeIntervalSince1970)
        if let interval {
            sqlite3_bind_double(query, 2, interval.start.timeIntervalSince1970)
            sqlite3_bind_double(query, 3, interval.end.timeIntervalSince1970)
        }
        guard sqlite3_step(query) == SQLITE_DONE else { throw Self.error(db) }
    }

    func sleepEdit(windowEnd: Date) throws -> DateInterval? {
        let query = try Self.prepare(db, "SELECT started, ended FROM sleep_edits WHERE window_end = ?")
        defer { sqlite3_finalize(query) }
        sqlite3_bind_double(query, 1, windowEnd.timeIntervalSince1970)
        let step = sqlite3_step(query)
        if step == SQLITE_DONE { return nil }
        guard step == SQLITE_ROW else { throw Self.error(db) }
        return .init(start: Date(timeIntervalSince1970: sqlite3_column_double(query, 0)),
                     end: Date(timeIntervalSince1970: sqlite3_column_double(query, 1)))
    }

    func naps() throws -> [SleepNap] {
        let query = try Self.prepare(db, "SELECT started, ended, asleep, status FROM sleep_naps WHERE status <> 2 ORDER BY started DESC LIMIT 80")
        defer { sqlite3_finalize(query) }
        var result: [SleepNap] = []
        var step = sqlite3_step(query)
        while step == SQLITE_ROW {
            result.append(.init(start: Date(timeIntervalSince1970: sqlite3_column_double(query, 0)),
                                end: Date(timeIntervalSince1970: sqlite3_column_double(query, 1)),
                                asleepMinutes: Int(sqlite3_column_int(query, 2)),
                                isManual: sqlite3_column_int(query, 3) == 1))
            step = sqlite3_step(query)
        }
        guard step == SQLITE_DONE else { throw Self.error(db) }
        return result
    }

    func saveNap(_ nap: SleepNap) throws {
        guard nap.end > nap.start, (5...150).contains(nap.asleepMinutes) else { return }
        let query = try Self.prepare(db, """
            INSERT INTO sleep_naps (started, ended, asleep, status)
            SELECT ?, ?, ?, ?
            WHERE NOT EXISTS (SELECT 1 FROM sleep_naps WHERE started < ? AND ended > ? AND (? = 0 OR status <> 2))
            ON CONFLICT(started) DO UPDATE SET ended=excluded.ended, asleep=excluded.asleep, status=excluded.status
            WHERE excluded.status = 1 AND sleep_naps.status = 2
            """)
        defer { sqlite3_finalize(query) }
        let start = nap.start.timeIntervalSince1970
        let end = nap.end.timeIntervalSince1970
        sqlite3_bind_double(query, 1, start)
        sqlite3_bind_double(query, 2, end)
        sqlite3_bind_int(query, 3, Int32(nap.asleepMinutes))
        sqlite3_bind_int(query, 4, nap.isManual ? 1 : 0)
        sqlite3_bind_double(query, 5, end)
        sqlite3_bind_double(query, 6, start)
        sqlite3_bind_int(query, 7, nap.isManual ? 1 : 0)
        guard sqlite3_step(query) == SQLITE_DONE else { throw Self.error(db) }
    }

    func dismissNap(_ nap: SleepNap) throws {
        let query = try Self.prepare(db, "UPDATE sleep_naps SET status = 2 WHERE started = ?")
        defer { sqlite3_finalize(query) }
        sqlite3_bind_double(query, 1, nap.start.timeIntervalSince1970)
        guard sqlite3_step(query) == SQLITE_DONE else { throw Self.error(db) }
    }

    func overnightCapture(in window: DateInterval, pairedStrap: UUID? = nil) throws -> OvernightCapture {
        let query = try Self.prepare(db, """
            SELECT CAST((observed - ?) / 60 AS INTEGER), count(DISTINCT CAST(observed AS INTEGER)),
                   max(background), max(protected_data_unavailable),
                   count(DISTINCT CASE WHEN protected_data_unavailable = 1 THEN CAST(observed AS INTEGER) END)
            FROM readings WHERE observed >= ? AND observed < ? GROUP BY 1 ORDER BY 1
            """)
        defer { sqlite3_finalize(query) }
        sqlite3_bind_double(query, 1, window.start.timeIntervalSince1970)
        sqlite3_bind_double(query, 2, window.start.timeIntervalSince1970)
        sqlite3_bind_double(query, 3, window.end.timeIntervalSince1970)
        let motion = try motionReadings(in: window, includingBackfill: false)
        let motionByMinute = Dictionary(grouping: motion) {
            Int($0.time.timeIntervalSince(window.start) / 60)
        }
        var hourly = (0..<Int(ceil(window.duration / 3600))).map {
            OvernightHour(start: window.start.addingTimeInterval(Double($0) * 3600))
        }
        for (minute, rows) in motionByMinute where rows.count >= 4 && hourly.indices.contains(minute / 60) {
            hourly[minute / 60].motion += 1
        }
        var live = 0
        var background = 0
        var hasLockData = false
        var locked = 0
        var lockedJoint = 0
        var dense = 0
        var joint = 0
        var step = sqlite3_step(query)
        while step == SQLITE_ROW {
            let minute = Int(sqlite3_column_int(query, 0))
            live += 1
            if sqlite3_column_int(query, 2) == 1 { background += 1 }
            if sqlite3_column_type(query, 3) != SQLITE_NULL { hasLockData = true }
            if sqlite3_column_int(query, 3) == 1 { locked += 1 }
            if sqlite3_column_int(query, 1) >= SleepMinute.minimumHeartSeconds {
                dense += 1
                if hourly.indices.contains(minute / 60) { hourly[minute / 60].heart += 1 }
                if motionByMinute[minute, default: []].count >= 4 {
                    joint += 1
                    if sqlite3_column_int(query, 4) >= SleepMinute.minimumHeartSeconds { lockedJoint += 1 }
                    if hourly.indices.contains(minute / 60) { hourly[minute / 60].together += 1 }
                }
            }
            step = sqlite3_step(query)
        }
        guard step == SQLITE_DONE else { throw Self.error(db) }
        let gaps = try Self.prepare(db, """
            SELECT gap_start, gap_end FROM (
                SELECT lag(observed) OVER (ORDER BY observed) AS gap_start, observed AS gap_end
                FROM readings WHERE observed >= ? AND observed < ?
            ) WHERE gap_start IS NOT NULL ORDER BY gap_end - gap_start DESC, gap_start LIMIT 1
            """)
        defer { sqlite3_finalize(gaps) }
        sqlite3_bind_double(gaps, 1, window.start.timeIntervalSince1970)
        sqlite3_bind_double(gaps, 2, window.end.timeIntervalSince1970)
        let gap: DateInterval?
        switch sqlite3_step(gaps) {
        case SQLITE_ROW:
            gap = .init(start: Date(timeIntervalSince1970: sqlite3_column_double(gaps, 0)),
                        end: Date(timeIntervalSince1970: sqlite3_column_double(gaps, 1)))
        case SQLITE_DONE: gap = nil
        default: throw Self.error(db)
        }
        let events = try Self.prepare(db, """
            SELECT count(CASE WHEN kind = 'disconnected' THEN 1 END),
                   count(CASE WHEN kind = 'reconnected' THEN 1 END),
                   count(CASE WHEN kind = 'heartStreamRestart' THEN 1 END)
            FROM strap_connections WHERE observed >= ?1 AND observed < ?2 AND (?3 IS NULL OR strap = ?3)
            """)
        defer { sqlite3_finalize(events) }
        sqlite3_bind_double(events, 1, window.start.timeIntervalSince1970)
        sqlite3_bind_double(events, 2, window.end.timeIntervalSince1970)
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        if let pairedStrap { sqlite3_bind_text(events, 3, pairedStrap.uuidString, -1, transient) }
        guard sqlite3_step(events) == SQLITE_ROW else { throw Self.error(db) }
        return .init(window: window, liveMinutes: live, backgroundMinutes: background,
                     lockedMinutes: hasLockData ? locked : nil, lockedHeartAndMotionMinutes: lockedJoint,
                     wellSampledMinutes: dense,
                     motionAndHeartMinutes: joint, longestLiveGap: gap,
                     strapDrops: Int(sqlite3_column_int(events, 0)),
                     strapReconnects: Int(sqlite3_column_int(events, 1)),
                     heartStreamRestarts: Int(sqlite3_column_int(events, 2)),
                     hourly: hourly)
    }

    func recoveryNights() throws -> [NightRecovery] {
        let query = try Self.prepare(db, """
            SELECT n.window_end, n.hrv, n.resting_hr, n.minutes, n.hrv_windows, n.score,
                   n.historical_baseline, s.minutes
            FROM recovery_nights n LEFT JOIN recovery_sleep s ON n.window_end = s.window_end
            ORDER BY n.window_end DESC
            """)
        defer { sqlite3_finalize(query) }
        var nights: [NightRecovery] = []
        var step = sqlite3_step(query)
        while step == SQLITE_ROW {
            nights.append(.init(windowEnd: Date(timeIntervalSince1970: sqlite3_column_double(query, 0)),
                                hrv: sqlite3_column_double(query, 1), restingHeartRate: sqlite3_column_double(query, 2),
                                observedMinutes: Int(sqlite3_column_int(query, 3)),
                                hrvWindows: Int(sqlite3_column_int(query, 4)),
                                score: sqlite3_column_double(query, 5),
                                historicalBaseline: sqlite3_column_int(query, 6) != 0,
                                sleepMinutes: sqlite3_column_type(query, 7) == SQLITE_NULL ? nil :
                                    sqlite3_column_double(query, 7)))
            step = sqlite3_step(query)
        }
        guard step == SQLITE_DONE else { throw Self.error(db) }
        return nights
    }

    func hrvNights() throws -> [NightHRV] {
        let query = try Self.prepare(db, """
            SELECT window_end, milliseconds, usable_windows FROM hrv_nights
            UNION ALL
            SELECT r.window_end, r.hrv, r.hrv_windows FROM recovery_nights AS r
            WHERE NOT EXISTS (SELECT 1 FROM hrv_nights AS h WHERE h.window_end = r.window_end)
            ORDER BY window_end DESC
            """)
        defer { sqlite3_finalize(query) }
        var nights: [NightHRV] = []
        var step = sqlite3_step(query)
        while step == SQLITE_ROW {
            nights.append(NightHRV(windowEnd: Date(timeIntervalSince1970: sqlite3_column_double(query, 0)),
                                   milliseconds: sqlite3_column_double(query, 1),
                                   usableWindows: Int(sqlite3_column_int(query, 2))))
            step = sqlite3_step(query)
        }
        guard step == SQLITE_DONE else { throw Self.error(db) }
        return nights
    }

    func saveRecovery(_ night: NightRecovery) throws {
        try saveNight(sleep: nil, recovery: night, replacing: false)
    }

    /// A late upload can revise both summaries. Commit them together so a
    /// restart cannot leave the Recovery score referring to a stale sleep estimate.
    func saveNight(sleep: NightSleep?, recovery: NightRecovery?, hrv: NightHRV? = nil, replacing: Bool = true) throws {
        guard sleep != nil || recovery != nil || hrv != nil else { return }
        try Self.execute(db, "BEGIN IMMEDIATE")
        do {
            if let sleep { try saveSleep(sleep) }
            if let recovery { try writeRecovery(recovery, replacing: replacing) }
            if let hrv { try writeHRV(hrv) }
            try Self.execute(db, "COMMIT")
        } catch {
            try? Self.execute(db, "ROLLBACK")
            throw error
        }
    }

    private func writeHRV(_ night: NightHRV) throws {
        let query = try Self.prepare(db, """
            INSERT INTO hrv_nights (window_end, milliseconds, usable_windows) VALUES (?, ?, ?)
            ON CONFLICT(window_end) DO UPDATE SET milliseconds=excluded.milliseconds,
                usable_windows=excluded.usable_windows
            """)
        defer { sqlite3_finalize(query) }
        sqlite3_bind_double(query, 1, night.windowEnd.timeIntervalSince1970)
        sqlite3_bind_double(query, 2, night.milliseconds)
        sqlite3_bind_int(query, 3, Int32(night.usableWindows))
        guard sqlite3_step(query) == SQLITE_DONE else { throw Self.error(db) }
    }

    private func writeRecovery(_ night: NightRecovery, replacing: Bool) throws {
        let query = try Self.prepare(db, """
            INSERT INTO recovery_nights
            (window_end, hrv, resting_hr, minutes, hrv_windows, score, historical_baseline)
            VALUES (?, ?, ?, ?, ?, ?, ?) ON CONFLICT(window_end) DO UPDATE SET
                hrv=excluded.hrv, resting_hr=excluded.resting_hr, minutes=excluded.minutes,
                hrv_windows=excluded.hrv_windows, score=excluded.score,
                historical_baseline=excluded.historical_baseline
            WHERE ? = 1 OR (? = 1 AND NOT EXISTS (
                SELECT 1 FROM recovery_sleep WHERE window_end=excluded.window_end
            ))
            """)
        defer { sqlite3_finalize(query) }
        sqlite3_bind_double(query, 1, night.windowEnd.timeIntervalSince1970)
        sqlite3_bind_double(query, 2, night.hrv)
        sqlite3_bind_double(query, 3, night.restingHeartRate)
        sqlite3_bind_int(query, 4, Int32(night.observedMinutes))
        sqlite3_bind_int(query, 5, Int32(night.hrvWindows))
        sqlite3_bind_double(query, 6, night.score)
        sqlite3_bind_int(query, 7, night.historicalBaseline ? 1 : 0)
        sqlite3_bind_int(query, 8, replacing ? 1 : 0)
        sqlite3_bind_int(query, 9, night.sleepMinutes == nil ? 0 : 1)
        guard sqlite3_step(query) == SQLITE_DONE else { throw Self.error(db) }
        if let sleep = night.sleepMinutes {
            let statement = try Self.prepare(db, """
                INSERT INTO recovery_sleep VALUES (?, ?) ON CONFLICT(window_end) DO UPDATE
                SET minutes=excluded.minutes WHERE ?
                """)
            defer { sqlite3_finalize(statement) }
            sqlite3_bind_double(statement, 1, night.windowEnd.timeIntervalSince1970)
            sqlite3_bind_double(statement, 2, sleep)
            sqlite3_bind_int(statement, 3, replacing ? 1 : 0)
            guard sqlite3_step(statement) == SQLITE_DONE else { throw Self.error(db) }
        } else if replacing {
            let statement = try Self.prepare(db, "DELETE FROM recovery_sleep WHERE window_end = ?")
            defer { sqlite3_finalize(statement) }
            sqlite3_bind_double(statement, 1, night.windowEnd.timeIntervalSince1970)
            guard sqlite3_step(statement) == SQLITE_DONE else { throw Self.error(db) }
        }
    }

    func saveVitalSignal(_ sample: VitalSignal) throws {
        let query = try Self.prepare(db, """
            INSERT INTO vital_signals (kind, observed, token, frame)
            SELECT ?, ?, ?, ? WHERE ? = 0 OR NOT EXISTS (
                SELECT 1 FROM vital_signals WHERE kind = ? AND token = ?
            )
            """)
        defer { sqlite3_finalize(query) }
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        sqlite3_bind_text(query, 1, sample.kind.rawValue, -1, transient)
        sqlite3_bind_double(query, 2, sample.observed.timeIntervalSince1970)
        sqlite3_bind_text(query, 3, sample.deviceToken, -1, transient)
        _ = sample.frame.withUnsafeBytes { bytes in
            sqlite3_bind_blob(query, 4, bytes.baseAddress, Int32(bytes.count), transient)
        }
        sqlite3_bind_int(query, 5, sample.kind == .historicalV24 ? 1 : 0)
        sqlite3_bind_text(query, 6, sample.kind.rawValue, -1, transient)
        sqlite3_bind_text(query, 7, sample.deviceToken, -1, transient)
        guard sqlite3_step(query) == SQLITE_DONE else { throw Self.error(db) }
    }

    func saveBreathing(_ estimate: BreathingEstimate) throws {
        let query = try Self.prepare(db, """
            INSERT INTO breathing_estimates (observed, rate, duration)
            VALUES (?, ?, ?) ON CONFLICT(observed) DO NOTHING
            """)
        defer { sqlite3_finalize(query) }
        sqlite3_bind_double(query, 1, estimate.at.timeIntervalSince1970)
        sqlite3_bind_double(query, 2, estimate.rate)
        sqlite3_bind_double(query, 3, estimate.duration)
        guard sqlite3_step(query) == SQLITE_DONE else { throw Self.error(db) }
    }

    func recentSensorCoverage(at now: Date = .now) throws -> RecentSensorCoverage {
        let query = try Self.prepare(db, """
            SELECT count(DISTINCT CAST(observed AS INTEGER)), coalesce(sum(rr_count), 0),
                   count(DISTINCT CASE WHEN rr_count > 0 THEN CAST((observed - ?1) / 60 AS INTEGER) END),
                   max(observed),
                   (SELECT count(*) FROM motion_readings WHERE observed >= ?1 AND observed < ?2),
                   (SELECT bpm FROM readings WHERE observed >= ?1 AND observed < ?2
                    ORDER BY observed DESC, id DESC LIMIT 1)
            FROM readings WHERE observed >= ?1 AND observed < ?2
            """)
        defer { sqlite3_finalize(query) }
        sqlite3_bind_double(query, 1, now.timeIntervalSince1970 - RecentSensorCoverage.duration)
        sqlite3_bind_double(query, 2, now.timeIntervalSince1970)
        guard sqlite3_step(query) == SQLITE_ROW else { throw Self.error(db) }
        return .init(pulseSeconds: Int(sqlite3_column_int(query, 0)),
                     beatIntervals: Int(sqlite3_column_int(query, 1)),
                     minutesWithBeatIntervals: Int(sqlite3_column_int(query, 2)),
                     motionSamples: Int(sqlite3_column_int(query, 4)),
                     lastPulse: sqlite3_column_type(query, 3) == SQLITE_NULL ? nil :
                        Date(timeIntervalSince1970: sqlite3_column_double(query, 3)),
                     lastBPM: sqlite3_column_type(query, 5) == SQLITE_NULL ? nil : Int(sqlite3_column_int(query, 5)))
    }

    /// One value a night, newest first, with the change from the wearer's own usual.
    func skinTemperatures(for nights: [NightSleep]) throws -> [NightSkinTemperature] {
        let query = try Self.prepare(db, """
            SELECT strap, minute, total / samples FROM skin_temperature
            WHERE minute >= ? AND minute < ? AND samples >= 10 ORDER BY minute
            """)
        defer { sqlite3_finalize(query) }
        var found: [NightSkinTemperature] = []
        for night in nights where night.wake > night.onset {
            sqlite3_bind_int64(query, 1, Int64(night.onset.timeIntervalSince1970 / 60))
            sqlite3_bind_int64(query, 2, Int64((night.wake.timeIntervalSince1970 / 60).rounded(.up)))
            var minutes: [String: [SkinTemperatureMinute]] = [:]
            var step = sqlite3_step(query)
            while step == SQLITE_ROW {
                let strap = String(cString: sqlite3_column_text(query, 0))
                minutes[strap, default: []].append(.init(
                    time: Date(timeIntervalSince1970: Double(sqlite3_column_int64(query, 1)) * 60),
                    celsius: sqlite3_column_double(query, 2)))
                step = sqlite3_step(query)
            }
            guard step == SQLITE_DONE else { throw Self.error(db) }
            sqlite3_reset(query)
            if let (strap, worn) = minutes.max(by: { $0.value.count < $1.value.count }),
               let value = SkinTemperature.night(worn, in: .init(start: night.onset, end: night.wake)) {
                found.append(.init(windowEnd: night.endOfWindow, strap: strap, celsius: value))
            }
        }
        return SkinTemperature.compared(found)
    }

    func vitalsSnapshot() throws -> VitalsSnapshot {
        let query = try Self.prepare(db,
            "SELECT observed, rate, duration FROM breathing_estimates ORDER BY observed DESC LIMIT 1")
        defer { sqlite3_finalize(query) }
        var breathing: BreathingEstimate?
        switch sqlite3_step(query) {
        case SQLITE_ROW:
            breathing = .init(at: Date(timeIntervalSince1970: sqlite3_column_double(query, 0)),
                              rate: sqlite3_column_double(query, 1), duration: sqlite3_column_double(query, 2))
        case SQLITE_DONE: break
        default: throw Self.error(db)
        }
        let thermal = try lastSignal(of: .temperatureEvent111)
        let r11 = try lastSignal(of: .opticalR11)
        let r21 = try lastSignal(of: .opticalR21)
        let optical = [r11?.time, r21?.time].compactMap { $0 }.max()
        let active = optical == r11?.time ? r11.flatMap { R11ResearchFields($0.frame)?.populatedSlots } : nil
        return VitalsSnapshot(breathing: breathing, temperatureEvent: thermal?.time,
                              opticalSignal: optical, populatedOpticalSlots: active,
                              historicalResearchPacket: try lastSignal(of: .historicalV24)?.time)
    }

    private func lastSignal(of kind: VitalSignalKind) throws -> (time: Date, frame: [UInt8])? {
        let query = try Self.prepare(db,
            "SELECT observed, frame FROM vital_signals WHERE kind = ? ORDER BY observed DESC LIMIT 1")
        defer { sqlite3_finalize(query) }
        sqlite3_bind_text(query, 1, kind.rawValue, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
        switch sqlite3_step(query) {
        case SQLITE_ROW:
            let time = Date(timeIntervalSince1970: sqlite3_column_double(query, 0))
            let length = Int(sqlite3_column_bytes(query, 1))
            let bytes = sqlite3_column_blob(query, 1).map {
                Array(UnsafeRawBufferPointer(start: $0, count: length))
            } ?? []
            return (time, bytes)
        case SQLITE_DONE: return nil
        default: throw Self.error(db)
        }
    }

    private static func prepare(_ db: OpaquePointer, _ sql: String) throws -> OpaquePointer {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK, let statement else {
            throw error(db)
        }
        return statement
    }

    private static func migrate(_ db: OpaquePointer) throws {
        try execute(db, "BEGIN IMMEDIATE")
        do {
            if try !hasColumn("device_observed", in: "readings", db: db) {
                try execute(db, "ALTER TABLE readings ADD COLUMN device_observed REAL")
            }
            if try !hasColumn("background", in: "readings", db: db) {
                try execute(db, "ALTER TABLE readings ADD COLUMN background INTEGER")
            }
            if try !hasColumn("protected_data_unavailable", in: "readings", db: db) {
                try execute(db, "ALTER TABLE readings ADD COLUMN protected_data_unavailable INTEGER")
            }
            if try !hasColumn("source", in: "readings", db: db) {
                try execute(db, "ALTER TABLE readings ADD COLUMN source TEXT NOT NULL DEFAULT 'legacy'")
            }
            if try !hasColumn("detail", in: "sleep_nights", db: db) {
                try execute(db, "ALTER TABLE sleep_nights ADD COLUMN detail BLOB")
            }
            if try !hasColumn("uncertain_timing", in: "sleep_nights", db: db) {
                try execute(db, "ALTER TABLE sleep_nights ADD COLUMN uncertain_timing INTEGER NOT NULL DEFAULT 0")
            }
            if try !hasColumn("activity_kind", in: "rides", db: db) {
                try execute(db, "ALTER TABLE rides ADD COLUMN activity_kind TEXT NOT NULL DEFAULT 'cycling'")
            }
            if try !hasColumn("activity_name", in: "rides", db: db) {
                try execute(db, "ALTER TABLE rides ADD COLUMN activity_name TEXT")
            }
            if try !hasColumn("records_route", in: "rides", db: db) {
                try execute(db, "ALTER TABLE rides ADD COLUMN records_route INTEGER NOT NULL DEFAULT 0")
            }
            if try !hasColumn("detection_status", in: "rides", db: db) {
                try execute(db, "ALTER TABLE rides ADD COLUMN detection_status INTEGER NOT NULL DEFAULT 0")
            }
            for column in ["impact", "rotation", "cadence", "acceleration_change"] {
                if try !hasColumn(column, in: "motion_readings", db: db) {
                    try execute(db, "ALTER TABLE motion_readings ADD COLUMN \(column) REAL")
                }
            }
            try execute(db, "COMMIT")
        } catch {
            try? execute(db, "ROLLBACK")
            throw error
        }
    }

    /// Swaps a view for a newer version. Views hold no data, so nothing is lost.
    private static func replaceView(_ name: String, in db: OpaquePointer, with sql: String) throws {
        let query = try prepare(db, "SELECT 1 FROM sqlite_master WHERE type = 'view' AND name = ? AND sql = ?")
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        sqlite3_bind_text(query, 1, name, -1, transient)
        sqlite3_bind_text(query, 2, sql, -1, transient)
        let current = sqlite3_step(query) == SQLITE_ROW
        sqlite3_finalize(query)
        guard !current else { return }
        try execute(db, "BEGIN IMMEDIATE")
        do {
            try execute(db, "DROP VIEW IF EXISTS \(name)")
            try execute(db, sql)
            try execute(db, "COMMIT")
        } catch {
            try? execute(db, "ROLLBACK")
            throw error
        }
    }

    private static func hasColumn(_ column: String, in table: String, db: OpaquePointer) throws -> Bool {
        let query = try prepare(db, "SELECT 1 FROM pragma_table_info(?) WHERE name = ?")
        defer { sqlite3_finalize(query) }
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        sqlite3_bind_text(query, 1, table, -1, transient)
        sqlite3_bind_text(query, 2, column, -1, transient)
        switch sqlite3_step(query) {
        case SQLITE_ROW: return true
        case SQLITE_DONE: return false
        default: throw error(db)
        }
    }

    private static func execute(_ db: OpaquePointer, _ sql: String) throws {
        guard sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK else { throw error(db) }
    }

    private static func error(_ db: OpaquePointer) -> NSError {
        NSError(domain: "HeartHistory", code: Int(sqlite3_errcode(db)),
                userInfo: [NSLocalizedDescriptionKey: String(cString: sqlite3_errmsg(db))])
    }
}
