import Foundation

/// Where a session began: from a tab's own record button, from a person, place or thing's page, or from a photo.
public enum SessionOrigin: String, Codable, Sendable {
    case tab, page, photo
}

/// A verified file. Nil on a session means the file has not been verified.
public enum AudioOutcome: String, Codable, Sendable {
    case complete, partial
}

/// One recording. The row exists from the moment recording starts so a crash
/// leaves evidence; `endedAt` is nil until the session lands.
public struct Session: Codable, Sendable, Equatable, Identifiable {
    public var id: SessionID
    public var startedAt: Date
    public var endedAt: Date?
    /// File name inside the audio directory, not an absolute path, so the
    /// container can move between installs.
    public var audioPath: String
    public var audioOutcome: AudioOutcome?
    public var verifiedDurationMs: Milliseconds?
    /// True when on-device speech was unavailable or stopped early. Nil for older sessions.
    public var transcriptionUnavailable: Bool?
    /// JSON array of stage changes. "[]" until M4 fills it.
    public var stageLog: String
    public var landingChoiceMade: Bool
    /// A quick story or settling in (M4). Older rows read as quick.
    public var kind: SessionKind
    /// "Hide today from the timeline": memories kept from this session later are hidden too.
    public var hiddenFromTimeline: Bool
    /// The person, place or thing a page-started session is about. Nil from a tab, or once the subject is deleted.
    public var subjectEntityID: EntityID?
    /// The photo a photo-started session is about. A session is a home for the photo; nil when none, or once the photo row is gone.
    public var subjectPhotoID: PhotoID?
    public var startedFrom: SessionOrigin
    /// The owner tapped "Done" on this photo story's "Also show this photo on" part. A new story starts open.
    public var photoPagesDone: Bool

    public init(id: SessionID, startedAt: Date, endedAt: Date?, audioPath: String, stageLog: String, landingChoiceMade: Bool,
                kind: SessionKind = .quick, hiddenFromTimeline: Bool = false,
                subjectEntityID: EntityID? = nil, subjectPhotoID: PhotoID? = nil, startedFrom: SessionOrigin = .tab,
                photoPagesDone: Bool = false) {
        self.id = id
        self.startedAt = startedAt
        self.endedAt = endedAt
        self.audioPath = audioPath
        self.stageLog = stageLog
        self.landingChoiceMade = landingChoiceMade
        self.kind = kind
        self.hiddenFromTimeline = hiddenFromTimeline
        self.subjectEntityID = subjectEntityID
        self.subjectPhotoID = subjectPhotoID
        self.startedFrom = startedFrom
        self.photoPagesDone = photoPagesDone
    }
}

public enum SegmentStatus: String, Codable, Sendable {
    case pending, extracted, failed, localOnly
}

/// One completed thought: a span of the session file with its transcript.
public struct Segment: Codable, Sendable, Equatable, Identifiable {
    public var id: SegmentID
    public var sessionID: SessionID
    public var index: Int
    public var startMs: Milliseconds
    public var endMs: Milliseconds
    public var text: String
    public var status: SegmentStatus

    public init(id: SegmentID, sessionID: SessionID, index: Int, startMs: Milliseconds, endMs: Milliseconds, text: String, status: SegmentStatus) {
        self.id = id
        self.sessionID = sessionID
        self.index = index
        self.startMs = startMs
        self.endMs = endMs
        self.text = text
        self.status = status
    }

    public var range: MsRange { MsRange(start: startMs, end: endMs) }
}

/// One transcribed word with its span in the session file.
public struct Word: Codable, Sendable, Equatable {
    public var segmentID: SegmentID
    public var index: Int
    public var text: String
    public var startMs: Milliseconds
    public var endMs: Milliseconds

    public init(segmentID: SegmentID, index: Int, text: String, startMs: Milliseconds, endMs: Milliseconds) {
        self.segmentID = segmentID
        self.index = index
        self.text = text
        self.startMs = startMs
        self.endMs = endMs
    }
}
