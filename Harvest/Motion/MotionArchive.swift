import Foundation
import SQLite3
import SwiftUI

/// What a labelled recording contains. The labels are training data, so they
/// describe the movement itself rather than a workout type.
enum MotionRecordingKind: String, CaseIterable, Identifiable {
    case walk, stopAndGo, run, stairs, armsOnly, other

    var id: String { rawValue }

    var name: String {
        switch self {
        case .walk: "Steady walk"
        case .stopAndGo: "Stop-and-go walk"
        case .run: "Run"
        case .stairs: "Stairs"
        case .armsOnly: "Arms only, no steps"
        case .other: "Other activity"
        }
    }
}

struct MotionRecording: Identifiable, Equatable {
    let id: Int64
    let kind: MotionRecordingKind
    let wrist: String
    let started: Date
    var ended: Date?
    var countedSteps: Int?
    var estimate: StepCount?
    /// The model behind `estimate`. Set without an estimate when the recording is too short.
    var estimator: String?
    /// Full packets received during the recording, about one per second.
    var packets = 0
}

extension MotionRecording {
    /// HaRVest's count, and how far it is from the steps the wearer counted.
    var estimateText: String? {
        guard let estimate else { return nil }
        var text = "HaRVest counted \(estimate.steps.formatted()) steps"
        if let countedSteps, countedSteps > 0 {
            let share = Double(estimate.steps - countedSteps) / Double(countedSteps)
            text += " (\(share.formatted(.percent.precision(.fractionLength(1)).sign(strategy: .always(includingZero: false)))))"
        }
        if estimate.missingSeconds >= max(5, 0.05 * estimate.seconds) {
            text += ". \(Int(estimate.missingSeconds.rounded())) s of motion didn’t arrive"
        }
        return text
    }
}

/// Decides what a labelled recording needs from the strap. Kept apart from
/// Bluetooth so every case can be replayed.
enum MotionRecordingControl {
    static let longest: TimeInterval = 4 * 3600

    enum Step: Equatable {
        case finish(String), wait, stopCompact, start, restart, keep
    }

    static func next(elapsed: TimeInterval, battery: Int?, linkReady: Bool, streaming: Bool, compact: Bool,
                     sinceRequest: TimeInterval, sincePacket: TimeInterval) -> Step {
        if elapsed >= longest { return .finish("Recording stopped after 4 hours.") }
        if let battery, battery <= 15 { return .finish("Recording stopped because the strap battery is low.") }
        if streaming && compact { return .stopCompact }
        guard linkReady else { return .wait }
        guard streaming else { return .start }
        return min(sinceRequest, sincePacket) >= 10 ? .restart : .keep
    }
}

struct ArchivedMotion {
    let frame: [UInt8]
    let received: TimeInterval
    let strap: String
}

/// Stores every motion packet exactly as the strap sent it. The packets live in
/// their own file, outside the health database and its backups.
final class MotionArchive {
    static let fileName = "motion.sqlite"
    private let db: OpaquePointer
    private let insert: OpaquePointer
    let file: URL

    init(directory: URL? = nil) throws {
        let folder = try directory ?? StoredData.folder(in: FileManager.default.url(
            for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true
        ))
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        file = folder.appendingPathComponent(Self.fileName)
        var opened: OpaquePointer?
        guard sqlite3_open_v2(file.path, &opened, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX,
                              nil) == SQLITE_OK, let opened else {
            sqlite3_close(opened)
            throw CocoaError(.fileWriteUnknown)
        }
        sqlite3_busy_timeout(opened, 1500)
        var statement: OpaquePointer?
        guard sqlite3_exec(opened, """
            PRAGMA journal_mode=WAL;
            PRAGMA synchronous=NORMAL;
            CREATE TABLE IF NOT EXISTS packets (
                kind INTEGER NOT NULL, token INTEGER NOT NULL, strap TEXT NOT NULL,
                received REAL NOT NULL, frame BLOB NOT NULL,
                PRIMARY KEY (kind, token, strap)
            );
            CREATE INDEX IF NOT EXISTS packets_received ON packets(received);
            CREATE TABLE IF NOT EXISTS recordings (
                id INTEGER PRIMARY KEY, kind TEXT NOT NULL, wrist TEXT NOT NULL,
                started REAL NOT NULL, ended REAL, counted_steps INTEGER
            );
            """, nil, nil, nil) == SQLITE_OK,
            sqlite3_prepare_v2(opened, "INSERT OR IGNORE INTO packets VALUES (?, ?, ?, ?, ?)", -1,
                               &statement, nil) == SQLITE_OK, let statement else {
            sqlite3_close(opened)
            throw CocoaError(.fileWriteUnknown)
        }
        // Added after the first recorder. Each fails harmlessly when the column already exists.
        for column in ["estimated_steps INTEGER", "motion_seconds REAL", "missing_seconds REAL", "estimator TEXT"] {
            sqlite3_exec(opened, "ALTER TABLE recordings ADD COLUMN \(column)", nil, nil, nil)
        }
        db = opened
        insert = statement
        #if os(iOS)
        // Match the health database, which stays writable while the phone is locked.
        for suffix in ["", "-wal", "-shm"] where FileManager.default.fileExists(atPath: file.path + suffix) {
            try FileManager.default.setAttributes([.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication],
                                                  ofItemAtPath: file.path + suffix)
        }
        #endif
    }

