import SwiftUI
import ControlUI

/// 入口。画面の本体はこのアプリのパッケージ ControlKit（ControlUI）にある。
@main
struct MainApp: App {
    var body: some Scene {
        WindowGroup { ControlRootView() }
    }
}
