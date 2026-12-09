import UIKit
import ImageIO
import Photos
import UniformTypeIdentifiers

// MARK: - GPano JPEG export

enum PanoExport {
    /// Encodes a high-quality JPEG with Google GPano XMP metadata so Photos
    /// and 360° viewers recognise it as a full spherical panorama.
    /// Writes to `url` (or a temp file when nil) and returns the file URL.
    static func writeGPanoJPEG(image: UIImage, to url: URL? = nil) -> URL? {
        guard let cgImage = image.cgImage else { return nil }
        let width = cgImage.width
        let height = cgImage.height

        let fileURL = url ?? FileManager.default.temporaryDirectory
            .appendingPathComponent("Sphere360_\(UUID().uuidString).jpg")

        guard let destination = CGImageDestinationCreateWithURL(
            fileURL as CFURL,
            UTType.jpeg.identifier as CFString,
            1,
            nil
        ) else {
            return nil
        }

        let metadata = CGImageMetadataCreateMutable()
        let gpanoURI = "http://ns.google.com/photos/1.0/panorama/" as CFString
        let gpanoPrefix = "GPano" as CFString
        CGImageMetadataRegisterNamespaceForPrefix(metadata, gpanoURI, gpanoPrefix, nil)

        let tags: [(String, Any)] = [
            ("GPano:UsePanoramaViewer", "True"),
            ("GPano:ProjectionType", "equirectangular"),
            ("GPano:FullPanoWidthPixels", "\(width)"),
            ("GPano:FullPanoHeightPixels", "\(height)"),
            ("GPano:CroppedAreaImageWidthPixels", "\(width)"),
            ("GPano:CroppedAreaImageHeightPixels", "\(height)"),
            ("GPano:CroppedAreaLeftPixels", "0"),
            ("GPano:CroppedAreaTopPixels", "0"),
            ("GPano:InitialViewHeadingDegrees", "0"),
            ("GPano:InitialViewPitchDegrees", "0"),
            ("GPano:InitialViewHorizontalFOVDegrees", "90"),
            ("GPano:StitchingSoftware", "Orbit")
        ]

        for (path, value) in tags {
            CGImageMetadataSetValueWithPath(metadata, nil, path as CFString, value as CFTypeRef)
        }

        let options: [CFString: Any] = [
            kCGImageDestinationLossyCompressionQuality: 0.95
        ]
        CGImageDestinationAddImageAndMetadata(destination, cgImage, metadata, options as CFDictionary)

        guard CGImageDestinationFinalize(destination) else {
            try? FileManager.default.removeItem(at: fileURL)
            return nil
        }
        return fileURL
    }
}

// MARK: - Gallery

struct GalleryItem: Identifiable, Equatable {
    let id: String      // file name without extension
    let url: URL
    let date: Date
    let bytes: Int
}

/// Every finished stitch is written here automatically, so a 360° is never lost when you
/// leave the viewer or close the app. Files live in Documents/Orbit 360 (visible in the Files app).
/// Mutating calls (`reload`, `delete`, `markInPhotos`) belong on the main thread.
final class GalleryStore: ObservableObject {
    static let shared = GalleryStore()

    @Published private(set) var items: [GalleryItem] = []

    private let folder: URL
    private let thumbCache = NSCache<NSString, UIImage>()
    private let inPhotosKey = "orbit_gallery_in_photos"

    private init() {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        folder = docs.appendingPathComponent("Orbit 360", isDirectory: true)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        thumbCache.countLimit = 120
        reload()
    }

    // MARK: Listing

    func reload() {
        let keys: [URLResourceKey] = [.contentModificationDateKey, .fileSizeKey]
        let urls = (try? FileManager.default.contentsOfDirectory(
            at: folder, includingPropertiesForKeys: keys, options: [.skipsHiddenFiles]
        )) ?? []
        let found: [GalleryItem] = urls
            .filter { $0.pathExtension.lowercased() == "jpg" }
            .map { url in
                let values = try? url.resourceValues(forKeys: Set(keys))
                return GalleryItem(
                    id: url.deletingPathExtension().lastPathComponent,
                    url: url,
                    date: values?.contentModificationDate ?? .distantPast,
                    bytes: values?.fileSize ?? 0
                )
            }
            .sorted { $0.date > $1.date }
        items = found
    }

