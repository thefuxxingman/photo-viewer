import Foundation
import Photos
import ObjectiveC

var count: UInt32 = 0
guard let classes = objc_copyClassList(&count) else { exit(1) }
for i in 0..<Int(count) {
    let cls: AnyClass = classes[i]
    let name = NSStringFromClass(cls)
    guard name.contains("ImportProperties") || name.contains("PHAssetImport") else { continue }
    print("== \(name)")
    var c: AnyClass? = cls
    while let k = c, k != NSObject.self {
        var n: UInt32 = 0
        if let list = class_copyPropertyList(k, &n) {
            for j in 0..<Int(n) {
                let p = list[j]
                let attr = property_getAttributes(p).map { String(cString: $0) } ?? ""
                print("   \(String(cString: property_getName(p)))  [\(attr.prefix(40))]")
            }
            free(list)
        }
        c = class_getSuperclass(k)
    }
}
if let m = class_getInstanceMethod(PHAsset.self, NSSelectorFromString("importProperties")) {
    print("importProperties returns:", String(cString: method_copyReturnType(m)))
}
