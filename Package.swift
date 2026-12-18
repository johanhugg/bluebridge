// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "bluebridge",
    platforms: [.macOS("14.2")],
    targets: [
        .target(
            name: "BluetoothPrivate",
            path: "Sources/BluetoothPrivate",
            linkerSettings: [.linkedFramework("CoreBluetooth")]
        ),
        .target(
            name: "ldac",
            path: "Vendor/libldac",
            sources: ["src/ldaclib.c", "src/ldacBT.c"],
            publicHeadersPath: "inc",
            cSettings: [.unsafeFlags(["-w"])]
        ),
        .target(
            name: "openaptx",
            path: "Vendor/libopenaptx",
            sources: ["openaptx.c"],
            publicHeadersPath: ".",
            cSettings: [.unsafeFlags(["-w"])]
        ),
        .executableTarget(
            name: "bluebridge",
            dependencies: ["BluetoothPrivate", "ldac", "openaptx"],
            path: "Sources/bluebridge",
            linkerSettings: [
                .linkedFramework("IOBluetooth"),
                .unsafeFlags([
                    "-Xlinker", "-sectcreate",
                    "-Xlinker", "__TEXT",
                    "-Xlinker", "__info_plist",
                    "-Xlinker", "Support/Info.plist",
                ]),
            ]
        ),
    ]
)