    deinit {
        sqlite3_finalize(insert)
        sqlite3_close(db)
    }

    /// The strap's own clock identifies a packet, so a resent one is stored once.
    static func identity(of frame: [UInt8]) -> (kind: Int, token: Int64)? {
        func little(_ range: Range<Int>) -> Int64 {
            range.reversed().reduce(0) { $0 << 8 | Int64(frame[$1]) }
        }
        if frame.count == 1928, frame[4] == 0x2b, frame[5] == 10 {
            return (10, little(11..<15) << 16 | little(15..<17))
        }
        if frame.count >= 92, frame[4] == 0x33 { return (0x33, little(8..<12) << 16 | little(18..<20)) }
        return nil
    }

    /// Returns true when a new packet was stored.
    @discardableResult
    func save(_ frame: [UInt8], strap: UUID, received: Date) throws -> Bool {
        guard let identity = Self.identity(of: frame) else { return false }
        defer { sqlite3_reset(insert); sqlite3_clear_bindings(insert) }
        sqlite3_bind_int(insert, 1, Int32(identity.kind))
        sqlite3_bind_int64(insert, 2, identity.token)
        bind(strap.uuidString, to: insert, at: 3)
        sqlite3_bind_double(insert, 4, received.timeIntervalSince1970)
        _ = FramePacking.pack(frame).withUnsafeBytes { sqlite3_bind_blob(insert, 5, $0.baseAddress, Int32($0.count), Self.copy) }
        guard sqlite3_step(insert) == SQLITE_DONE else { throw CocoaError(.fileWriteUnknown) }
        return sqlite3_changes(db) > 0
    }

    func begin(_ kind: MotionRecordingKind, wrist: String, at time: Date) throws -> MotionRecording {
        try run("INSERT INTO recordings (kind, wrist, started) VALUES (?, ?, ?)") {
            bind(kind.rawValue, to: $0, at: 1)
            bind(wrist, to: $0, at: 2)
            sqlite3_bind_double($0, 3, time.timeIntervalSince1970)
        }
        return .init(id: sqlite3_last_insert_rowid(db), kind: kind, wrist: wrist, started: time)
    }

    func end(_ id: Int64, at time: Date) throws {
        try run("UPDATE recordings SET ended = ? WHERE id = ? AND ended IS NULL") {
            sqlite3_bind_double($0, 1, time.timeIntervalSince1970)
            sqlite3_bind_int64($0, 2, id)
        }
    }

    func setCountedSteps(_ steps: Int?, for id: Int64) throws {
        try run("UPDATE recordings SET counted_steps = ? WHERE id = ?") {
            if let steps { sqlite3_bind_int64($0, 1, Int64(steps)) }
            sqlite3_bind_int64($0, 2, id)
        }
    }

    func setEstimate(_ estimate: StepCount?, by estimator: String, for id: Int64) throws {
        try run("""
            UPDATE recordings SET estimated_steps = ?, motion_seconds = ?, missing_seconds = ?, estimator = ? WHERE id = ?
            """) {
            if let estimate {
                sqlite3_bind_int64($0, 1, Int64(estimate.steps))
                sqlite3_bind_double($0, 2, estimate.seconds)
                sqlite3_bind_double($0, 3, estimate.missingSeconds)
            }
            bind(estimator, to: $0, at: 4)
            sqlite3_bind_int64($0, 5, id)
        }
    }

