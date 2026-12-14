// swift-tools-version: 6.0
import PackageDescription

let package = Package(
  name: "Relay",
  platforms: [.macOS(.v15)],
  dependencies: [
    .package(url: "https://github.com/gonzalezreal/textual.git", exact: "0.5.0"),
    .package(url: "https://github.com/mgriebling/SwiftMath.git", exact: "1.8.0")
  ],
  targets: [
    .executableTarget(name: "Relay", dependencies: [
      .product(name: "Textual", package: "textual"),
      .product(name: "SwiftMath", package: "SwiftMath")
    ], path: "Sources")
  ],
  swiftLanguageModes: [.v5]
)
