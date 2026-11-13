// swift-tools-version:5.10
import PackageDescription

// Núcleo sin UI: red, parsers, cifrado, pronóstico, modelo y almacenamiento.
// Compila también en macOS para correr las pruebas con `swift test` sin simulador.
let package = Package(
    name: "MisDatosCore",
    platforms: [.iOS(.v17), .macOS(.v14)],
    products: [.library(name: "MisDatosCore", targets: ["MisDatosCore"])],
    targets: [
        .target(name: "MisDatosCore"),
        .testTarget(name: "MisDatosCoreTests", dependencies: ["MisDatosCore"]),
    ]
)
