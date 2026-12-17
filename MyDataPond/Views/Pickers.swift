import SwiftUI
import UIKit
import UniformTypeIdentifiers
import QuickLook
import PondCore

/// System picker for choosing the drive's root folder (REQ-DR-1).
struct FolderPicker: UIViewControllerRepresentable {
    var onPick: (URL) -> Void
    @Environment(\.dismiss) private var dismiss

    func makeCoordinator() -> Coordinator {
        Coordinator(onPick: onPick, dismiss: { dismiss() })
    }

    func makeUIViewController(context: Context) -> UIDocumentPickerViewController {
        let picker = UIDocumentPickerViewController(forOpeningContentTypes: [.folder], asCopy: false)
        picker.allowsMultipleSelection = false
        picker.delegate = context.coordinator
        return picker
    }

    func updateUIViewController(_ uiViewController: UIDocumentPickerViewController, context: Context) {}

    final class Coordinator: NSObject, UIDocumentPickerDelegate {
        private let onPick: (URL) -> Void
        private let dismiss: () -> Void

        init(onPick: @escaping (URL) -> Void, dismiss: @escaping () -> Void) {
            self.onPick = onPick
            self.dismiss = dismiss
        }

        func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
            if let url = urls.first {
                onPick(url)
            }
            dismiss()
        }

        func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) {
            dismiss()
        }
    }
}

/// System picker for importing files/folders into the current folder (REQ-CP-3).
struct ImportPicker: UIViewControllerRepresentable {
    var onPick: ([URL]) -> Void
    @Environment(\.dismiss) private var dismiss

    func makeCoordinator() -> Coordinator {
        Coordinator(onPick: onPick, dismiss: { dismiss() })
    }

    func makeUIViewController(context: Context) -> UIDocumentPickerViewController {
        let picker = UIDocumentPickerViewController(forOpeningContentTypes: [.item], asCopy: false)
        picker.allowsMultipleSelection = true
        picker.delegate = context.coordinator
        return picker
    }

    func updateUIViewController(_ uiViewController: UIDocumentPickerViewController, context: Context) {}

    final class Coordinator: NSObject, UIDocumentPickerDelegate {
        private let onPick: ([URL]) -> Void
        private let dismiss: () -> Void

        init(onPick: @escaping ([URL]) -> Void, dismiss: @escaping () -> Void) {
            self.onPick = onPick
            self.dismiss = dismiss
        }

        func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
            onPick(urls)
            dismiss()
        }

        func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) {
            dismiss()
        }
    }
}

/// Quick Look preview for a single file (REQ-BR-4), with an
/// explicit Done button: presented bare in a sheet, video
/// playback offers no way out (swipe-down is trapped by the
/// player controls), so the close affordance must not rely on
/// the sheet gesture.
struct QuickLookPreview: View {
    var url: URL
    @Environment(\.dismiss) private var dismiss
    @State private var preparedURL: URL?
    @State private var tempFolder: URL?
    @State private var failed = false

    var body: some View {
        NavigationStack {
            Group {
                if let preparedURL {
                    QuickLookPreviewController(url: preparedURL)
                } else if failed {
                    Text("That file could not be opened for preview.")
                        .foregroundStyle(.secondary)
                        .padding()
                } else {
                    ProgressView()
                }
            }
            .ignoresSafeArea(edges: .bottom)
            .navigationTitle(url.lastPathComponent)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
        }
        .task { await prepare() }
        .onDisappear {
            if let tempFolder {
                try? FileManager.default.removeItem(at: tempFolder)
            }
        }
    }

    /// Quick Look runs out of process: security-scoped
    /// access held by the app does not reach it, so a
    /// drive/picked file previews as generic "data".
    /// Copy outside-sandbox files into the sandbox first,
    /// keeping the original name + extension.
    private func prepare() async {
        guard preparedURL == nil else { return }
        let source = url
        guard PondPreview.needsSandboxCopy(
            path: source.path, sandboxRoot: NSHomeDirectory())
        else {
            preparedURL = source
            return
        }
        let destination = PondPreview.sandboxCopyDestination(
            tempDirectory: FileManager.default.temporaryDirectory,
            fileName: source.lastPathComponent,
            unique: "preview-\(UUID().uuidString)")
        let copied = await Task.detached(priority: .userInitiated) {
            () -> Bool in
            let fm = FileManager.default
            guard fm.isReadableFile(atPath: source.path) else {
                return false
            }
            do {
                try fm.createDirectory(
                    at: destination.deletingLastPathComponent(),
                    withIntermediateDirectories: true)
                try fm.copyItem(at: source, to: destination)
                return fm.isReadableFile(atPath: destination.path)
            } catch {
                return false
            }
        }.value
        if copied {
            tempFolder = destination.deletingLastPathComponent()
            preparedURL = destination
        } else {
            failed = true
        }
    }
}

private struct QuickLookPreviewController: UIViewControllerRepresentable {
    var url: URL

    func makeCoordinator() -> Coordinator {
        Coordinator(url: url)
    }

    func makeUIViewController(context: Context) -> QLPreviewController {
        let controller = QLPreviewController()
        controller.dataSource = context.coordinator
        return controller
    }

    func updateUIViewController(_ uiViewController: QLPreviewController, context: Context) {
        context.coordinator.url = url
        uiViewController.reloadData()
    }

    final class Coordinator: NSObject, QLPreviewControllerDataSource {
        var url: URL

        init(url: URL) {
            self.url = url
        }

        func numberOfPreviewItems(in controller: QLPreviewController) -> Int {
            1
        }

        func previewController(_ controller: QLPreviewController, previewItemAt index: Int) -> QLPreviewItem {
            url as NSURL
        }
    }
}
