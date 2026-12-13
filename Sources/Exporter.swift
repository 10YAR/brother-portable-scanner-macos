import AppKit
import CoreGraphics
import ImageIO

enum ExportFormat: String, CaseIterable, Identifiable {
    case pdf, png, jpeg

    var id: String { rawValue }

    var label: String {
        switch self {
        case .pdf: return L("PDF (un seul fichier)")
        case .png: return L("PNG (une image par page)")
        case .jpeg: return L("JPEG (une image par page)")
        }
    }

    var fileExtension: String {
        switch self {
        case .pdf: return "pdf"
        case .png: return "png"
        case .jpeg: return "jpg"
        }
    }
}

struct ExportError: LocalizedError {
    let message: String
    var errorDescription: String? { message }
}

enum Exporter {
    /// Enregistre les pages dans `folder`. N'écrase jamais un fichier existant.
    static func export(pages: [ScannedPage], format: ExportFormat, folder: URL, baseName: String) throws -> [URL] {
        guard !pages.isEmpty else {
            throw ExportError(message: L("Il n'y a aucune page à enregistrer."))
        }
        let fm = FileManager.default
        var isDirectory: ObjCBool = false
        guard fm.fileExists(atPath: folder.path, isDirectory: &isDirectory), isDirectory.boolValue else {
            throw ExportError(message: L("Le dossier « %@ » n'existe plus. Choisissez un autre dossier.", folder.lastPathComponent))
        }
        guard fm.isWritableFile(atPath: folder.path) else {
            throw ExportError(message: L("Impossible d'écrire dans « %@ ». Choisissez un autre dossier ou vérifiez ses autorisations.", folder.lastPathComponent))
        }
        for page in pages where !fm.fileExists(atPath: page.url.path) {
            throw ExportError(message: L("L'image temporaire d'une page a disparu. Rescannez cette page."))
        }

        let name = sanitize(baseName)
        switch format {
        case .pdf:
            let url = uniqueURL(in: folder, name: name, ext: format.fileExtension)
            try writePDF(pages: pages, to: url)
            return [url]
        case .png, .jpeg:
            var written: [URL] = []
            do {
                for (index, page) in pages.enumerated() {
                    let pageName = pages.count == 1 ? name : String(format: "%@ - %02d", name, index + 1)
                    let url = uniqueURL(in: folder, name: pageName, ext: format.fileExtension)
                    if format == .png {
                        try fm.copyItem(at: page.url, to: url)
                    } else {
                        try writeJPEG(page: page, to: url)
                    }
                    written.append(url)
                }
            } catch {
                written.forEach { try? fm.removeItem(at: $0) }
                throw describe(error)
            }
            return written
        }
    }

    // MARK: - Formats

