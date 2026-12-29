// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "OrcaNative",
    platforms: [.iOS(.v17), .macOS(.v14)],
    products: [
        .library(name: "OrcaUI", targets: ["OrcaUI"]),
        .executable(name: "orca-native-probe", targets: ["OrcaProbe"])
    ],
    dependencies: [
        .package(url: "https://github.com/jedisct1/swift-sodium.git", exact: "0.12.0"),
        .package(url: "https://github.com/migueldeicaza/SwiftTerm.git", exact: "1.21.0")
    ],
    targets: [
        .target(name: "OrcaProtocol"),
        .target(name: "OrcaTransport", dependencies: [
            "OrcaProtocol", .product(name: "Clibsodium", package: "swift-sodium")
        ]),
        .target(name: "OrcaCore", dependencies: ["OrcaProtocol", "OrcaTransport"]),
        .target(name: "OrcaMarkdown", dependencies: ["OrcaProtocol"]),
        .target(name: "OrcaVisuals", dependencies: ["OrcaProtocol", "OrcaTransport"]),
        .target(name: "OrcaTerminal", dependencies: ["OrcaCore", "OrcaProtocol", "SwiftTerm"],
                resources: [.copy("WebTerminal")]),
        .target(name: "OrcaUI", dependencies: ["OrcaCore", "OrcaProtocol", "OrcaTransport", "OrcaMarkdown", "OrcaVisuals", "OrcaTerminal"]),
        .executableTarget(name: "OrcaProbe", dependencies: ["OrcaProtocol", "OrcaTransport"]),
        .testTarget(name: "OrcaNativeTests", dependencies: ["OrcaProtocol", "OrcaTransport", "OrcaCore", "OrcaMarkdown", "OrcaVisuals", "OrcaTerminal", "SwiftTerm"])
    ]
)
