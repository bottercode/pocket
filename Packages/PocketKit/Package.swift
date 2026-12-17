// swift-tools-version: 6.2
import PackageDescription

// What Case on the Mac and Pocket on the phone share: the pairing, the sealed messages and the relay connection.
// It speaks the same protocol as web/shared/*.js, byte for byte.
let package = Package(
    name: "PocketKit",
    platforms: [.iOS("26.0"), .macOS("26.0")],
    products: [.library(name: "PocketKit", targets: ["PocketKit"])],
    targets: [
        .target(name: "PocketKit"),
        .testTarget(name: "PocketKitTests", dependencies: ["PocketKit"]),
    ]
)
