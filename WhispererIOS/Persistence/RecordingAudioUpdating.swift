//
//  RecordingAudioUpdating.swift
//  WhispererIOS
//
//  A narrow audio-parts/duration setter the capture coordinator uses while a recording is open, so a late
//  part-start write can never revert a status that `pause`/`stop` wrote in the meantime (a whole-row
//  `upsert` would). Not in the `LibraryStore` contract; stores that lack it fall back to `upsert`.
//

import Foundation

nonisolated protocol RecordingAudioUpdating: Sendable {
    func setAudio(_ id: UUID, parts: [String], duration: TimeInterval) async throws
}

extension SQLiteLibraryStore: RecordingAudioUpdating {}