    var totalBytes: Int { items.reduce(0) { $0 + $1.bytes } }

    // MARK: Adding

    /// Writes the image into the gallery. Synchronous (call it off the main thread);
    /// returns nil if the disk write failed. Call `reload()` on main afterwards.
    func addSync(_ image: UIImage) -> GalleryItem? {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd HH.mm.ss"
        var name = "Orbit \(formatter.string(from: Date()))"
        var url = folder.appendingPathComponent(name).appendingPathExtension("jpg")
        var n = 2
        while FileManager.default.fileExists(atPath: url.path) {
            name = "Orbit \(formatter.string(from: Date())) \(n)"
            url = folder.appendingPathComponent(name).appendingPathExtension("jpg")
            n += 1
        }
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        guard PanoExport.writeGPanoJPEG(image: image, to: url) != nil else {
            DebugLog.log("Gallery: failed to write \(name)")
            return nil
        }
        let values = try? url.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey])
        DebugLog.log("Gallery: saved \(name)")
        return GalleryItem(
            id: name,
            url: url,
            date: values?.contentModificationDate ?? Date(),
            bytes: values?.fileSize ?? 0
        )
    }

    // MARK: Deleting

    func delete(_ item: GalleryItem) {
        try? FileManager.default.removeItem(at: item.url)
        thumbCache.removeObject(forKey: item.id as NSString)
        var set = inPhotosIDs
        set.remove(item.id)
        inPhotosIDs = set
        reload()
    }

    // MARK: Photos library tracking

    private var inPhotosIDs: Set<String> {
        get { Set(UserDefaults.standard.stringArray(forKey: inPhotosKey) ?? []) }
        set { UserDefaults.standard.set(Array(newValue), forKey: inPhotosKey) }
    }

    func isInPhotos(_ item: GalleryItem) -> Bool { inPhotosIDs.contains(item.id) }

    func markInPhotos(id: String) {
        var set = inPhotosIDs
        set.insert(id)
        inPhotosIDs = set
        objectWillChange.send()
    }

    /// Copies the original file (no re-encode) into the Photos library.
    func saveToPhotos(_ item: GalleryItem, completion: @escaping (Bool, String) -> Void) {
        PHPhotoLibrary.requestAuthorization(for: .addOnly) { status in
            guard status == .authorized || status == .limited else {
                DispatchQueue.main.async { completion(false, "Photos permission denied. Enable it in Settings.") }
                return
            }
            PHPhotoLibrary.shared().performChanges({
                let request = PHAssetCreationRequest.forAsset()
                request.addResource(with: .photo, fileURL: item.url, options: nil)
            }) { success, error in
                DispatchQueue.main.async {
                    if success {
                        self.markInPhotos(id: item.id)
                        completion(true, "Saved to Photos")
                    } else {
                        completion(false, error?.localizedDescription ?? "Save failed.")
                    }
                }
            }
        }
    }

    // MARK: Thumbnails & full image

    func cachedThumbnail(for item: GalleryItem) -> UIImage? {
        thumbCache.object(forKey: item.id as NSString)
    }

    func thumbnail(for item: GalleryItem) async -> UIImage? {
        if let cached = thumbCache.object(forKey: item.id as NSString) { return cached }
        let url = item.url
        let image: UIImage? = await Task.detached(priority: .utility) {
            Self.makeThumbnail(url: url, maxPixel: 640)
        }.value
        if let image { thumbCache.setObject(image, forKey: item.id as NSString) }
        return image
    }

    func loadFullImage(for item: GalleryItem) async -> UIImage? {
        let url = item.url
        return await Task.detached(priority: .userInitiated) { () -> UIImage? in
            guard let src = CGImageSourceCreateWithURL(url as CFURL, nil),
                  let cg = CGImageSourceCreateImageAtIndex(src, 0, [kCGImageSourceShouldCacheImmediately: true] as CFDictionary)
            else { return nil }
            return UIImage(cgImage: cg)
        }.value
    }

    private static func makeThumbnail(url: URL, maxPixel: Int) -> UIImage? {
        guard let src = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixel
        ]
        guard let cg = CGImageSourceCreateThumbnailAtIndex(src, 0, options as CFDictionary) else { return nil }
        return UIImage(cgImage: cg)
    }
}
