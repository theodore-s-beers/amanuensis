// swift-tools-version: 6.0
import PackageDescription

let package = Package(
  name: "AmanuensisCore",
  platforms: [.macOS(.v13), .iOS(.v17)],
  targets: [
    .target(name: "AmanuensisCore", path: "Amanuensis/Core"),
    .testTarget(name: "AmanuensisCoreTests", dependencies: ["AmanuensisCore"], path: "Tests"),
  ]
)
