import CarGaugeCore
import CoreGraphics
import CoreTransferable
import Foundation
import ImageIO
import UniformTypeIdentifiers

struct PreparedMaintenancePhoto: Transferable, Sendable {
    let data: Data

    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(importedContentType: .image) { received in
            // The provider's URL is valid for this import operation only.
            try await MaintenanceAttachmentImporter.shared.photo(at: received.file)
        }
    }
}

actor MaintenanceAttachmentImporter {
    static let shared = MaintenanceAttachmentImporter()

    func photo(at url: URL) throws -> PreparedMaintenancePhoto {
        let data = try boundedRead(url, limit: 32 * 1_048_576)
        return try photo(data: data)
    }

    func photo(data: Data) throws -> PreparedMaintenancePhoto {
        try Task.checkCancellation()
        guard let source = imageSource(data),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [String: Any],
              let width = properties[kCGImagePropertyPixelWidth as String] as? Int,
              let height = properties[kCGImagePropertyPixelHeight as String] as? Int,
              (1...16_384).contains(width), (1...16_384).contains(height),
              width * height <= 64_000_000,
              let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                  kCGImageSourceCreateThumbnailFromImageAlways as String: true,
                  kCGImageSourceCreateThumbnailWithTransform as String: true,
                  kCGImageSourceShouldCacheImmediately as String: true,
                  kCGImageSourceThumbnailMaxPixelSize as String: 1800,
              ] as CFDictionary) else { throw MaintenanceValidationError.invalidFile }
        try Task.checkCancellation()
        let output = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(output, UTType.jpeg.identifier as CFString, 1, nil) else {
            throw MaintenanceValidationError.invalidFile
        }
        // Encode the pixels into a new image. Source EXIF, GPS, filenames and auxiliary images are not passed to the encoder.
        CGImageDestinationAddImage(destination, image,
                                   [kCGImageDestinationLossyCompressionQuality as String: 0.82] as CFDictionary)
        guard CGImageDestinationFinalize(destination) else { throw MaintenanceValidationError.invalidFile }
        guard output.length <= MaintenanceLedger.fileByteLimit else { throw MaintenanceValidationError.fileLimit }
        try Task.checkCancellation()
        return PreparedMaintenancePhoto(data: output as Data)
    }

    func originalFile(at url: URL) throws -> MaintenanceAttachment {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        let data = try boundedRead(url, limit: MaintenanceLedger.fileByteLimit)
        let format: String
        if data.starts(with: Data("%PDF-".utf8)),
           let provider = CGDataProvider(data: data as CFData),
           let document = CGPDFDocument(provider), document.numberOfPages > 0 {
            format = "application/pdf"
        } else if let source = imageSource(data), CGImageSourceGetCount(source) > 0,
                  let type = CGImageSourceGetType(source),
                  let mime = UTType(type as String)?.preferredMIMEType, MaintenanceLedger.allowedMedia.contains(mime) {
            format = mime
        } else {
            throw MaintenanceValidationError.invalidFile
        }
        try Task.checkCancellation()
        return MaintenanceAttachment(filename: url.lastPathComponent, mediaType: format, data: data)
    }

    private func imageSource(_ data: Data) -> CGImageSource? {
        CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache as String: false] as CFDictionary)
    }

    private func boundedRead(_ url: URL, limit: Int) throws -> Data {
        try Task.checkCancellation()
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var data = Data()
        while data.count <= limit {
            try Task.checkCancellation()
            guard let chunk = try handle.read(upToCount: min(65_536, limit + 1 - data.count)),
                  !chunk.isEmpty else { break }
            data.append(chunk)
        }
        guard !data.isEmpty else { throw MaintenanceValidationError.invalidFile }
        guard data.count <= limit else { throw MaintenanceValidationError.fileLimit }
        return data
    }
}
