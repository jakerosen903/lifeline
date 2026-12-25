import Testing
@testable import LifelineKit

@Test func openingPhotoStoriesRequiresNoLibraryAccess() {
    #expect(PhotoStoryStart.initial == .picker)
}

@Test func explicitFavoritesRequestRespectsCurrentAccess() {
    #expect(PhotoStoryStart.favorites(access: .notAsked, photoCount: 0) == .explain, "the Favorites tap explains before the system asks")
    #expect(PhotoStoryStart.favorites(access: .full, photoCount: 3) == .grid(heading: "Your favorites"))
    #expect(PhotoStoryStart.favorites(access: .limited, photoCount: 2) == .grid(heading: "Photos you allowed"))
    #expect(PhotoStoryStart.favorites(access: .full, photoCount: 0) == .picker, "an empty Favorites album opens the picker")
    #expect(PhotoStoryStart.favorites(access: .limited, photoCount: 0) == .picker, "nothing allowed opens the picker")
    #expect(PhotoStoryStart.favorites(access: .none, photoCount: 5) == .picker, "no access opens the picker and asks nothing")
}
