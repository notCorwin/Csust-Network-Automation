// swift-tools-version: 6.1
import Foundation
import PackageDescription

let localHotspot = ProcessInfo.processInfo.environment["LOCAL_HOTSPOT_PATH"]
let hotspotDep: Package.Dependency = (localHotspot?.isEmpty == false)
    ? .package(path: localHotspot!)
    : .package(url: "https://github.com/notCorwin/Sequoia-Hotspot.git", revision: "c61dbcbca15696b56f14ac8960cbb5ac585d03af")
let hotspotCore: Target.Dependency = .product(name: "HotspotCore", package: "sequoia-hotspot")

let package = Package(
    name: "NetworkAuto",
    platforms: [.macOS(.v15)],
    products: [
        .library(name: "NetworkAutoCore", targets: ["NetworkAutoCore"]),
        .executable(name: "NetworkAuto", targets: ["NetworkAuto"])
    ],
    dependencies: [hotspotDep],
    targets: [
        .target(name: "NetworkAutoCore", dependencies: [hotspotCore]),
        .executableTarget(name: "NetworkAuto", dependencies: ["NetworkAutoCore", hotspotCore]),
        .testTarget(name: "NetworkAutoTests", dependencies: ["NetworkAutoCore", hotspotCore])
    ]
)
