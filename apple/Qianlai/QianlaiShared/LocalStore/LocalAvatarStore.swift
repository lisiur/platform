//
//  LocalAvatarStore.swift
//  Qianlai
//

import Foundation

/// Member avatar thumbnails (ISSUE-639): JPEG bytes on disk, one file per
/// member row, the roster row carries the file name (`avatar` column, v8).
/// Mirrors `LocalAttachmentStore.directory()`'s home rule — App Group
/// container on iOS/xrOS, Application Support when the entitlement is
/// missing — under a `avatars/` directory of its own so the attachment
/// sweep paths can never touch a member's face. The bytes ride the
/// ledgerMember CKRecord as an inline Data field (thumbnails are an order
/// of magnitude below the record-size budget — no CKAsset, no temp file,
/// no separate deletion queue) and the backup zip's `members/` entries.
nonisolated final class LocalAvatarStore {
    /// The `avatar` column's file-name convention — stable per member row
    /// id, so a re-set avatar overwrites in place and a rename never moves
    /// a file.
    static func fileName(memberRowId: String) -> String {
        "M\(memberRowId).jpg"
    }

    /// The avatars directory (created on demand). Same degradation ladder
    /// as the attachments store.
    static func directory() throws -> URL {
        #if os(iOS) || os(xrOS)
        if let container = FileManager.default.containerURL(
            forSecurityApplicationGroupIdentifier: WidgetAppGroup.suiteName
        ) {
            let directory = container
                .appendingPathComponent("Qianlai", isDirectory: true)
                .appendingPathComponent("avatars", isDirectory: true)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            return directory
        }
        #endif
        guard
            let support = FileManager.default.urls(
                for: .applicationSupportDirectory, in: .userDomainMask
            ).first
        else {
            throw LocalStoreError.storageUnavailable
        }
        let directory = support
            .appendingPathComponent("Qianlai", isDirectory: true)
            .appendingPathComponent("avatars", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory
    }

    /// Writes (or overwrites) one member's thumbnail. Returns the file
    /// name the roster row stores. Write failures throw — the caller
    /// decides whether the roster write proceeds without an avatar.
    @discardableResult
    func write(memberRowId: String, data: Data) throws -> String {
        let name = Self.fileName(memberRowId: memberRowId)
        try write(fileName: name, data: data)
        return name
    }

    /// Writes bytes under an explicit file name (the sync-apply path —
    /// the fetched record's reference decides the name, so a write
    /// failure never flips the row's reference).
    func write(fileName: String, data: Data) throws {
        let target = try Self.directory().appendingPathComponent(fileName)
        try data.write(to: target, options: .atomic)
    }

    /// One member's thumbnail bytes, when the file exists.
    func data(fileName: String) -> Data? {
        guard
            let directory = try? Self.directory()
        else { return nil }
        return try? Data(contentsOf: directory.appendingPathComponent(fileName))
    }

    /// Removes one member's thumbnail (missing file = already gone).
    func remove(fileName: String?) {
        guard let fileName,
              let directory = try? Self.directory()
        else { return }
        try? FileManager.default.removeItem(at: directory.appendingPathComponent(fileName))
    }
}