    private static func writePDF(pages: [ScannedPage], to url: URL) throws {
        guard let context = CGContext(url as CFURL, mediaBox: nil, nil) else {
            throw ExportError(message: L("Impossible de créer le fichier PDF dans ce dossier."))
        }
        for page in pages {
            let image = try loadImage(page.url)
            let dpi = page.dpi > 1 ? page.dpi : 200
            var box = CGRect(x: 0, y: 0,
                             width: CGFloat(image.width) * 72 / dpi,
                             height: CGFloat(image.height) * 72 / dpi)
            // Couleur et gris : compression JPEG dans le PDF (fichiers bien plus légers).
            // Noir et blanc 1 bit : conservé tel quel, sans perte.
            let drawable = image.bitsPerPixel == 1 ? image : (jpegBacked(image) ?? image)
            context.beginPage(mediaBox: &box)
            context.interpolationQuality = .high
            context.draw(drawable, in: box)
            context.endPage()
        }
        context.closePDF()

        let size = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int) ?? 0
        if size == 0 {
            try? FileManager.default.removeItem(at: url)
            throw ExportError(message: L("L'écriture du PDF a échoué (disque plein ou dossier protégé ?)."))
        }
    }

    private static func jpegBacked(_ image: CGImage) -> CGImage? {
        let data = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(data, "public.jpeg" as CFString, 1, nil) else { return nil }
        let options = [kCGImageDestinationLossyCompressionQuality: 0.8] as CFDictionary
        CGImageDestinationAddImage(dest, image, options)
        guard CGImageDestinationFinalize(dest), let provider = CGDataProvider(data: data) else { return nil }
        return CGImage(jpegDataProviderSource: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent)
    }

    private static func writeJPEG(page: ScannedPage, to url: URL) throws {
        let image = try loadImage(page.url)
        guard let dest = CGImageDestinationCreateWithURL(url as CFURL, "public.jpeg" as CFString, 1, nil) else {
            throw ExportError(message: L("Impossible de créer « %@ ».", url.lastPathComponent))
        }
        let dpi = page.dpi > 1 ? page.dpi : 200
        let options: [CFString: Any] = [
            kCGImageDestinationLossyCompressionQuality: 0.88,
            kCGImagePropertyDPIWidth: dpi,
            kCGImagePropertyDPIHeight: dpi,
        ]
        CGImageDestinationAddImage(dest, image, options as CFDictionary)
        guard CGImageDestinationFinalize(dest) else {
            throw ExportError(message: L("L'écriture de « %@ » a échoué (disque plein ou dossier protégé ?).", url.lastPathComponent))
        }
    }

    // MARK: - Rotation

    /// Pivote l'image d'un quart de tour, en remplaçant le fichier. Retourne la nouvelle taille en pixels.
    static func rotate(url: URL, clockwise: Bool, dpi: Double) throws -> (width: Int, height: Int) {
        let image = try loadImage(url)
        let w = image.width, h = image.height
        let isGray = image.colorSpace?.model == .monochrome
        let space = isGray ? CGColorSpaceCreateDeviceGray() : CGColorSpaceCreateDeviceRGB()
        let info = isGray ? CGImageAlphaInfo.none.rawValue : CGImageAlphaInfo.noneSkipLast.rawValue
        guard let ctx = CGContext(data: nil, width: h, height: w, bitsPerComponent: 8, bytesPerRow: 0,
                                  space: space, bitmapInfo: info) else {
            throw ExportError(message: L("Mémoire insuffisante pour pivoter cette page."))
        }
        ctx.interpolationQuality = .none
        if clockwise {
            ctx.translateBy(x: 0, y: CGFloat(w))
            ctx.rotate(by: -.pi / 2)
        } else {
            ctx.translateBy(x: CGFloat(h), y: 0)
            ctx.rotate(by: .pi / 2)
        }
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        guard let rotated = ctx.makeImage() else {
            throw ExportError(message: L("La rotation de la page a échoué."))
        }

        let temp = url.deletingLastPathComponent().appendingPathComponent(UUID().uuidString + ".png")
        guard let dest = CGImageDestinationCreateWithURL(temp as CFURL, "public.png" as CFString, 1, nil) else {
            throw ExportError(message: L("Impossible d'écrire l'image pivotée."))
        }
        let props: [CFString: Any] = [kCGImagePropertyDPIWidth: dpi, kCGImagePropertyDPIHeight: dpi]
        CGImageDestinationAddImage(dest, rotated, props as CFDictionary)
        guard CGImageDestinationFinalize(dest) else {
            try? FileManager.default.removeItem(at: temp)
            throw ExportError(message: L("Impossible d'écrire l'image pivotée."))
        }
        _ = try FileManager.default.replaceItemAt(url, withItemAt: temp)
        return (h, w)
    }

    // MARK: - Aides

    static func loadImage(_ url: URL) throws -> CGImage {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else {
            throw ExportError(message: L("Impossible de relire l'image d'une page scannée."))
        }
        return image
    }

    static func thumbnail(for url: URL, maxPixel: Int) -> NSImage? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixel,
            kCGImageSourceCreateThumbnailWithTransform: true,
        ]
        guard let cg = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else { return nil }
        return NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height))
    }

    static func sanitize(_ name: String) -> String {
        let cleaned = name
            .replacingOccurrences(of: "/", with: "-")
            .replacingOccurrences(of: ":", with: "-")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let noDot = cleaned.hasPrefix(".") ? String(cleaned.drop(while: { $0 == "." })) : cleaned
        return noDot.isEmpty ? "Scan" : noDot
    }

    static func uniqueURL(in folder: URL, name: String, ext: String) -> URL {
        let fm = FileManager.default
        var candidate = folder.appendingPathComponent(name).appendingPathExtension(ext)
        var counter = 2
        while fm.fileExists(atPath: candidate.path) {
            candidate = folder.appendingPathComponent("\(name) (\(counter))").appendingPathExtension(ext)
            counter += 1
        }
        return candidate
    }

    private static func describe(_ error: Error) -> Error {
        if error is ExportError { return error }
        let ns = error as NSError
        if ns.domain == NSCocoaErrorDomain && ns.code == NSFileWriteOutOfSpaceError {
            return ExportError(message: L("Le disque est plein. Libérez de l'espace puis réessayez."))
        }
        if ns.domain == NSCocoaErrorDomain && ns.code == NSFileWriteNoPermissionError {
            return ExportError(message: L("macOS refuse l'écriture dans ce dossier. Choisissez-en un autre, ou autorisez l'app dans Réglages Système > Confidentialité et sécurité > Fichiers et dossiers."))
        }
        return ExportError(message: L("Enregistrement impossible : %@", error.localizedDescription))
    }
}
