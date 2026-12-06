import AppKit
import ImageIO

/// Items in Finder's right-click menu, as macOS Services declared under `NSServices` in Info.plist:
/// Annotate and Add Background for images, Upload for any files and folders.
/// Each `NSMessage` there names one of the methods below.
@MainActor
final class FinderServices: NSObject {
    static let shared = FinderServices()

    static func register() {
        NSApp.servicesProvider = shared
        // Makes new or changed items show up right away instead of after the next login.
        NSUpdateDynamicServices()
    }

    @objc func annotateImages(_ pasteboard: NSPasteboard, userData: String?, error: AutoreleasingUnsafeMutablePointer<NSString?>) {
        openImages(on: pasteboard, error: error, with: AnnotationEditorWindowController.shared.open)
    }

    @objc func addBackground(_ pasteboard: NSPasteboard, userData: String?, error: AutoreleasingUnsafeMutablePointer<NSString?>) {
        openImages(on: pasteboard, error: error, with: BackgroundToolWindowController.shared.open)
    }

    @objc func uploadFiles(_ pasteboard: NSPasteboard, userData: String?, error: AutoreleasingUnsafeMutablePointer<NSString?>) {
        let urls = Self.fileURLs(on: pasteboard).filter(Uploader.isUploadable)
        guard !urls.isEmpty else {
            error.pointee = "No files to upload"
            return
        }
        Uploader.shared.upload(filesAt: urls)
    }

    private func openImages(
        on pasteboard: NSPasteboard, error: AutoreleasingUnsafeMutablePointer<NSString?>, with open: (Capture) -> Void
    ) {
        let urls = Self.fileURLs(on: pasteboard)
        let captures = urls.compactMap(Capture.init(contentsOf:))
        guard !captures.isEmpty else {
            error.pointee = "No images to open"
            Toast.show("Could not open \(urls.count == 1 ? urls[0].lastPathComponent : "these files")", symbol: "exclamationmark.triangle.fill")
            return
        }
        captures.forEach(open)
    }

    private static func fileURLs(on pasteboard: NSPasteboard) -> [URL] {
        pasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL] ?? []
    }
}

extension Capture {
    /// Loads an image file upright. Screenshots saved at 144 or 216 DPI keep their Retina scale,
    /// so they open at the size they had on screen.
    init?(contentsOf url: URL) {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any] ?? [:]
        let orientation = (properties[kCGImagePropertyOrientation] as? NSNumber)?.intValue ?? 1
        let image: CGImage?
        if orientation == 1 {
            image = CGImageSourceCreateImageAtIndex(source, 0, nil)
        } else {
            // Photos are often stored sideways with an EXIF orientation; the thumbnail API applies it.
            let width = (properties[kCGImagePropertyPixelWidth] as? NSNumber)?.intValue ?? 0
            let height = (properties[kCGImagePropertyPixelHeight] as? NSNumber)?.intValue ?? 0
            image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: max(width, height),
            ] as CFDictionary)
        }
        guard let image else { return nil }

        // Print DPIs like 300 are not a screen scale; treating them as one would shrink the image.
        let ratio = ((properties[kCGImagePropertyDPIWidth] as? NSNumber)?.doubleValue ?? 72) / 72
        let scale = ratio.rounded()
        let isScreenScale = abs(ratio - scale) < 0.01 && (1...3).contains(scale)
        self.init(image: image, scale: isScreenScale ? scale : 1, sourceRect: nil)
    }
}
