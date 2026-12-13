import SwiftUI
import UIKit

// Only display the snapshot attached to this message. No need to reopen a
// file-provider URL, save a temporary copy or run image recognition.
struct AttachmentPreview: View {
    let item: Attachment
    @Environment(\.dismiss) private var dismiss
    @State private var copied = false

    private var fileType: String { (item.name as NSString).pathExtension.lowercased() }

    var body: some View {
        NavigationStack {
            Group {
                if let jpeg = item.jpeg {
                    PhotoPreview(data: jpeg, name: item.name)
                        .background(Color.black.ignoresSafeArea())
                } else {
                    VStack(alignment: .leading, spacing: 0) {
                        if ["pdf", "xlsx", "rtf"].contains(fileType) {
                            Text("Извлечённый текст").font(.footnote.weight(.medium))
                                .foregroundStyle(.secondary).padding(.horizontal, 20).padding(.top, 12)
                        }
                        DocumentText(text: item.text, fileType: fileType)
                    }
                }
            }
            .navigationTitle(item.name)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Закрыть", systemImage: "xmark") { dismiss() }
                }
                if item.jpeg == nil {
                    ToolbarItem(placement: .primaryAction) {
                        Button(copied ? "Скопировано" : "Скопировать текст", systemImage: copied ? "checkmark" : "doc.on.doc") {
                            UIPasteboard.general.string = item.text
                            copied = true
                        }
                    }
                }
            }
            .task(id: copied) {
                guard copied else { return }
                try? await Task.sleep(for: .seconds(1.5))
                copied = false
            }
        }
        .preferredColorScheme(item.jpeg == nil ? nil : .dark)
    }
}

private struct DocumentText: UIViewRepresentable {
    let text: String
    let fileType: String

    func makeUIView(context: Context) -> UITextView {
        let view = UITextView()
        view.isEditable = false
        view.isSelectable = true
        view.backgroundColor = .clear
        view.textColor = .label
        view.textContainerInset = UIEdgeInsets(top: 18, left: 15, bottom: 24, right: 15)
        view.adjustsFontForContentSizeCategory = true
        view.text = text
        return view
    }

    func updateUIView(_ view: UITextView, context: Context) {
        let plain = ["txt", "md", "rtf", "pdf"].contains(fileType)
        let font = plain ? UIFont.preferredFont(forTextStyle: .body) :
            UIFontMetrics(forTextStyle: .body).scaledFont(for: .monospacedSystemFont(ofSize: 15, weight: .regular))
        if view.font != font { view.font = font }
    }
}

private struct PhotoPreview: UIViewRepresentable {
    let data: Data
    let name: String

    func makeUIView(context: Context) -> PhotoScrollView {
        PhotoScrollView(data: data, name: name)
    }

    func updateUIView(_ view: PhotoScrollView, context: Context) {}
}

private final class PhotoScrollView: UIScrollView, UIScrollViewDelegate {
    private let photo: UIImageView
    private var viewport = CGSize.zero

    init(data: Data, name: String) {
        photo = UIImageView(image: UIImage(data: data))
        super.init(frame: .zero)
        delegate = self
        contentInsetAdjustmentBehavior = .never
        showsVerticalScrollIndicator = false
        showsHorizontalScrollIndicator = false
        photo.isAccessibilityElement = true
        photo.accessibilityLabel = name
        photo.accessibilityTraits = .image
        addSubview(photo)
        let tap = UITapGestureRecognizer(target: self, action: #selector(toggleZoom))
        tap.numberOfTapsRequired = 2
        addGestureRecognizer(tap)
    }

    required init?(coder: NSCoder) { nil }

    override func layoutSubviews() {
        super.layoutSubviews()
        guard viewport != bounds.size, bounds.width > 0, bounds.height > 0,
              let size = photo.image?.size, size.width > 0, size.height > 0 else { return }
        viewport = bounds.size
        let fit = min(bounds.width / size.width, bounds.height / size.height)
        maximumZoomScale = max(1, fit * 6)
        minimumZoomScale = fit
        zoomScale = fit
        centerPhoto()
    }

    func viewForZooming(in scrollView: UIScrollView) -> UIView? { photo }
    func scrollViewDidZoom(_ scrollView: UIScrollView) { centerPhoto() }

    private func centerPhoto() {
        let dx = max(0, (bounds.width - photo.frame.width) / 2)
        let dy = max(0, (bounds.height - photo.frame.height) / 2)
        contentInset = UIEdgeInsets(top: dy, left: dx, bottom: dy, right: dx)
    }

    @objc private func toggleZoom(_ tap: UITapGestureRecognizer) {
        if zoomScale > minimumZoomScale + 0.001 {
            setZoomScale(minimumZoomScale, animated: true)
        } else {
            let point = tap.location(in: photo)
            let scale = minimumZoomScale * 2.5
            let width = bounds.width / scale
            let height = bounds.height / scale
            zoom(to: CGRect(x: point.x - width / 2, y: point.y - height / 2, width: width, height: height), animated: true)
        }
    }
}