    func recordings() throws -> [MotionRecording] {
        var found: [MotionRecording] = []
        try run("""
            SELECT id, kind, wrist, started, ended, counted_steps,
                (SELECT count(*) FROM packets WHERE packets.kind = 10 AND received >= started
                    AND received <= ifnull(ended, 1e12)),
                estimated_steps, motion_seconds, missing_seconds, estimator
            FROM recordings ORDER BY started DESC
            """) { statement in
            func text(_ column: Int32) -> String { sqlite3_column_text(statement, column).map { String(cString: $0) } ?? "" }
            while sqlite3_step(statement) == SQLITE_ROW {
                func date(_ column: Int32) -> Date? {
                    sqlite3_column_type(statement, column) == SQLITE_NULL ? nil :
                        Date(timeIntervalSince1970: sqlite3_column_double(statement, column))
                }
                found.append(.init(
                    id: sqlite3_column_int64(statement, 0), kind: MotionRecordingKind(rawValue: text(1)) ?? .other,
                    wrist: text(2), started: date(3) ?? .distantPast, ended: date(4),
                    countedSteps: sqlite3_column_type(statement, 5) == SQLITE_NULL ? nil : Int(sqlite3_column_int64(statement, 5)),
                    estimate: sqlite3_column_type(statement, 7) == SQLITE_NULL ? nil : .init(
                        steps: Int(sqlite3_column_int64(statement, 7)), seconds: sqlite3_column_double(statement, 8),
                        missingSeconds: sqlite3_column_double(statement, 9)),
                    estimator: sqlite3_column_type(statement, 10) == SQLITE_NULL ? nil : text(10),
                    packets: Int(sqlite3_column_int64(statement, 6))
                ))
            }
        }
        return found
    }

    /// Full packets from one recording, in the strap's order.
    func frames(in recording: MotionRecording) throws -> [[UInt8]] {
        var frames: [[UInt8]] = []
        try run("SELECT frame FROM packets WHERE kind = 10 AND received >= ? AND received <= ? ORDER BY token") { statement in
            sqlite3_bind_double(statement, 1, recording.started.timeIntervalSince1970)
            sqlite3_bind_double(statement, 2, recording.ended?.timeIntervalSince1970 ?? 1e12)
            while sqlite3_step(statement) == SQLITE_ROW {
                if let frame = Self.frame(in: statement, column: 0) { frames.append(frame) }
            }
        }
        return frames
    }

    /// Every motion packet received in a time span, in arrival order, for the activity model.
    func motion(receivedFrom start: Date, to end: Date) throws -> [ArchivedMotion] {
        var found: [ArchivedMotion] = []
        try run("SELECT frame, received, strap FROM packets WHERE received >= ? AND received < ? ORDER BY rowid") { statement in
            sqlite3_bind_double(statement, 1, start.timeIntervalSince1970)
            sqlite3_bind_double(statement, 2, end.timeIntervalSince1970)
            while sqlite3_step(statement) == SQLITE_ROW {
                guard let frame = Self.frame(in: statement, column: 0) else { continue }
                found.append(.init(
                    frame: frame,
                    received: sqlite3_column_double(statement, 1),
                    strap: sqlite3_column_text(statement, 2).map { String(cString: $0) } ?? ""))
            }
        }
        return found
    }

    /// How many packets a span holds and the newest one, to tell when it changed.
    func motionSummary(receivedFrom start: Date, to end: Date) throws -> (count: Int, newest: Int64) {
        var summary = (count: 0, newest: Int64(0))
        try run("SELECT count(*), ifnull(max(rowid), 0) FROM packets WHERE received >= ? AND received < ?") { statement in
            sqlite3_bind_double(statement, 1, start.timeIntervalSince1970)
            sqlite3_bind_double(statement, 2, end.timeIntervalSince1970)
            if sqlite3_step(statement) == SQLITE_ROW {
                summary = (Int(sqlite3_column_int64(statement, 0)), sqlite3_column_int64(statement, 1))
            }
        }
        return summary
    }

