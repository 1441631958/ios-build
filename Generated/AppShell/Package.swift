// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "AppShell",
    platforms: [.iOS(.v15)],
    products: [.library(name: "AppShell", targets: ["AppShell"])],
    targets: [
        .target(name: "AppShell", path: "ios/AppShell",
                exclude: ["AppDelegate.swift", "Info.plist", "Assets.xcassets", "Resources"])
    ]
)
