//
//  AttachmentImageCache.swift
//  Qianlai
//
//  Created by Lisiur Day on 2026/9/25.
//

import SwiftUI

/// Session-scoped in-memory cache for entry attachments (photo
/// receipts). Their bytes stage in the local attachments store, so a
/// read-per-view would re-open and re-decode on every appearance; this
/// cache collapses that to one read per attachment per session, with
/// concurrent first loads coalesced into the single read (best-effort:
/// NSCache may evict under memory pressure, and the next appearance
/// then simply re-reads).
///
/// The cache key is the attachment id: the bytes behind an id never
/// change — an entry's receipt set is replaced at save time rather than
/// edited in place.
@MainActor
final class AttachmentImageCache {
    static let shared = AttachmentImageCache()

    private let images = NSCache<NSString, PlatformImage>()
    /// Settled reads are removed as soon as they finish; a lookup that
    /// arrives while one is still running awaits it instead of stacking a
    /// second store read for the same attachment.
    private var inflight: [String: Task<PlatformImage?, Never>] = [:]

    init() {
        images.countLimit = 100
    }

    /// The cached image for an attachment id, reading it from the local
    /// store once on first ask. Failures are not cached — the next caller
    /// retries, and views show their placeholder in the meantime.
    func image(for attachmentId: String) async -> PlatformImage? {
        if let cached = images.object(forKey: attachmentId as NSString) {
            return cached
        }
        if let running = inflight[attachmentId] {
            return await running.value
        }
        let task = Task<PlatformImage?, Never> {
            defer { inflight.removeValue(forKey: attachmentId) }
            // Receipts read straight from the local attachments store —
            // no signing, no network.
            guard
                let data = await LocalStoreGateway.shared.localAttachmentData(attachmentId),
                let image = PlatformImage(data: data)
            else { return nil }
            images.setObject(image, forKey: attachmentId as NSString)
            return image
        }
        inflight[attachmentId] = task
        return await task.value
    }
}

/// Local-attachment image with a loading placeholder, fed by
/// `AttachmentImageCache` — the receipt thumbnail view. Styling (frame,
/// clip) stays with the caller; `contentMode` picks aspect-fill
/// (thumbnails, the default) or aspect-fit (the viewer).
struct CachedAttachmentImage: View {
    let attachmentId: String
    var contentMode: ContentMode = .fill

    @State private var image: PlatformImage?

    var body: some View {
        Group {
            if let image {
                Image(platformImage: image)
                    .resizable()
                    .aspectRatio(contentMode: contentMode)
            } else {
                ZStack {
                    Color.primary.opacity(0.06)
                    Image(systemName: "photo")
                        .foregroundStyle(.tertiary)
                }
            }
        }
        .task(id: attachmentId) {
            // A changed id must not keep showing the previous receipt
            // past this frame.
            image = nil
            image = await AttachmentImageCache.shared.image(for: attachmentId)
        }
    }
}