    /// iOS can end the app during a long walk. A recent recording continues when
    /// Bluetooth relaunches it. An older one is closed at its last packet.
    func resumable(at now: Date) throws -> MotionRecording? {
        let open = try recordings().filter { $0.ended == nil }
        let current = open.first { (0..<MotionRecordingControl.longest).contains(now.timeIntervalSince($0.started)) }
        for stale in open where stale.id != current?.id {
            try run("""
                UPDATE recordings SET ended = (SELECT ifnull(max(received), started) FROM packets
                    WHERE received >= started AND received <= started + ?) WHERE id = ?
                """) {
                sqlite3_bind_double($0, 1, MotionRecordingControl.longest)
                sqlite3_bind_int64($0, 2, stale.id)
            }
        }
        return current
    }

    /// A single self-contained copy for moving off the phone, with every packet as the strap sent it.
    func export(to destination: URL) throws {
        try? FileManager.default.removeItem(at: destination)
        try run("VACUUM INTO ?") { bind(destination.path, to: $0, at: 1) }
        var copy: OpaquePointer?
        defer { sqlite3_close(copy) }
        guard sqlite3_open_v2(destination.path, &copy, SQLITE_OPEN_READWRITE, nil) == SQLITE_OK,
              sqlite3_create_function_v2(copy, "unpacked", 1, SQLITE_UTF8 | SQLITE_DETERMINISTIC, nil, { context, _, values in
                  guard let value = values?[0], let frame = FramePacking.unpack(MotionArchive.bytes(of: value)) else {
                      sqlite3_result_error(context, "A motion packet is damaged", -1)
                      return
                  }
                  frame.withUnsafeBytes {
                      sqlite3_result_blob(context, $0.baseAddress, Int32($0.count), unsafeBitCast(-1, to: sqlite3_destructor_type.self))
                  }
              }, nil, nil, nil) == SQLITE_OK,
              // The copy can be made again, so it needs no journal.
              sqlite3_exec(copy, "PRAGMA journal_mode=OFF; PRAGMA synchronous=OFF", nil, nil, nil) == SQLITE_OK,
              sqlite3_exec(copy, "UPDATE packets SET frame = unpacked(frame) WHERE substr(frame, 1, 1) = x'01'",
                           nil, nil, nil) == SQLITE_OK else {
            throw CocoaError(.fileWriteUnknown)
        }
    }

    private static func frame(in statement: OpaquePointer, column: Int32) -> [UInt8]? {
        FramePacking.unpack([UInt8](UnsafeRawBufferPointer(start: sqlite3_column_blob(statement, column),
                                                           count: Int(sqlite3_column_bytes(statement, column)))))
    }

    private static func bytes(of value: OpaquePointer) -> [UInt8] {
        [UInt8](UnsafeRawBufferPointer(start: sqlite3_value_blob(value), count: Int(sqlite3_value_bytes(value))))
    }

    var bytes: Int64 {
        ["", "-wal"].reduce(0) { total, suffix in
            let size = try? FileManager.default.attributesOfItem(atPath: file.path + suffix)[.size] as? Int64
            return total + (size ?? 0)
        }
    }

    private static let copy = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

    private func bind(_ text: String, to statement: OpaquePointer, at index: Int32) {
        sqlite3_bind_text(statement, index, text, -1, Self.copy)
    }

    /// Prepares, lets the caller bind or read rows, then finishes the statement.
    private func run(_ sql: String, _ body: (OpaquePointer) throws -> Void) throws {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK, let statement else {
            throw CocoaError(.fileReadUnknown)
        }
        defer { sqlite3_finalize(statement) }
        try body(statement)
        if sqlite3_column_count(statement) > 0 { return }
        guard sqlite3_step(statement) == SQLITE_DONE else { throw CocoaError(.fileWriteUnknown) }
    }
}

struct MotionRecordingScreen: View {
    @ObservedObject var capture: Capture
    @AppStorage("harvest.strapWrist") private var wrist =
        Bundle.main.object(forInfoDictionaryKey: "HarvestStrapWrist") as? String ?? ""
    @State private var kind = MotionRecordingKind.walk
    @State private var counting: MotionRecording?
    @State private var steps = ""

