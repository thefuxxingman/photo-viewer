import Photos
import UIKit

@MainActor
final class PhotoLibrary: NSObject, ObservableObject, PHPhotoLibraryChangeObserver {
    @Published var all = PHFetchResult<PHAsset>()
    @Published var favorites = PHFetchResult<PHAsset>()
    @Published var videos = PHFetchResult<PHAsset>()

    let imageManager = PHCachingImageManager()
    private var registered = false

    func load() {
        all = Self.fetch(nil)
        favorites = Self.fetch(NSPredicate(format: "favorite == YES"))
        videos = Self.fetch(NSPredicate(format: "mediaType == %d", PHAssetMediaType.video.rawValue))
        if !registered {
            PHPhotoLibrary.shared().register(self)
            registered = true
        }
    }

    nonisolated func photoLibraryDidChange(_ changeInstance: PHChange) {
        Task { @MainActor in self.load() }
    }

    private static func fetch(_ predicate: NSPredicate?) -> PHFetchResult<PHAsset> {
        let options = PHFetchOptions()
        options.predicate = predicate
        options.sortDescriptors = [NSSortDescriptor(key: "creationDate", ascending: false)]
        return PHAsset.fetchAssets(with: options)
    }

    static func setFavorite(_ asset: PHAsset, _ value: Bool, completion: @escaping (Bool) -> Void) {
        PHPhotoLibrary.shared().performChanges({
            PHAssetChangeRequest(for: asset).isFavorite = value
        }) { ok, _ in
            DispatchQueue.main.async { completion(ok) }
        }
    }
}
