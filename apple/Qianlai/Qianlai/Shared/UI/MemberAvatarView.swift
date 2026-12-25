//
//  MemberAvatarView.swift
//  Qianlai
//

import SwiftUI

/// Session-scoped in-memory cache for member avatar thumbnails (ISSUE-639).
/// The bytes live in the local avatar store, so a read-per-view would
/// re-open and re-decode on every row; this collapses that to one read
/// per avatar per session (the attachment cache's shape, one directory
/// over).
///
/// The key is the avatar FILE NAME: the bytes behind a canonical
/// `M<rowId>.jpg` name can be re-set in place, so a replaced thumbnail
/// re-reads when the entry is re-created — the view keys its task on the
/// file name, and the roster's member edits always re-render through
/// fresh identities. Missing files (a no-photos import, a cleared
/// reference) read nil and never cache — the initial circle shows and the
/// next appearance retries.
@MainActor
final class MemberAvatarCache {
    static let shared = MemberAvatarCache()

    private let images = NSCache<NSString, PlatformImage>()

    init() {
        images.countLimit = 200
    }

    /// The cached thumbnail for an avatar file name, reading the local
    /// store once on first ask.
    func image(for fileName: String) async -> PlatformImage? {
        if let cached = images.object(forKey: fileName as NSString) {
            return cached
        }
        return await Task.detached(priority: .userInitiated) { [fileName] () -> PlatformImage? in
            guard let data = LocalAvatarStore().data(fileName: fileName) else { return nil }
            return PlatformImage(data: data)
        }.value
    }
}

/// One member's avatar: the photo when the roster row carries a file
/// reference (loaded through the cache), else the initial circle — the
/// shared look every member surface uses (participant picker, funnel
/// filter, entry rows, member turnover, settlement card). Photo missing /
/// load pending falls back to the circle, never a blank.
struct MemberAvatarView: View {
    let avatarFile: String?
    let displayName: String
    var diameter: CGFloat = 36

    @State private var image: PlatformImage?

    private var initial: String {
        String(displayName.prefix(1)).uppercased()
    }

    var body: some View {
        Group {
            if let image {
                Image(platformImage: image)
                    .resizable()
                    .aspectRatio(contentMode: .fill)
            } else {
                Text(initial)
                    .font(.system(size: diameter * 0.38, weight: .semibold))
                    .foregroundStyle(.white)
            }
        }
        .frame(width: diameter, height: diameter)
        .background(Circle().fill(Color.accentColor.opacity(image == nil ? 0.85 : 0)))
        .clipShape(Circle())
        .task(id: avatarFile) {
            image = nil
            guard let avatarFile else { return }
            image = await MemberAvatarCache.shared.image(for: avatarFile)
        }
    }
}
