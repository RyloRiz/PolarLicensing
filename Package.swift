// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "PolarLicensing",
    platforms: [.macOS(.v14)],
    products: [
        .library(name: "PolarLicensing", targets: ["PolarLicensing"]),
        .library(name: "PolarLicensingUI", targets: ["PolarLicensingUI"]),
    ],
    targets: [
        .target(name: "PolarLicensing"),
        .target(name: "PolarLicensingUI", dependencies: ["PolarLicensing"]),
        .testTarget(name: "PolarLicensingTests", dependencies: ["PolarLicensing"]),
    ]
)
