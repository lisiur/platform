//
//  LedgerExportActions.swift
//  Qianlai
//

import SwiftUI
import UniformTypeIdentifiers

// The export page's tap-to-run tail. The page above it is settings-only:
// nothing downloads or packs until one of these two rows is tapped.
// Share hands the finished file to the system share panel; save copies
// it into a Files location the user picks. Both taps share one cache
// keyed by the option signature, so an unchanged option set
// re-presents the same file instead of running a second export.

/// Which tap started the current export. The cache is keyed by options,
/// not by action — both taps reuse the same finished file.
enum ExportAction {
    case share
    case save
}

/// A finished export remembered for re-presentation: the option
/// signature it was built from, and the file it produced. Per visit.
struct ExportedFile: Equatable {
    let signature: String
    let url: URL
}

/// The tap flow around the two export actions — the tap whose export is
/// in flight, and the finished file remembered for re-presentation — as
/// a plain value the page owns. It must live OUTSIDE the List: a
/// List-embedded section is lazily torn down and rebuilt, and that
/// reset dropped an in-flight export's completion along with the cache
/// (ISSUE-404), the same mechanism that pulled the presented sheet's
/// item back to nil (ISSUE-386, presentation state moved out first).
struct ExportTapFlow {
    private(set) var cached: ExportedFile?
    private(set) var pendingAction: ExportAction?

    /// Marks `action` as the tap whose export is in flight. A completion
    /// from an earlier tap no longer matches and is dropped by `finish`.
    mutating func begin(_ action: ExportAction) {
        pendingAction = action
    }

    /// Judges an export completion with the guards the tap flow always
    /// applied, in order: the pending action must still match (a newer
    /// `begin` owns the flow) → pending is cleared → a failed export
    /// (nil result) is dropped → a file built from options that changed
    /// mid-export is dropped. On success the file enters the cache and
    /// the presentation request comes back; any failed guard returns nil
    /// and the completion is discarded.
    mutating func finish(
        action: ExportAction, capturedSignature: String,
        currentSignature: String, result: URL?
    ) -> (action: ExportAction, url: URL)? {
        guard pendingAction == action else { return nil }
        pendingAction = nil
        guard let url = result else { return nil }
        guard currentSignature == capturedSignature else { return nil }
        cached = ExportedFile(signature: capturedSignature, url: url)
        return (action: action, url: url)
    }

    /// The cached file for an unchanged option signature — tapping again
    /// re-presents it instantly instead of running a second export.
    func cachedExport(for signature: String) -> URL? {
        guard let cached, cached.signature == signature else { return nil }
        return cached.url
    }
}

/// A file to share, wrapped for `.sheet(item:)`.
struct ExportShareRequest: Identifiable {
    let id = UUID()
    let url: URL
}

/// A finished export handed to the save affordance — the Files copy
/// picker on iOS, the NSSavePanel-backed exporter on macOS. The
/// `FileDocument` conformance lets the macOS panel's write stream
/// straight from the exported file's URL instead of holding the
/// archive in memory (a photo-heavy backup can be very large).
struct ExportSaveRequest: Identifiable, FileDocument {
    let id = UUID()
    let url: URL
    let contentType: UTType

    /// The panel's default name; the content type supplies the
    /// extension.
    var defaultName: String {
        url.deletingPathExtension().lastPathComponent
    }

    init(url: URL, contentType: UTType) {
        self.url = url
        self.contentType = contentType
    }

    static var readableContentTypes: [UTType] { [.data] }
    static var writableContentTypes: [UTType] { [.data] }

    init(configuration: ReadConfiguration) throws {
        // Write-only document: nothing ever reads one back.
        throw CocoaError(.featureUnsupported)
    }

    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        // No `.immediate`: the write reads the source lazily, so the
        // archive never sits in memory.
        try FileWrapper(url: url, options: [])
    }
}

/// What the export page is presenting right now. One presentation
/// state for both actions: share and save ride the same
/// `.sheet(item:)` on the page.
enum ExportPresentation: Identifiable {
    case share(ExportShareRequest)
    case save(ExportSaveRequest)

    var id: String {
        switch self {
        case .share(let request): return "share-\(request.id.uuidString)"
        case .save(let request): return "save-\(request.id.uuidString)"
        }
    }
}

/// The export page's two action rows plus the flow around them: the
/// in-progress row and a failure row. Neither the presentation nor the
/// tap flow state is owned here — a List-embedded section is lazily
/// torn down and rebuilt, and that reset pulled the presented sheet's
/// item back to nil on device, closing the panel right after it
/// appeared (ISSUE-386 复验日志定位), and it dropped an in-flight
/// export's completion along with the cache (ISSUE-404). Both live on
/// the page, outside the List: the section drives the tap flow through
/// `flow` and hands finished exports up via `onPresent`.
struct ExportTapSection: View {
    let isExporting: Bool
    let failureMessage: String?

    /// The live option signature — read through the parent's state so a
    /// change made mid-export is visible to the completion check.
    let signature: () -> String

