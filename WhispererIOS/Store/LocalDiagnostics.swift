//
//  LocalDiagnostics.swift
//  WhispererIOS
//
//  Sanitized support bundle (spec S16). Contains only: app version/build, device
//  model identifier, OS version, active model id/version, free disk, recording
//  counts by status and the last 50 error codes with their stage and duration.
//  Never titles, transcripts, file names, audio, or free-form error messages.
//

import Foundation

/// Ring buffer of the last 50 content-free error codes. Codes and stages are
/// restricted to `[A-Za-z0-9._-]{1,48}`; anything else is replaced by "invalid"
/// so free-form text can never leak in.
nonisolated final class DiagnosticsLog: @unchecked Sendable {
    nonisolated struct Entry: Codable, Equatable, Sendable {
        var code: String
        var stage: String
        /// Rounded to 0.1 s; nil when unknown.
        var duration: Double?
        var date: Date
    }

    static let shared = DiagnosticsLog()
    static let capacity = 50

    private let lock = NSLock()
    private let defaults: UserDefaults
    private let key: String

    init(defaults: UserDefaults = .standard, key: String = "ios.diagnostics.errorLog") {
        self.defaults = defaults
        self.key = key
    }

    static func record(code: String, stage: String, duration: TimeInterval? = nil) {
        shared.record(code: code, stage: stage, duration: duration)
    }

    static func record(_ code: WhispererErrorCode, stage: JobStage, duration: TimeInterval? = nil) {
        shared.record(code: code.rawValue, stage: stage.rawValue, duration: duration)
    }

    func record(code: String, stage: String, duration: TimeInterval?, at date: Date = Date()) {
        let entry = Entry(code: Self.sanitize(code), stage: Self.sanitize(stage),
                          duration: duration.flatMap { $0.isFinite ? ($0 * 10).rounded() / 10 : nil }, date: date)
        lock.lock(); defer { lock.unlock() }
        var list = loadUnlocked()
        list.append(entry)
        if list.count > Self.capacity { list.removeFirst(list.count - Self.capacity) }
        if let data = try? JSONEncoder().encode(list) { defaults.set(data, forKey: key) }
    }

    func entries() -> [Entry] {
        lock.lock(); defer { lock.unlock() }
        return loadUnlocked()
    }

    func clear() {
        lock.lock(); defer { lock.unlock() }
        defaults.removeObject(forKey: key)
    }

    private func loadUnlocked() -> [Entry] {
        guard let data = defaults.data(forKey: key) else { return [] }
        return (try? JSONDecoder().decode([Entry].self, from: data)) ?? []
    }

    static func sanitize(_ token: String) -> String {
        let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789._-")
        guard !token.isEmpty, token.count <= 48,
              token.unicodeScalars.allSatisfy({ allowed.contains($0) }) else { return "invalid" }
        return token
    }
}

nonisolated struct LocalDiagnostics: DiagnosticsService {
    let library: any LibraryStore
    var log: DiagnosticsLog = .shared
    var bundle: Bundle = .main

    func supportBundle() async -> String {
        var lines: [String] = ["Whisperer support information",
                               "This report contains no transcripts, titles, audio or file names.", ""]
        let version = bundle.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "?"
        let build = bundle.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "?"
        let os = ProcessInfo.processInfo.operatingSystemVersion
        lines.append("app: \(version) (\(build))")
        lines.append("device: \(Self.deviceIdentifier())")
        lines.append("os: iOS \(os.majorVersion).\(os.minorVersion).\(os.patchVersion)")
        lines.append("thermal: \(Self.thermalName(ProcessInfo.processInfo.thermalState))")
        lines.append("free disk: \(Self.freeDiskBytes().map { ByteCountFormatter.string(fromByteCount: $0, countStyle: .file) } ?? "unknown")")

        let installs = (try? await library.modelInstalls()) ?? []
        if let active = installs.first(where: \.isActive) {
            lines.append("active model: \(DiagnosticsLog.sanitize(active.id)) \(DiagnosticsLog.sanitize(active.version)) [\(active.state.rawValue)]")
        } else {
            lines.append("active model: apple-speech (system)")
        }
        for install in installs where !install.isActive {
            lines.append("model: \(DiagnosticsLog.sanitize(install.id)) \(DiagnosticsLog.sanitize(install.version)) [\(install.state.rawValue)]")
        }

        let recordings = (try? await library.recordings(filter: .all, limit: nil)) ?? []
        lines.append("")
        lines.append("recordings: \(recordings.count)")
        let byStatus = Dictionary(grouping: recordings, by: \.status)
        for status in RecordingStatus.allCases {
            if let count = byStatus[status]?.count, count > 0 { lines.append("  \(status.rawValue): \(count)") }
        }
        let byKind = Dictionary(grouping: recordings, by: \.kind)
        for kind in RecordingKind.allCases {
            if let count = byKind[kind]?.count, count > 0 { lines.append("  kind \(kind.rawValue): \(count)") }
        }
        let codes = recordings.compactMap(\.errorCode).map(DiagnosticsLog.sanitize)
        if !codes.isEmpty {
            let counts = Dictionary(grouping: codes, by: { $0 }).map { "\($0.key)×\($0.value.count)" }.sorted()
            lines.append("  error codes on recordings: \(counts.joined(separator: ", "))")
        }

        let jobs = (try? await library.pendingJobs()) ?? []
        lines.append("pending jobs: \(jobs.count)")

        let entries = log.entries()
        lines.append("")
        lines.append("recent errors (\(entries.count), newest last):")
        if entries.isEmpty { lines.append("  none") }
        let formatter = ISO8601DateFormatter()
        for entry in entries {
            let duration = entry.duration.map { String(format: " %.1fs", $0) } ?? ""
            lines.append("  \(formatter.string(from: entry.date)) \(entry.stage) \(entry.code)\(duration)")
        }
        return lines.joined(separator: "\n")
    }

    static func deviceIdentifier() -> String {
        var info = utsname()
        uname(&info)
        let machine = withUnsafeBytes(of: &info.machine) { raw in
            String(decoding: raw.prefix(while: { $0 != 0 }), as: UTF8.self)
        }
        return DiagnosticsLog.sanitize(machine.replacingOccurrences(of: ",", with: "."))
    }

    static func freeDiskBytes() -> Int64? {
        let url = URL(fileURLWithPath: NSHomeDirectory())
        let values = try? url.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
        return values?.volumeAvailableCapacityForImportantUsage
    }

    private static func thermalName(_ state: ProcessInfo.ThermalState) -> String {
        switch state {
        case .nominal: "nominal"
        case .fair: "fair"
        case .serious: "serious"
        case .critical: "critical"
        @unknown default: "unknown"
        }
    }
}
