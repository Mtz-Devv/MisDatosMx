import SwiftUI

/// Colores del texto y del medidor para texto claro u oscuro (los mismos del widget de Android).
struct Palette {
    var primary: Color
    var secondary: Color
    var spent: Color
    var available: Color
    var warn: Color
    var track: Color
    var pill: Color
    var shadow: Color

    func forDaysLeft(_ days: Int) -> Color {
        days <= 2 ? spent : (days <= 5 ? warn : primary)
    }

    /// Si a este ritmo no alcanza, lo "disponible" se pinta de amarillo en lugar de verde.
    func warning(_ on: Bool) -> Palette {
        var p = self
        if on { p.available = warn }
        return p
    }

    static let lightText = Palette(
        primary: .white,
        secondary: Color(red: 153 / 255, green: 153 / 255, blue: 158 / 255),
        spent: Color(red: 1, green: 69 / 255, blue: 59 / 255),
        available: Color(red: 51 / 255, green: 214 / 255, blue: 74 / 255),
        warn: Color(red: 1, green: 214 / 255, blue: 10 / 255),
        track: Color.white.opacity(70 / 255),
        pill: Color(red: 36 / 255, green: 36 / 255, blue: 41 / 255).opacity(0.85),
        shadow: Color.black.opacity(0.6)
    )

    /// Tonos más oscuros: los brillantes casi no se leen sobre blanco.
    static let darkText = Palette(
        primary: Color(red: 17 / 255, green: 17 / 255, blue: 17 / 255),
        secondary: Color(red: 80 / 255, green: 80 / 255, blue: 85 / 255),
        spent: Color(red: 200 / 255, green: 30 / 255, blue: 30 / 255),
        available: Color(red: 20 / 255, green: 130 / 255, blue: 50 / 255),
        warn: Color(red: 170 / 255, green: 110 / 255, blue: 0),
        track: Color.black.opacity(45 / 255),
        pill: Color.white.opacity(0.6),
        shadow: .clear
    )

    static let widgetBackground = Color(red: 18 / 255, green: 18 / 255, blue: 18 / 255)
}

/// Decide si el texto va negro. "Automático" mira lo que realmente queda detrás del texto:
/// fondo opaco (≥ 50%): el fondo del widget (oscuro, o la imagen elegida);
/// fondo transparente (< 50%): se aproxima con el modo claro/oscuro del sistema.
enum TextToneResolver {
    static func useDarkText(tone: TextTone, opacityPercent: Int, hasImage: Bool, imageIsLight: Bool, systemIsLight: Bool) -> Bool {
        switch tone {
        case .white: false
        case .black: true
        case .auto: opacityPercent >= 50 ? (hasImage && imageIsLight) : systemIsLight
        }
    }
}
