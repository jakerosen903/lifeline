import PhotosUI
import SwiftUI

/// The system picker shares only the selected image. The scripted source also waits for a tap.
struct AllPhotosPicker: View {
    let viewModel: PhotoStoryStartViewModel
    let pickPhotoPath: String?
    @State private var selection: [PhotosPickerItem] = []

    var body: some View {
        if let pickPhotoPath {
            Button("Choose a photo", systemImage: "photo") {
                viewModel.select(.file(URL(fileURLWithPath: pickPhotoPath)))
            }
            .accessibilityIdentifier("photo.choose")
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            // Deliver the tap without dismissing the enclosing story sheet. Change photo builds a fresh picker.
            PhotosPicker(selection: $selection, maxSelectionCount: 1, selectionBehavior: .continuous,
                         matching: .images, preferredItemEncoding: .current, photoLibrary: .shared()) {
                Text("All photos")
            }
            .photosPickerStyle(.inline)
            // Only the bottom bar (Cancel and Add) goes: the sheet has its own Cancel, and one photo at a time needs no Add.
            // The top keeps Photos and Collections and search, the person's only way to albums here without access.
            .photosPickerAccessoryVisibility(.hidden, edges: .bottom)
            .disabled(viewModel.isAdding)
            .onChange(of: selection) { _, items in
                guard let item = items.first else { return }
                viewModel.select(.picker(item))
            }
        }
    }
}
