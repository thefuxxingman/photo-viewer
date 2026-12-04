import Foundation
import Photos
import ObjectiveC

func props(_ cls: AnyClass) -> [String] {
    var out: [String] = []
    var c: AnyClass? = cls
    while let k = c, k != NSObject.self {
        var n: UInt32 = 0
        if let list = class_copyPropertyList(k, &n) {
            for i in 0..<Int(n) { out.append(String(cString: property_getName(list[i]))) }
            free(list)
        }
        var m: UInt32 = 0
        if let ml = class_copyMethodList(k, &m) {
            for i in 0..<Int(m) { out.append("-" + NSStringFromSelector(method_getName(ml[i]))) }
            free(ml)
        }
        c = class_getSuperclass(k)
    }
    return out
}
let keys = ["import", "source", "creator", "origin", "bundle", "savedfrom", "app"]
for cls in [PHAsset.self, PHAssetExtendedMetadata.self, PHAssetResource.self] as [AnyClass] {
    let hits = Set(props(cls).filter { p in keys.contains { p.lowercased().contains($0) } }).sorted()
    print("== \(cls): \(hits.count)")
    hits.forEach { print("   \($0)") }
}