    var body: some View {
        List {
            Section {
                if let recording = capture.motionRecording {
                    LabeledContent(recording.kind.name) {
                        Text(recording.started, style: .timer).monospacedDigit()
                    }
                    LabeledContent("Motion captured", value: "\(recording.packets) s")
                    Button("Stop recording", role: .destructive, action: capture.stopMotionRecording)
                } else {
                    Picker("Movement", selection: $kind) {
                        ForEach(MotionRecordingKind.allCases) { Text($0.name).tag($0) }
                    }
                    Picker("Strap wrist", selection: $wrist) {
                        Text("Unspecified").tag("")
                        Text("Left").tag("left")
                        Text("Right").tag("right")
                    }
                    Button("Start recording") { capture.startMotionRecording(kind, wrist: wrist) }
                        .disabled(!capture.connected)
                }
                if let message = capture.motionMessage {
                    Text(message).font(.footnote).foregroundStyle(.secondary)
                }
            } footer: {
                Text("Records nonstop motion instead of short bursts, and uses more strap battery. Count your steps out loud and enter the total afterward.")
            }
            if !capture.motionRecordings.isEmpty {
                Section {
                    ForEach(capture.motionRecordings) { item in
                        Button {
                            steps = item.countedSteps.map(String.init) ?? ""
                            counting = item
                        } label: {
                            LabeledContent {
                                Text(item.countedSteps.map { "\($0) steps" } ?? "Add steps")
                            } label: {
                                Text(item.kind.name)
                                Text("\(item.started.formatted(.dateTime.month(.abbreviated).day().hour().minute())) · \(item.packets) s of motion")
                                if let result = item.estimateText { Text(result) }
                            }
                        }
                        .tint(.primary)
                    }
                } header: {
                    Text("Recordings")
                } footer: {
                    if capture.countsSteps {
                        Text("HaRVest’s step count is experimental. It hasn’t been checked on a real strap yet.")
                    }
                }
            }
            Section {
                Label(capture.streamingMotion ? "Recording motion now" : "Not moving right now, or not connected",
                      systemImage: "waveform.path.ecg")
                    .font(.footnote).foregroundStyle(.secondary)
                if let file = capture.trainingExport {
                    ShareLink(item: file) { Label("Share training data", systemImage: "square.and.arrow.up") }
                } else {
                    Button(capture.exportingTraining ? "Preparing…" : "Prepare training data", action: capture.exportTrainingData)
                        .disabled(capture.exportingTraining || capture.motionArchiveBytes == 0)
                }
                if let message = capture.trainingMessage {
                    Text(message).font(.footnote).foregroundStyle(.secondary)
                }
            } header: {
                Text("Training data")
            } footer: {
                Text("Motion records by itself while you move and during workouts. After a still minute it rests, then checks for movement every 30 seconds, or every minute at night. It stops at 20% strap battery, so charge the strap often. Workouts you log or confirm become the labels. The export is private health data.")
            }
            Section {
                LabeledContent("Stored on this iPhone", value: capture.motionArchiveBytes.formatted(.byteCount(style: .file)))
                if let file = capture.motionExport {
                    ShareLink(item: file) { Label("Share motion file", systemImage: "square.and.arrow.up") }
                } else {
                    Button(capture.exportingMotion ? "Preparing…" : "Prepare motion file", action: capture.exportMotion)
                        .disabled(capture.exportingMotion || capture.motionArchiveBytes == 0)
                }
            } header: {
                Text("Raw motion")
            } footer: {
                Text("Keeps every motion packet the strap sends so step counting can be improved later. It isn’t included in HaRVest’s backups.")
            }
        }
        .scrollContentBackground(.hidden)
        .background(StrapPalette.background)
        .navigationTitle("Motion recording")
        .onAppear(perform: capture.refreshMotionRecordings)
        .alert("Steps you counted", isPresented: Binding(get: { counting != nil }, set: { if !$0 { counting = nil } })) {
            TextField("Steps", text: $steps)
                #if os(iOS)
                .keyboardType(.numberPad)
                #endif
            Button("Save") { if let counting { capture.setCountedSteps(Int(steps), for: counting.id) } }
            Button("Cancel", role: .cancel) {}
        }
    }
}
