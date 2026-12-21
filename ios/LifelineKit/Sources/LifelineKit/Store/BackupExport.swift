import Foundation

/// One temporary archive awaiting the person's choice of a destination in Files.
/// Preparing it says nothing about whether the person saved a copy.
public final class BackupExport: Sendable {
    public struct Receipt: Codable, Equatable, Sendable {
        public let at: Date
        public let bytes: Int64
    }

    public let file: URL
    public let unreadableAudio: Int
    public let unreadablePhotos: Int
    public var isComplete: Bool { unreadableAudio == 0 && unreadablePhotos == 0 }
    private let folder: URL
    private let root: URL
    private let bytes: Int64

    // Keep the receipt local to this archive. It is never zipped, so a restore starts
    // with no receipt. Old UserDefaults dates came from unconfirmed exports.
    static let receiptName = "last-export.json"

    private static func receiptURL(under root: URL) -> URL {
        AudioLocation.rootDirectory(under: root).appending(path: receiptName)
    }

    public static func lastReceipt(under root: URL) -> Receipt? {
        guard let data = try? Data(contentsOf: receiptURL(under: root)) else { return nil }
        return try? JSONDecoder().decode(Receipt.self, from: data)
    }

    public init(root: URL, appVersion: String, database: AppDatabase,
                progress: @Sendable (String) -> Void = { _ in }) throws {
        let fm = FileManager.default
        let folder = fm.temporaryDirectory.appending(path: "lifeline-export-\(UUID().uuidString)", directoryHint: .isDirectory)
        let file = folder.appending(path: Backup.defaultFileName())
        do {
            let manifest = try Backup.export(root: root, appVersion: appVersion, to: file, database: database, progress: progress)
            unreadableAudio = manifest.unreadableAudio ?? 0
            unreadablePhotos = manifest.unreadablePhotos ?? 0
            guard let size = try file.resourceValues(forKeys: [.fileSizeKey]).fileSize, size > 0 else {
                throw Backup.Error.incomplete
            }
            self.root = root
            self.folder = folder
            if unreadableAudio == 0 && unreadablePhotos == 0 {
                self.file = file
            } else {
                let rescue = folder.appending(path: "Lifeline-rescue-\(Backup.day(.now)).lifeline")
                try fm.moveItem(at: file, to: rescue)
                self.file = rescue
            }
            self.bytes = Int64(size)
        } catch {
            try? fm.removeItem(at: folder)
            throw error
        }
    }

    /// Files reports success after writing to the selected destination. Cancellation
    /// (nil) and write failures leave the previous receipt alone.
    public func finish(_ result: Result<URL, any Error>?, at date: Date = .now) throws -> Receipt? {
        defer { discard() }
        guard let result else { return nil }
        let destination = try result.get()
        guard destination != file, FileManager.default.fileExists(atPath: file.path) else { throw Backup.Error.incomplete }
        guard isComplete else { return nil }
        let receipt = Receipt(at: date, bytes: bytes)
        try JSONEncoder().encode(receipt).write(to: Self.receiptURL(under: root), options: .atomic)
        return receipt
    }

    private func discard() {
        try? FileManager.default.removeItem(at: folder)
    }

    // Settings can close before preparation finishes, without ever presenting Files.
    deinit { discard() }
}
