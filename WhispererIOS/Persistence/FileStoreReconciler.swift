//
//  FileStoreReconciler.swift
//  WhispererIOS
//
//  Launch-time repair (spec §7). Runs before capture or processing start:
//   (d) tombstoned deletes are retried first, and still-pending ones are skipped below.
//   (a) recordings left `recording` / `paused` / `created` with audio parts on disk
//       → `.interrupted` (the audio is safe; the user resumes or finalizes it).
//       Without any audio there is nothing to recover → `.failed(writeFailed)`.
//   (b) a recording directory with audio but no database row → a new `.interrupted`
//       meeting "Recovered recording <date>". Empty orphan directories are removed.
//   (c) jobs left `running` → `pending` (they resume from their checkpoint).
//   (e) temp exports older than one day are removed.
//

import AVFoundation
import Foundation

nonisolated struct FileStoreReconciler: LaunchReconciler {
    static let audioExtensions: Set<String> = ["caf", "m4a", "opus", "ogg", "wav", "aac", "mp3", "aif", "aiff",
                                               "flac", "mp4", "mov", "m4v"]

    let store: SQLiteLibraryStore
    let recordingsDirectory: URL
    let exportsDirectory: URL
    let exportMaxAge: TimeInterval
    let now: @Sendable () -> Date

    init(store: SQLiteLibraryStore,
         recordingsDirectory: URL? = nil,
         exportsDirectory: URL? = nil,
         exportMaxAge: TimeInterval = 24 * 60 * 60,
         now: @escaping @Sendable () -> Date = { Date() }) {
        self.store = store
        self.recordingsDirectory = recordingsDirectory ?? store.recordingsDirectory
        self.exportsDirectory = exportsDirectory ?? store.exportsDirectory
        self.exportMaxAge = exportMaxAge
        self.now = now
    }

    func reconcile() async -> ReconcileReport {
        var report = ReconcileReport()
        // (d) first: a directory whose delete is pending must never be "recovered".
        var pendingDeletes = Set<String>()
        do {
            try await store.retryTombstones()
            pendingDeletes = Set(try await store.tombstonePaths().map { URL(fileURLWithPath: $0).resolvingSymlinksInPath().path })
        } catch {
            Logger.warning("Tombstone retry failed: \(error)", subsystem: .app)
        }
        do {
            try await repairOpenRecordings(&report)
            try await recoverOrphanDirectories(&report, skipping: pendingDeletes)
            report.requeuedJobs = try await store.requeueRunningJobs()
        } catch {
            Logger.error("Reconcile failed: \(error)", subsystem: .app)
        }
        report.removedOrphans += removeStaleExports()
        Logger.info("Reconcile: recovered \(report.recoveredRecordings.count), requeued \(report.requeuedJobs), removed \(report.removedOrphans)",
                    subsystem: .app)
        return report
    }

    // (a)
    private func repairOpenRecordings(_ report: inout ReconcileReport) async throws {
        let open = try await store.recordings(withStatus: [.created, .recording, .paused])
        for var rec in open {
            let parts = audioParts(in: directory(rec.id))
            if parts.isEmpty {
                // `.created` without audio may simply not have started yet; leave it.
                guard rec.status != .created else { continue }
                try await store.setStatus(rec.id, .failed, errorCode: WhispererErrorCode.writeFailed.rawValue)
                continue
            }
            repair(parts, in: directory(rec.id))
            rec.audioParts = Array(Set(rec.audioParts).union(parts)).sorted()
            rec.duration = max(rec.duration, duration(of: parts, in: directory(rec.id)))
            rec.status = .interrupted
            rec.updatedAt = now()
            try await store.upsert(rec)
            report.recoveredRecordings.append(rec.id)
        }
    }

    // (b)
    private func recoverOrphanDirectories(_ report: inout ReconcileReport, skipping pendingDeletes: Set<String>) async throws {
        let fm = FileManager.default
        let known = try await store.allRecordingIDs().union(try await store.tombstonedRecordingIDs())
        let entries = (try? fm.contentsOfDirectory(at: recordingsDirectory,
                                                   includingPropertiesForKeys: [.isDirectoryKey, .creationDateKey],
                                                   options: [.skipsHiddenFiles])) ?? []
        for dir in entries {
            guard (try? dir.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true,
                  let id = UUID(uuidString: dir.lastPathComponent), !known.contains(id),
                  !pendingDeletes.contains(dir.resolvingSymlinksInPath().path) else { continue }
            let parts = audioParts(in: dir)
            if parts.isEmpty {
                if (try? fm.removeItem(at: dir)) != nil { report.removedOrphans += 1 }
                continue
            }
            repair(parts, in: dir)
            let created = (try? dir.resourceValues(forKeys: [.creationDateKey]))?.creationDate ?? now()
            let rec = Recording(id: id, kind: .meeting, title: "Recovered recording \(Self.titleDate(created))",
                                createdAt: created, duration: duration(of: parts, in: dir), status: .interrupted,
                                audioParts: parts, updatedAt: now())
            try await store.upsert(rec)
            report.recoveredRecordings.append(id)
        }
    }

    // (e)
    private func removeStaleExports() -> Int {
        let fm = FileManager.default
        let cutoff = now().addingTimeInterval(-exportMaxAge)
        let entries = (try? fm.contentsOfDirectory(at: exportsDirectory, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
        var removed = 0
        for url in entries {
            let modified = (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? .distantPast
            guard modified < cutoff else { continue }
            if (try? fm.removeItem(at: url)) != nil { removed += 1 }
        }
        return removed
    }

    // MARK: - Helpers

    private func directory(_ id: UUID) -> URL {
        recordingsDirectory.appendingPathComponent(id.uuidString, isDirectory: true)
    }

    /// Crash-left CAF parts still carry the open-file data size of -1; patch the real size so every reader sees
    /// the audio. A part that cannot be repaired is kept in the list (the timeline turns it into a gap).
    private func repair(_ parts: [String], in dir: URL) {
        for name in parts where name.lowercased().hasSuffix(".caf") {
            do {
                let info = try CAFPartFile.repairPart(url: dir.appendingPathComponent(name))
                if info.wasRepaired { Logger.info("Repaired audio part \(name)", subsystem: .app) }
            } catch {
                Logger.error("Audio part \(name) could not be repaired: \(error)", subsystem: .app)
            }
        }
    }

    /// Non-empty audio files in a recording directory, as names relative to it, sorted. `original.*` is the
    /// untouched import kept for "Original audio" export, never a part of the timeline.
    func audioParts(in dir: URL) -> [String] {
        let files = (try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey],
                                                                  options: [.skipsHiddenFiles])) ?? []
        return files.filter { url in
            guard Self.audioExtensions.contains(url.pathExtension.lowercased()),
                  !url.lastPathComponent.lowercased().hasPrefix("original."),
                  let v = try? url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
                  v.isRegularFile == true else { return false }
            return (v.fileSize ?? 0) > 0
        }.map(\.lastPathComponent).sorted()
    }

    /// Sum of part durations; an unreadable part counts with its file-size estimate (it becomes a gap).
    private func duration(of parts: [String], in dir: URL) -> TimeInterval {
        parts.reduce(0) { sum, name in
            guard let file = try? AVAudioFile(forReading: dir.appendingPathComponent(name)) else {
                return sum + AudioTimeline.estimatedDuration(of: dir.appendingPathComponent(name))
            }
            let rate = file.processingFormat.sampleRate
            return rate > 0 ? sum + Double(file.length) / rate : sum
        }
    }

    private static func titleDate(_ date: Date) -> String {
        date.formatted(date: .abbreviated, time: .shortened)
    }
}
