import Foundation

/// A restore that is staged and waits for the next launch to be applied (M6).
public struct PendingRestore: Sendable, Equatable {
    public var manifest: BackupManifest
    /// The prior library, saved in the app’s Documents directory.
    public var safetyCopy: URL

    public init(manifest: BackupManifest, safetyCopy: URL) { self.manifest = manifest; self.safetyCopy = safetyCopy }
}
