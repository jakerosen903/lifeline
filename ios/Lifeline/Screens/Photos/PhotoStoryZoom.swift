import SwiftUI
import UIKit

/// The preview is the only image here. Zoom never requests another copy from Photos.
struct PhotoStoryZoom: View {
    let image: UIImage
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            ZoomablePhoto(image: image)
                .background(.black)
                .navigationTitle("Photo")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Done") { dismiss() }.accessibilityIdentifier("photo.zoomDone")
                    }
                }
        }
        .preferredColorScheme(.dark)
    }
}

private struct ZoomablePhoto: UIViewRepresentable {
    let image: UIImage

    func makeUIView(context: Context) -> PhotoScrollView { PhotoScrollView(image: image) }
    func updateUIView(_ uiView: PhotoScrollView, context: Context) {}

    final class PhotoScrollView: UIScrollView, UIScrollViewDelegate {
        private let picture: UIImageView
        private var lastSize = CGSize.zero

        init(image: UIImage) {
            picture = UIImageView(image: image)
            super.init(frame: .zero)
            delegate = self
            contentInsetAdjustmentBehavior = .never
            maximumZoomScale = 5
            picture.contentMode = .scaleAspectFit
            picture.isAccessibilityElement = true
            picture.accessibilityLabel = "Photo for this story"
            addSubview(picture)
            let tap = UITapGestureRecognizer(target: self, action: #selector(toggleZoom))
            tap.numberOfTapsRequired = 2
            addGestureRecognizer(tap)
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { fatalError() }

        override func layoutSubviews() {
            super.layoutSubviews()
            guard bounds.size != lastSize, !bounds.isEmpty, let image = picture.image else { return }
            lastSize = bounds.size
            zoomScale = 1
            let scale = min(bounds.width / image.size.width, bounds.height / image.size.height)
            picture.frame = CGRect(x: 0, y: 0, width: image.size.width * scale, height: image.size.height * scale)
            contentSize = picture.bounds.size
            centerImage()
        }

        func viewForZooming(in scrollView: UIScrollView) -> UIView? { picture }
        func scrollViewDidZoom(_ scrollView: UIScrollView) { centerImage() }

        private func centerImage() {
            let dx = max(0, (bounds.width - picture.frame.width) / 2)
            let dy = max(0, (bounds.height - picture.frame.height) / 2)
            contentInset = UIEdgeInsets(top: dy, left: dx, bottom: dy, right: dx)
        }

        @objc private func toggleZoom(_ tap: UITapGestureRecognizer) {
            if zoomScale > 1 {
                setZoomScale(1, animated: true)
            } else {
                let point = tap.location(in: picture)
                let size = CGSize(width: bounds.width / 3, height: bounds.height / 3)
                zoom(to: CGRect(x: point.x - size.width / 2, y: point.y - size.height / 2,
                                width: size.width, height: size.height), animated: true)
            }
        }
    }
}
