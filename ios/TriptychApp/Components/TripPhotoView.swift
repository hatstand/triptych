import CoreGraphics
import SwiftUI
import TriptychCore

/// Renders a destination photo cropped around Gemma's detected subject (`TripPhoto.subjectFocus(frameAspect:)`),
/// loaded and downsampled off the main thread via `ImagePipeline`.
public struct TripPhotoView: View {
    public let store: TriptychStore
    public let tripId: String
    public let photo: TripPhoto?
    public let sizeVariant: PhotoSizeVariant
    public let frameAspect: Double
    public let maxPixelSize: Int
    public var cornerRadius: CGFloat = TriptychTheme.thumbRadius

    @State private var cgImage: CGImage?
    @State private var hasAttemptedLoad: Bool = false

    public init(
        store: TriptychStore,
        tripId: String,
        photo: TripPhoto?,
        sizeVariant: PhotoSizeVariant,
        frameAspect: Double,
        maxPixelSize: Int,
        cornerRadius: CGFloat = TriptychTheme.thumbRadius
    ) {
        self.store = store
        self.tripId = tripId
        self.photo = photo
        self.sizeVariant = sizeVariant
        self.frameAspect = frameAspect
        self.maxPixelSize = maxPixelSize
        self.cornerRadius = cornerRadius
    }

    private var resolvedImage: CGImage? {
        if let cgImage {
            return cgImage
        }
        #if DEBUG
        if let photo,
           let stubbed = ImagePipeline.stubbedImage(tripId: tripId, version: photo.version, size: sizeVariant) {
            return stubbed
        }
        #endif
        return nil
    }

    public var body: some View {
        GeometryReader { proxy in
            let w = max(1, proxy.size.width)
            let h = max(1, proxy.size.height)
            ZStack {
                if let resolvedImage, let photo {
                    subjectCroppedImage(cgImage: resolvedImage, photo: photo, containerWidth: w, containerHeight: h)
                } else {
                    placeholderView
                }
            }
            .frame(width: w, height: h)
            .clipped()
        }
        .aspectRatio(frameAspect, contentMode: .fit)
        .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
        .task(id: "\(tripId)_\(photo?.version ?? "none")_\(sizeVariant.rawValue)") {
            guard let photo else {
                cgImage = nil
                hasAttemptedLoad = true
                return
            }
            let loaded = await store.loadPhoto(
                tripId: tripId,
                version: photo.version,
                size: sizeVariant,
                maxPixelSize: maxPixelSize
            )
            cgImage = loaded
            hasAttemptedLoad = true
        }
    }

    private func subjectCroppedImage(
        cgImage: CGImage,
        photo: TripPhoto,
        containerWidth: CGFloat,
        containerHeight: CGFloat
    ) -> some View {
        let imgW = CGFloat(max(1, cgImage.width))
        let imgH = CGFloat(max(1, cgImage.height))
        let imgAspect = imgW / imgH
        let boxAspect = containerWidth / containerHeight

        let drawW: CGFloat
        let drawH: CGFloat
        if imgAspect > boxAspect {
            drawH = containerHeight
            drawW = containerHeight * imgAspect
        } else {
            drawW = containerWidth
            drawH = containerWidth / imgAspect
        }

        let focus = photo.subjectFocus(frameAspect: Double(boxAspect))
        // CSS `object-position: fx fy` maps 0 -> leading edge, 1 -> trailing edge of overflow.
        let overflowX = drawW - containerWidth
        let overflowY = drawH - containerHeight
        let offsetX = (0.5 - CGFloat(focus.x)) * overflowX
        let offsetY = (0.5 - CGFloat(focus.y)) * overflowY

        return Image(decorative: cgImage, scale: 1.0, orientation: .up)
            .resizable()
            .frame(width: drawW, height: drawH)
            .offset(x: offsetX, y: offsetY)
    }

    private var placeholderView: some View {
        ZStack {
            TriptychTheme.bg
            Image(systemName: "mappin.and.ellipse")
                .font(.system(size: sizeVariant == .thumb ? 22 : 28, weight: .regular))
                .foregroundStyle(TriptychTheme.muted.opacity(0.75))
        }
        .overlay {
            RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                .strokeBorder(TriptychTheme.line, lineWidth: 1)
        }
    }
}

/// Clickable Wikimedia Commons attribution caption matching `templates/_photo.html`.
public struct PhotoCreditView: View {
    public let photo: TripPhoto

    public init(photo: TripPhoto) {
        self.photo = photo
    }

    private var authorName: String {
        if let artist = photo.artist, !artist.isEmpty {
            return artist
        }
        return photo.file.hasPrefix("File:") ? String(photo.file.dropFirst(5)) : photo.file
    }

    private var attributedCredit: AttributedString {
        var result = AttributedString("Photo: ")

        var author = AttributedString(authorName)
        if let pageURL = URL(string: photo.pageUrl) {
            author.link = pageURL
            author.foregroundColor = TriptychTheme.link
            author.underlineStyle = .single
        }
        result.append(author)

        if let licence = photo.licence, !licence.isEmpty {
            result.append(AttributedString(", "))
            var licAttr = AttributedString(licence)
            if let licURLString = photo.licenceUrl, let licURL = URL(string: licURLString) {
                licAttr.link = licURL
                licAttr.foregroundColor = TriptychTheme.link
                licAttr.underlineStyle = .single
            }
            result.append(licAttr)
        }

        result.append(AttributedString(", via Wikimedia Commons"))
        return result
    }

    public var body: some View {
        Text(attributedCredit)
            .font(.system(size: 12))
            .foregroundStyle(TriptychTheme.muted)
            .frame(maxWidth: .infinity, alignment: .trailing)
            .accessibilityIdentifier("tripDetail.photoCredit")
    }
}
