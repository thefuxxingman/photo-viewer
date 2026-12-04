import Foundation
import Photos
import ObjectiveC

guard let img = class_getImageName(PHAsset.self) else { exit(1) }
var n: UInt32 = 0
let names = objc_copyClassNamesForImage(img, &n)
for i in 0..<Int(n) {
    guard let cname = names?[i] else { continue }
    let name = String(cString: cname)
    guard name.lowercased().contains("import") else { continue }
    print("== \(name)")
    guard let cls = objc_getClass(cname) as? AnyClass else { continue }
    var pc: UInt32 = 0
    if let list = class_copyPropertyList(cls, &pc) {
        for j in 0..<Int(pc) {
            let attr = property_getAttributes(list[j]).map { String(cString: $0) } ?? ""
            print("   \(String(cString: property_getName(list[j])))  [\(attr.prefix(45))]")
        }
        free(list)
    }
}
if let m = class_getInstanceMethod(PHAsset.self, NSSelectorFromString("importProperties")) {
    var buf = [CChar](repeating: 0, count: 256)
    method_getReturnType(m, &buf, 256)
    print("importProperties returns:", String(cString: buf))
}
