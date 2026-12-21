import CoreTransferable
import ImageIO
import UniformTypeIdentifiers
import Foundation

/// Build a bounded JPEG from pixels. Do not copy the source name, EXIF or GPS dictionary.
struct PrivatePhoto: Transferable, Sendable {
    let jpeg: Data

    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(importedContentType: .image) { received in
            try PrivatePhoto(source:received.file)
        }
    }

    init(source: URL) throws {
        guard let image = CGImageSourceCreateWithURL(source as CFURL,nil),
              let frame = CGImageSourceCreateThumbnailAtIndex(image,0,[
                kCGImageSourceCreateThumbnailFromImageAlways:true,
                kCGImageSourceCreateThumbnailWithTransform:true,
                kCGImageSourceThumbnailMaxPixelSize:2048
              ] as CFDictionary) else { throw URLError(.cannotDecodeContentData) }
        let bytes = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(bytes,UTType.jpeg.identifier as CFString,1,nil) else {
            throw URLError(.cannotCreateFile)
        }
        CGImageDestinationAddImage(dest,frame,[kCGImageDestinationLossyCompressionQuality:0.85] as CFDictionary)
        guard CGImageDestinationFinalize(dest) else { throw URLError(.cannotCreateFile) }
        jpeg = bytes as Data
    }
}
