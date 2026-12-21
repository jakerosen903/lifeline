import LifelineKit
import SwiftUI
import UniformTypeIdentifiers

/// Settings → "Your copy" saves or restores the entire archive.
struct YourCopySection: View {
    @Bindable var viewModel: BackupViewModel
    @State private var picking = false

    var body: some View {
        Section {
            Button("Save archive to Files…") { viewModel.export() }
                .disabled(!viewModel.canStart)
                .accessibilityIdentifier("settings.export")
            if let progress = viewModel.progressText {
                Label(progress, systemImage: "arrow.triangle.2.circlepath").font(.footnote).foregroundStyle(Theme.secondaryText)
                    .accessibilityIdentifier("settings.exportProgress")
            }
            if let last = viewModel.lastExportText {
                Text(last).font(.footnote).foregroundStyle(Theme.secondaryText).accessibilityIdentifier("settings.lastExport")
            }
            Button("Restore from a copy…") {
                if let path = viewModel.testRestorePath { viewModel.chose(URL(fileURLWithPath: path)) } else { picking = true }
            }
            .disabled(!viewModel.canStart)
            .accessibilityIdentifier("settings.restore")
            if let summary = viewModel.summaryText {
                VStack(alignment: .leading, spacing: 8) {
                    Text(summary).font(.footnote).foregroundStyle(Theme.ink).accessibilityIdentifier("restore.summary")
                    Text("Replace everything on this phone with this copy?").font(.subheadline)
                    Text("A copy of what is on the phone now is saved to Files first.").font(.footnote).foregroundStyle(Theme.secondaryText)
                    HStack {
                        Button("Replace", role: .destructive) { viewModel.confirmRestore() }
                            .buttonStyle(.borderedProminent)
                            .accessibilityIdentifier("restore.confirm")
                        Button("Cancel") { viewModel.cancelRestore() }.buttonStyle(.bordered)
                    }
                }
            }
            if let relaunch = viewModel.relaunchText {
                Label(relaunch, systemImage: "checkmark.circle").font(.footnote).foregroundStyle(Theme.oliveText)
                    .accessibilityIdentifier("restore.relaunch")
            }
            if let error = viewModel.error {
                Text(error).font(.footnote).foregroundStyle(.red).accessibilityIdentifier("settings.backupError")
            }
        } header: {
            Text("Your copy")
        } footer: {
            Text("Anyone with this file can read your transcripts, see your photos and listen to your recordings, including hidden ones. Save a copy somewhere else in case you lose this phone.")
        }
        .fileImporter(isPresented: $picking, allowedContentTypes: [ArchiveFile.contentType, .zip]) { result in
            if case .success(let url) = result { viewModel.chose(url) }
        }
        .fileExporter(isPresented: $viewModel.showingExporter,
                      item: viewModel.pendingExport.map { ArchiveFile(url: $0.file) },
                      contentTypes: [ArchiveFile.contentType],
                      defaultFilename: viewModel.pendingExport?.file.lastPathComponent,
                      onCompletion: { viewModel.finishExport($0) },
                      onCancellation: { viewModel.finishExport(nil) })
    }
}

/// Pass the file to the system without loading hours of recordings into memory.
private struct ArchiveFile: Transferable {
    static let contentType = UTType(exportedAs: "com.jakerosen.lifeline.archive", conformingTo: .zip)
    let url: URL

    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(exportedContentType: contentType) { SentTransferredFile($0.url) }
    }
}