    /// Runs the export for the current options. nil = it failed; the
    /// store's phase carries the message.
    let export: () async -> URL?

    /// The saved file's content type, from the current options.
    let saveContentType: () -> UTType

    /// Optional footer copy under the actions.
    let footer: String?

    /// Hands a finished export up to the page, which owns the
    /// presentation.
    let onPresent: (ExportPresentation) -> Void

    /// The tap flow — the pending tap and the finished-file cache —
    /// hosted by the page outside the List, so a lazy teardown of this
    /// section can't drop either one (ISSUE-404).
    @Binding var flow: ExportTapFlow

    var body: some View {
        Section {
            if isExporting {
                HStack {
                    ProgressView()
                    Text(L10n.string("transfer.exporting", defaultValue: "Preparing your file…"))
                        .foregroundStyle(.secondary)
                }
            }
            if let failureMessage {
                Text(failureMessage)
                    .foregroundStyle(.red)
            }
            Button {
                tap(.share)
            } label: {
                Label(
                    L10n.string("transfer.export.shareAction", defaultValue: "Share"),
                    systemImage: "square.and.arrow.up"
                )
            }
            .disabled(isExporting)
            Button {
                tap(.save)
            } label: {
                Label(
                    L10n.string("transfer.export.saveAction", defaultValue: "Save to Files"),
                    systemImage: "square.and.arrow.down"
                )
            }
            .disabled(isExporting)
        } footer: {
            if let footer {
                Text(footer)
            }
        }
    }

    /// A tap runs the export only when the cached file doesn't already
    /// match the options — tapping again on an unchanged option set
    /// re-presents instantly. A file whose options changed mid-export is
    /// kept but held back: what's on screen has to match what gets
    /// shared or saved.
    private func tap(_ action: ExportAction) {
        let captured = signature()
        if let url = flow.cachedExport(for: captured) {
            present(action, url: url)
            return
        }
        flow.begin(action)
        Task {
            let url = await export()
            guard let request = flow.finish(
                action: action,
                capturedSignature: captured,
                currentSignature: signature(),
                result: url
            ) else { return }
            present(request.action, url: request.url)
        }
    }

    private func present(_ action: ExportAction, url: URL) {
        switch action {
        case .share:
            onPresent(.share(ExportShareRequest(url: url)))
        case .save:
            onPresent(.save(ExportSaveRequest(url: url, contentType: saveContentType())))
        }
    }
}

/// The presentations for a finished export. Share rides one
/// `.sheet(item:)` on both platforms; save is the Files copy picker on
/// iOS and the NSSavePanel-backed exporter on macOS. Modal, like the
/// share sheet — never embedded in a List row. The modifier attaches
/// at the PAGE level: the presentation state must live outside the
/// List, whose lazy teardown resets section-owned state (that reset
/// closed the panels on device).
struct ExportPresentations: ViewModifier {
    @Binding var presentation: ExportPresentation?

    /// The save request when one is being presented.
    private var saveRequest: ExportSaveRequest? {
        if case .save(let request) = presentation { return request }
        return nil
    }

    @ViewBuilder
    func body(content: Content) -> some View {
        #if canImport(UIKit)
        content.sheet(item: $presentation) { destination in
            switch destination {
            case .share(let request):
                ShareSheet(items: [request.url])
            case .save(let request):
                DocumentExportPicker(urls: [request.url]) {
                    presentation = nil
                }
            }
        }
        #elseif os(macOS)
        content
            .sheet(item: Binding(
                get: {
                    if case .share(let request) = presentation { return request }
                    return nil
                },
                set: { if $0 == nil { presentation = nil } }
            )) { request in
                ShareSheet(items: [request.url])
            }
            .fileExporter(
                isPresented: Binding(
                    get: { saveRequest != nil },
                    set: { if !$0 { presentation = nil } }
                ),
                document: saveRequest,
                contentType: saveRequest?.contentType ?? .data,
                defaultFilename: saveRequest?.defaultName,
                onCompletion: { _ in }
            )
        #endif
    }
}

#if canImport(UIKit)
/// The Files picker in copy-out mode. The picker is hosted in a sheet,
/// so it doesn't dismiss itself — both delegate outcomes hand back to
/// the sheet's state.
struct DocumentExportPicker: UIViewControllerRepresentable {
    let urls: [URL]
    let onDismiss: () -> Void

    func makeUIViewController(context: Context) -> UIDocumentPickerViewController {
        let controller = UIDocumentPickerViewController(forExporting: urls, asCopy: true)
        controller.delegate = context.coordinator
        return controller
    }

    func updateUIViewController(_ controller: UIDocumentPickerViewController, context: Context) {}

    func makeCoordinator() -> Coordinator {
        Coordinator(onDismiss: onDismiss)
    }

    final class Coordinator: NSObject, UIDocumentPickerDelegate {
        let onDismiss: () -> Void

        init(onDismiss: @escaping () -> Void) {
            self.onDismiss = onDismiss
        }

        func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
            onDismiss()
        }

        func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) {
            onDismiss()
        }
    }
}
#endif
