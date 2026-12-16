// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "bluetooth-codec-probe",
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
        .executableTarget(
            name: "a2dp-probe",
            dependencies: ["BluetoothPrivate", "ldac"],
            path: "Sources/a2dp-probe",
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
