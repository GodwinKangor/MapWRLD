// swift scripts/field/extract-photo-metadata.swift <HEIC directory> <output directory>
// Uses ImageIO to preserve original EXIF and make upright review previews.
import Foundation
import ImageIO
import UniformTypeIdentifiers

guard CommandLine.arguments.count == 3 else {
    fatalError("Usage: extract-photo-metadata.swift <image-directory> <output-directory>")
}
let root = URL(fileURLWithPath: CommandLine.arguments[1])
let out = URL(fileURLWithPath: CommandLine.arguments[2])
try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
var records = [[String: Any]]()
for file in try FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)
    .filter({ ["heic", "heif", "jpg", "jpeg"].contains($0.pathExtension.lowercased()) })
    .sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
    guard let source = CGImageSourceCreateWithURL(file as CFURL, nil),
          let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [String: Any] else {
        fatalError("Cannot read \(file.lastPathComponent)")
    }
    var record: [String: Any] = ["filename": file.lastPathComponent]
    for key in ["PixelWidth", "PixelHeight", "Orientation", "{GPS}", "{Exif}", "{TIFF}"] {
        record[key] = properties[key]
    }
    record["hasAuxiliaryDepth"] = CGImageSourceCopyAuxiliaryDataInfoAtIndex(source, 0, kCGImageAuxiliaryDataTypeDepth) != nil
    record["hasAuxiliaryDisparity"] = CGImageSourceCopyAuxiliaryDataInfoAtIndex(source, 0, kCGImageAuxiliaryDataTypeDisparity) != nil
    records.append(record)
    let options: [CFString: Any] = [kCGImageSourceCreateThumbnailFromImageAlways: true,
        kCGImageSourceCreateThumbnailWithTransform: true, kCGImageSourceThumbnailMaxPixelSize: 600]
    let target = out.appendingPathComponent(file.deletingPathExtension().lastPathComponent + ".jpg")
    guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary),
          let destination = CGImageDestinationCreateWithURL(target as CFURL, UTType.jpeg.identifier as CFString, 1, nil) else {
        fatalError("Cannot decode \(file.lastPathComponent)")
    }
    CGImageDestinationAddImage(destination, image, nil)
    guard CGImageDestinationFinalize(destination) else { fatalError("Cannot write preview") }
}
try JSONSerialization.data(withJSONObject: records, options: [.prettyPrinted, .sortedKeys])
    .write(to: out.appendingPathComponent("metadata.json"))
print("Extracted \(records.count) metadata records and upright review previews")
