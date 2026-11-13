import MisDatosCore
import UIKit

/// Imágenes de fondo para los widgets: la app las elige de la galería, las reduce y las guarda en el
/// App Group; cada widget elige una en su configuración.
struct BackgroundImage: Codable, Identifiable, Hashable {
    var id: String
    var name: String
    /// La imagen es clara (para el color de texto "Automático").
    var isLight: Bool
}

enum BackgroundStore {
    /// Los widgets tienen poca memoria: lado mayor de 900 px basta.
    static let maxSide: CGFloat = 900
    private static var folder: URL {
        let url = AppGroup.containerURL.appendingPathComponent("backgrounds", isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private static var indexURL: URL { folder.appendingPathComponent("index.json") }

    static func list() -> [BackgroundImage] {
        guard let data = try? Data(contentsOf: indexURL) else { return [] }
        return (try? JSONDecoder().decode([BackgroundImage].self, from: data)) ?? []
    }

    static func url(_ id: String) -> URL { folder.appendingPathComponent("\(id).jpg") }

    static func image(_ id: String) -> UIImage? {
        guard let data = try? Data(contentsOf: url(id)) else { return nil }
        return UIImage(data: data)
    }

    @discardableResult
    static func add(_ image: UIImage, name: String) throws -> BackgroundImage {
        let small = downscale(image)
        guard let jpeg = small.jpegData(compressionQuality: 0.8) else { throw CarrierError.carrier("No se pudo guardar la imagen") }
        let item = BackgroundImage(id: UUID().uuidString, name: name, isLight: averageLuminance(small) > 0.6)
        try jpeg.write(to: url(item.id), options: .atomic)
        try save(list() + [item])
        return item
    }

    static func delete(_ id: String) {
        try? FileManager.default.removeItem(at: url(id))
        try? save(list().filter { $0.id != id })
    }

    private static func save(_ items: [BackgroundImage]) throws {
        try JSONEncoder().encode(items).write(to: indexURL, options: .atomic)
    }

    private static func downscale(_ image: UIImage) -> UIImage {
        let size = image.size
        let scale = min(1, maxSide / max(size.width, size.height))
        let target = CGSize(width: size.width * scale, height: size.height * scale)
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        return UIGraphicsImageRenderer(size: target, format: format).image { _ in image.draw(in: CGRect(origin: .zero, size: target)) }
    }

    /// Luminancia promedio (0…1) reduciendo la imagen a 1×1 píxel.
    private static func averageLuminance(_ image: UIImage) -> Double {
        guard let cg = image.cgImage else { return 0 }
        var pixel = [UInt8](repeating: 0, count: 4)
        guard let ctx = CGContext(data: &pixel, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
                                  space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return 0 }
        ctx.interpolationQuality = .medium
        ctx.draw(cg, in: CGRect(x: 0, y: 0, width: 1, height: 1))
        return (0.2126 * Double(pixel[0]) + 0.7152 * Double(pixel[1]) + 0.0722 * Double(pixel[2])) / 255
    }
}
