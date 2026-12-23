//
//  PrivacyManifestTests.swift
//  WhispererIOSTests
//
//  The privacy manifest must declare every required-reason API category the iOS sources and
//  the shared engine files compiled into the target actually use (App Store ITMS-91053).
//  Third-party code linked in: whisper.cpp/ggml only (clock_gettime -> SystemBootTime).
//

import Foundation
import Testing

@Suite struct PrivacyManifestTests {
    private static let root = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()

    private func manifest() throws -> [String: Set<String>] {
        let url = Self.root.appendingPathComponent("WhispererIOS/Resources/PrivacyInfo.xcprivacy")
        let plist = try #require(PropertyListSerialization.propertyList(from: Data(contentsOf: url), format: nil) as? [String: Any])
        let entries = try #require(plist["NSPrivacyAccessedAPITypes"] as? [[String: Any]])
        var out: [String: Set<String>] = [:]
        for e in entries {
            out[e["NSPrivacyAccessedAPIType"] as? String ?? ""] = Set(e["NSPrivacyAccessedAPITypeReasons"] as? [String] ?? [])
        }
        return out
    }

    private func sourceFiles() throws -> [URL] {
        var files: [URL] = []
        let fm = FileManager.default
        if let e = fm.enumerator(at: Self.root.appendingPathComponent("WhispererIOS"), includingPropertiesForKeys: nil) {
            for case let url as URL in e where ["swift", "m"].contains(url.pathExtension) { files.append(url) }
        }
        let list = try String(contentsOf: Self.root.appendingPathComponent("WhispererIOSSupport/shared-engine.txt"), encoding: .utf8)
        for line in list.split(separator: "\n") where !line.hasPrefix("#") && !line.trimmingCharacters(in: .whitespaces).isEmpty {
            files.append(Self.root.appendingPathComponent("Whisperer/" + line.trimmingCharacters(in: .whitespaces)))
        }
        return files
    }

    /// category -> regexes that mean the API is used.
    private static let usage: [String: [String]] = [
        "NSPrivacyAccessedAPICategoryUserDefaults": [#"UserDefaults"#],
        "NSPrivacyAccessedAPICategoryFileTimestamp": [#"contentModificationDate"#, #"creationDate"#, #"\.modificationDate"#,
                                                      #"\.creationDate"#, #"fileModificationDate"#, #"[^a-zA-Z_]stat\("#],
        "NSPrivacyAccessedAPICategoryDiskSpace": [#"volumeAvailableCapacity"#, #"volumeTotalCapacity"#, #"systemFreeSize"#,
                                                  #"NSFileSystemFreeSize"#, #"statfs"#],
        "NSPrivacyAccessedAPICategorySystemBootTime": [#"systemUptime"#, #"mach_absolute_time"#, #"mach_continuous_time"#,
                                                       #"clock_gettime_nsec_np"#],
    ]

    @Test func manifestDeclaresEveryCategoryTheSourcesUse() throws {
        let declared = try manifest()
        let files = try sourceFiles()
        var found: [String: String] = [:]
        for file in files {
            guard let text = try? String(contentsOf: file, encoding: .utf8) else { continue }
            let code = text.split(separator: "\n").filter { !$0.trimmingCharacters(in: .whitespaces).hasPrefix("//") }.joined(separator: "\n")
            for (category, patterns) in Self.usage where found[category] == nil {
                if patterns.contains(where: { code.range(of: $0, options: .regularExpression) != nil }) { found[category] = file.lastPathComponent }
            }
        }
        // whisper.cpp / ggml (linked static library) calls clock_gettime.
        found["NSPrivacyAccessedAPICategorySystemBootTime"] = found["NSPrivacyAccessedAPICategorySystemBootTime"] ?? "libwhispercpp.a"
        #expect(found["NSPrivacyAccessedAPICategoryUserDefaults"] != nil)
        #expect(found["NSPrivacyAccessedAPICategoryFileTimestamp"] != nil)
        #expect(found["NSPrivacyAccessedAPICategoryDiskSpace"] != nil)
        for (category, file) in found {
            #expect(declared[category]?.isEmpty == false, "\(category) is used in \(file) but not declared")
        }
    }

    @Test func diskSpaceDeclaresBothTheInAppAndTheShownToUserReason() throws {
        let reasons = try #require(try manifest()["NSPrivacyAccessedAPICategoryDiskSpace"])
        #expect(reasons.contains("E174.1") && reasons.contains("85F4.1"))
    }

    @Test func manifestCollectsNothingAndDoesNotTrack() throws {
        let url = Self.root.appendingPathComponent("WhispererIOS/Resources/PrivacyInfo.xcprivacy")
        let plist = try #require(PropertyListSerialization.propertyList(from: Data(contentsOf: url), format: nil) as? [String: Any])
        #expect(plist["NSPrivacyTracking"] as? Bool == false)
        #expect((plist["NSPrivacyCollectedDataTypes"] as? [Any])?.isEmpty == true)
    }
}
