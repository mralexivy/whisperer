//
//  LibrarySchema.swift
//  WhispererIOS
//
//  Versioned schema for `library.sqlite`. Add a new `SQLiteMigration` for every
//  change; never edit a shipped one.
//
//  Notes
//  • `recording` and `segment` carry an INTEGER `seq` primary key next to the
//    UUID `id` (UNIQUE). `seq` gives FTS rows deterministic rowids, so index
//    updates are O(log n) rowid deletes instead of scans:
//      segment rows        rowid = segment.seq                (positive)
//      title row           rowid = -(recording.seq * 100_000)
//      artifact item rows  rowid = -(recording.seq * 100_000 + 1 … 99_999)
//  • Recording upserts use ON CONFLICT DO UPDATE, never INSERT OR REPLACE
//    (REPLACE deletes the row and would cascade away the transcript).
//  • search_index.body holds the normalized text (SearchText.normalize);
//    `display` (UNINDEXED) keeps the original so snippets show the user's spelling.
//

import Foundation

nonisolated enum LibrarySchema {
    static let titleRowStride: Int64 = 100_000

    static let migrations: [SQLiteMigration] = [
        SQLiteMigration(version: 1, sql: v1),
        SQLiteMigration(version: 2, sql: v2),
    ]

    /// v2 (additive): provenance of merged / split transcript lines, as JSON (`SegmentLineage`).
    /// NULL for every segment that is exactly as speech recognition produced it.
    static let v2 = """
    ALTER TABLE segment ADD COLUMN lineage TEXT;
    """

    static let v1 = """
    CREATE TABLE recording (
        seq INTEGER PRIMARY KEY,
        id TEXT NOT NULL UNIQUE,
        kind TEXT NOT NULL,
        title TEXT NOT NULL,
        created_at REAL NOT NULL,
        duration REAL NOT NULL DEFAULT 0,
        status TEXT NOT NULL,
        language TEXT NOT NULL,
        detected_languages TEXT NOT NULL DEFAULT '[]',
        template TEXT NOT NULL,
        quality TEXT NOT NULL,
        audio_parts TEXT NOT NULL DEFAULT '[]',
        content_hash TEXT,
        source_file_name TEXT,
        is_favorite INTEGER NOT NULL DEFAULT 0,
        model_id TEXT,
        current_revision_id TEXT,
        error_code TEXT,
        updated_at REAL NOT NULL
    );
    CREATE INDEX recording_created_at ON recording(created_at);
    CREATE INDEX recording_content_hash ON recording(content_hash) WHERE content_hash IS NOT NULL;
    CREATE INDEX recording_status ON recording(status);

    CREATE TABLE transcript_revision (
        id TEXT PRIMARY KEY NOT NULL,
        recording_id TEXT NOT NULL REFERENCES recording(id) ON DELETE CASCADE,
        parent_id TEXT,
        model_id TEXT NOT NULL,
        model_version TEXT NOT NULL,
        created_at REAL NOT NULL,
        has_user_edits INTEGER NOT NULL DEFAULT 0
    );
    CREATE INDEX transcript_revision_recording ON transcript_revision(recording_id);

    CREATE TABLE segment (
        seq INTEGER PRIMARY KEY,
        id TEXT NOT NULL UNIQUE,
        recording_id TEXT NOT NULL REFERENCES recording(id) ON DELETE CASCADE,
        revision_id TEXT NOT NULL REFERENCES transcript_revision(id) ON DELETE CASCADE,
        key TEXT NOT NULL,
        start REAL NOT NULL,
        "end" REAL NOT NULL,
        raw_text TEXT NOT NULL,
        edited_text TEXT,
        language TEXT,
        speaker_id TEXT,
        confidence REAL
    );
    CREATE INDEX segment_revision_start ON segment(revision_id, start);
    CREATE INDEX segment_recording ON segment(recording_id);

    CREATE TABLE bookmark (
        id TEXT PRIMARY KEY NOT NULL,
        recording_id TEXT NOT NULL REFERENCES recording(id) ON DELETE CASCADE,
        time REAL NOT NULL,
        note TEXT,
        created_at REAL NOT NULL
    );
    CREATE INDEX bookmark_recording ON bookmark(recording_id, time);

    CREATE TABLE speaker_label (
        recording_id TEXT NOT NULL REFERENCES recording(id) ON DELETE CASCADE,
        speaker_id TEXT NOT NULL,
        display_name TEXT NOT NULL,
        PRIMARY KEY (recording_id, speaker_id)
    );

    CREATE TABLE artifact (
        id TEXT PRIMARY KEY NOT NULL,
        recording_id TEXT NOT NULL REFERENCES recording(id) ON DELETE CASCADE,
        revision_id TEXT NOT NULL,
        template TEXT NOT NULL,
        provider TEXT NOT NULL,
        prompt_version TEXT NOT NULL,
        created_at REAL NOT NULL,
        has_user_edits INTEGER NOT NULL DEFAULT 0,
        json TEXT NOT NULL
    );
    CREATE INDEX artifact_recording ON artifact(recording_id, created_at);

    CREATE TABLE rewrite (
        id TEXT PRIMARY KEY NOT NULL,
        recording_id TEXT NOT NULL REFERENCES recording(id) ON DELETE CASCADE,
        style TEXT NOT NULL,
        custom_instruction TEXT,
        text TEXT NOT NULL,
        provider TEXT NOT NULL,
        created_at REAL NOT NULL
    );
    CREATE INDEX rewrite_recording ON rewrite(recording_id, created_at);

    CREATE TABLE job (
        id TEXT PRIMARY KEY NOT NULL,
        recording_id TEXT NOT NULL REFERENCES recording(id) ON DELETE CASCADE,
        stage TEXT NOT NULL,
        state TEXT NOT NULL,
        idempotency_key TEXT NOT NULL UNIQUE,
        checkpoint REAL NOT NULL DEFAULT 0,
        total REAL,
        attempts INTEGER NOT NULL DEFAULT 0,
        error_code TEXT,
        updated_at REAL NOT NULL
    );
    CREATE INDEX job_recording ON job(recording_id);
    CREATE INDEX job_state ON job(state);

    CREATE TABLE model_install (
        id TEXT PRIMARY KEY NOT NULL,
        version TEXT NOT NULL,
        checksum TEXT NOT NULL,
        size_bytes INTEGER NOT NULL,
        runtime TEXT NOT NULL,
        license TEXT NOT NULL,
        state TEXT NOT NULL,
        bytes_downloaded INTEGER NOT NULL DEFAULT 0,
        is_active INTEGER NOT NULL DEFAULT 0
    );

    CREATE TABLE tombstone (
        id INTEGER PRIMARY KEY,
        recording_id TEXT,
        path TEXT NOT NULL UNIQUE,
        attempts INTEGER NOT NULL DEFAULT 0,
        created_at REAL NOT NULL,
        last_error TEXT
    );

    CREATE VIRTUAL TABLE search_index USING fts5(
        recording_id UNINDEXED,
        segment_key UNINDEXED,
        kind UNINDEXED,
        start UNINDEXED,
        body,
        display UNINDEXED,
        tokenize = 'unicode61 remove_diacritics 2'
    );
    """
}

/// `search_index.kind` values.
nonisolated enum SearchKind: String {
    case title, segment, summary, topic, decision, action, question, highlight
}
