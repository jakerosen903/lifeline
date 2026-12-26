/// A cue for finding a photo. Only a cue the person chooses affects their opening.
public enum PhotoStoryIdea: CaseIterable, Sendable {
    case offCamera, place, ordinary

    public var text: String {
        switch self {
        case .offCamera: "Find a photo where the best part happened off camera."
        case .place: "Find a place you could walk through with your eyes closed."
        case .ordinary: "Look for something ordinary you no longer see every day."
        }
    }

    public var next: Self {
        switch self {
        case .offCamera: .place
        case .place: .ordinary
        case .ordinary: .offCamera
        }
    }

    var questionID: String {
        switch self {
        case .offCamera: "v2.photo.frame"
        case .place: "v2.photo.still"
        case .ordinary: "v2.photo.detail"
        }
    }
}
