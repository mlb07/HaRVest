import Foundation
import SwiftUI
import UniformTypeIdentifiers

final class HarvestBackup: ObservableObject {
    @Published private(set) var latest: Date?
    @Published private(set) var message: String?
    @Published private(set) var folderName: String?
    @Published private(set) var busy = false
    let databaseDirectory: URL?
    let defaults: UserDefaults
    private let queue = DispatchQueue(label: "local.harvest.backup", qos: .utility)
    private let folderKey = "harvest.backupFolder"
    private var lastAttempt: Date?

    init(directory: URL?, defaults: UserDefaults) {
        databaseDirectory = directory
        self.defaults = defaults
        latest = defaults.object(forKey: "harvest.backupDate") as? Date
        folderName = defaults.string(forKey: "harvest.backupFolderName")
    }

    var file: URL? {
        let directory = databaseDirectory ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)
            .first.map(StoredData.folder)
        return directory?.appendingPathComponent("HaRVest Backup.sqlite")
    }

    func chooseFolder(_ url: URL) {
        let accessible = url.startAccessingSecurityScopedResource()
        defer { if accessible { url.stopAccessingSecurityScopedResource() } }
        do {
            #if os(macOS)
            let bookmark = try url.bookmarkData(options: .withSecurityScope)
            #else
            let bookmark = try url.bookmarkData()
            #endif
            defaults.set(bookmark, forKey: folderKey)
            defaults.set(url.lastPathComponent, forKey: "harvest.backupFolderName")
            folderName = url.lastPathComponent
            refresh(force: true)
        } catch { message = "HaRVest couldn’t keep access to that folder." }
    }

    func clearFolder() {
        defaults.removeObject(forKey: folderKey)
        defaults.removeObject(forKey: "harvest.backupFolderName")
        folderName = nil
        message = nil
    }

    func refresh(force: Bool = false) {
        let now = Date()
        guard !busy, let file, force || (
            now.timeIntervalSince(latest ?? .distantPast) >= 86_400 &&
                now.timeIntervalSince(lastAttempt ?? .distantPast) >= 600
        ) else { return }
        busy = true
        lastAttempt = now
        let directory = databaseDirectory
        let bookmark = defaults.data(forKey: folderKey)
        queue.async { [weak self] in
            do {
                let store = try HeartHistory(directory: directory)
                if let archive = Bundle.main.url(forResource: "RecoveryProfile", withExtension: "json"),
                   let data = try? Data(contentsOf: archive) {
                    try store.saveAppRecord(data, key: "backup.recoveryProfile")
                }
                try store.makeBackup(at: file)
                let mirrored = Result {
                    if let bookmark { try Self.mirror(file: file, bookmark: bookmark) }
                }
                DispatchQueue.main.async { [weak self] in
                    guard let self else { return }
                    self.busy = false
                    self.latest = now
                    self.defaults.set(now, forKey: "harvest.backupDate")
                    if case .failure = mirrored {
                        self.message = "Saved on this iPhone. HaRVest couldn’t update the selected folder."
                    } else {
                        self.message = nil
                    }
                }
            } catch {
                DispatchQueue.main.async { [weak self] in
                    self?.busy = false
                    self?.message = "HaRVest couldn’t create an up-to-date backup."
                }
            }
        }
    }

    private static func mirror(file: URL, bookmark: Data) throws {
        var stale = false
        #if os(macOS)
        let folder = try URL(resolvingBookmarkData: bookmark, options: [.withSecurityScope, .withoutUI], bookmarkDataIsStale: &stale)
        #else
        let folder = try URL(resolvingBookmarkData: bookmark, options: [.withoutUI], bookmarkDataIsStale: &stale)
        #endif
        guard !stale else { throw CocoaError(.fileWriteNoPermission) }
        let accessible = folder.startAccessingSecurityScopedResource()
        defer { if accessible { folder.stopAccessingSecurityScopedResource() } }
        var coordinatorError: NSError?
        var writeError: Error?
        let destination = folder.appendingPathComponent(file.lastPathComponent)
        NSFileCoordinator().coordinate(writingItemAt: destination, options: .forReplacing, error: &coordinatorError) { url in
            do {
                let snapshot = try Data(contentsOf: file, options: .mappedIfSafe)
                try snapshot.write(to: url, options: .atomic)
            } catch { writeError = error }
        }
        if let error = writeError ?? coordinatorError { throw error }
    }
}

struct BackupScreen: View {
    @ObservedObject var backup: HarvestBackup
    @State private var picking = false

    var body: some View {
        List {
            Section {
                if let last = backup.latest {
                    LabeledContent("Last backup", value: last.formatted(date: .abbreviated, time: .shortened))
                }
                Button(backup.busy ? "Backing up…" : "Back up now") { backup.refresh(force: true) }
                    .disabled(backup.busy)
                if let file = backup.file, backup.latest != nil, FileManager.default.fileExists(atPath: file.path) {
                    ShareLink(item: file) { Label("Share backup copy", systemImage: "square.and.arrow.up") }
                }
                if let message = backup.message { Text(message).foregroundStyle(.secondary) }
            } footer: { Text("A protected SQLite snapshot refreshes automatically when HaRVest is opened, at most once a day.") }
            Section {
                if let name = backup.folderName {
                    LabeledContent("Additional copy", value: name)
                    Button("Stop copying to folder") { backup.clearFolder() }
                        .disabled(backup.busy)
                }
                Button("Choose backup folder", systemImage: "folder") { picking = true }
                    .disabled(backup.busy)
            } footer: { Text("Choose a Files folder to keep a copy outside the app. The backup contains your health and journal data.") }
        }
        .scrollContentBackground(.hidden)
        .background(StrapPalette.background)
        .navigationTitle("Backups")
        .fileImporter(isPresented: $picking, allowedContentTypes: [.folder]) { result in
            if case .success(let url) = result { backup.chooseFolder(url) }
        }
        .onAppear { backup.refresh() }
    }
}
