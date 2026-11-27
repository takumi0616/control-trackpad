// swift-tools-version: 6.2
import PackageDescription

// ControlKit：遠隔アプリ（ControlApp）の本体。ControlApp だけが使う。
//   RoyalVNCKit … 画面共有（VNC/RFB）の部品。MIT License・Royal Apps。1.1.0 の写しを Sources/RoyalVNCKit に持つ（理由は README.md の「部品」）
//   ControlCore  … 画面を持たない部分（ssh・鍵・接続先・端末どうしの通信・トラックパッドの計算・キーの表）
//   ControlUI    … SwiftUI／UIKit の画面（iOS）
//   ControlMac   … Mac の受け手（メニューバーに常駐。SE2 を Bluetooth で直接つなぎ、指の知らせを Mac のポインタ・クリック・スクロール・キーにする。
//                  11/27 本人「SE2 を直接 MacBook に Bluetooth で繋いでトラックパッドの代わりに」。組み立ては tools/control_mac.sh）
//
// ★外部のパッケージ（版は exact で固定。解決の結果は Package.resolved）
//   SwiftTerm 1.11.2（端末の表示）
//   swift-nio-ssh 0.15.2（Apple 公式の ssh。パスワードと ed25519/ECDSA の鍵の認証）
//   BigInt 5.7.0（Apple Remote Desktop の認証の計算）

let approachable: [SwiftSetting] = [
    .enableUpcomingFeature("NonisolatedNonsendingByDefault"),
    .enableUpcomingFeature("InferIsolatedConformances"),
]

let package = Package(
    name: "ControlKit",
    platforms: [.iOS("17.0"), .macOS("14.0")],
    products: [
        .library(name: "ControlCore", targets: ["ControlCore"]),
        .library(name: "ControlUI", targets: ["ControlUI"]),
        .executable(name: "ControlMac", targets: ["ControlMac"]),
    ],
    dependencies: [
        .package(url: "https://github.com/migueldeicaza/SwiftTerm", exact: "1.11.2"),
        .package(url: "https://github.com/apple/swift-nio-ssh", exact: "0.15.2"),
        .package(url: "https://github.com/apple/swift-nio", from: "2.81.0"),
        .package(url: "https://github.com/apple/swift-crypto", "3.0.0"..<"6.0.0"),
        .package(url: "https://github.com/attaswift/BigInt", exact: "5.7.0"),
    ],
    targets: [
        // ---- RoyalVNCKit の写し（C の部品 3 つ＋ Swift 本体）
        .target(name: "d3des"),
        .target(name: "Z", linkerSettings: [.linkedLibrary("z")]),
        .target(name: "RoyalVNCKitC"),
        .target(
            name: "RoyalVNCKit",
            dependencies: ["RoyalVNCKitC", "d3des", "Z", .product(name: "BigInt", package: "BigInt")],
            exclude: ["LICENSE_RoyalVNCKit_MIT"],
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
        // ---- 本体
        .target(
            name: "ControlCore",
            dependencies: [
                .product(name: "NIOSSH", package: "swift-nio-ssh"),
                .product(name: "NIOCore", package: "swift-nio"),
                .product(name: "NIOPosix", package: "swift-nio"),
                .product(name: "Crypto", package: "swift-crypto"),
            ],
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
        .target(
            name: "ControlUI",
            dependencies: ["ControlCore", "RoyalVNCKit", .product(name: "SwiftTerm", package: "SwiftTerm")],
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
        .executableTarget(
            name: "ControlMac",
            dependencies: ["ControlCore"],
            exclude: ["Info.plist"],
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
        .testTarget(name: "ControlCoreTests", dependencies: ["ControlCore", "RoyalVNCKit"], swiftSettings: [.swiftLanguageMode(.v5)]),   // RoyalVNCKit は LiveVNCInputTests（偽の画面共有へ入力が出るか）
    ]
)
