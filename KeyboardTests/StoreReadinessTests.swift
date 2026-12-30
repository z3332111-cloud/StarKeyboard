import XCTest
import UIKit

final class StoreReadinessTests: XCTestCase {
    func testSystemGlobeAppearsWhenRequiredAcrossModesAndLayers() {
        for mode in InputMode.allCases {
            for layer in [KeyboardLayer.letters, .numbers, .symbols, .numpad] {
                for needs in [false, true] {
                    let context = KeyLayouts.Context(mode: mode, layer: layer, shift: .off, needsGlobe: needs,
                        returnTitle: "換行", spaceTitle: "空白", nextModeTitle: "英")
                    let layout = mode == .handwriting && layer == .letters
                        ? KeyLayouts.handwritingSide(returnTitle: "換行", nextModeTitle: "英", needsGlobe: needs)
                        : KeyLayouts.layout(context)
                    XCTAssertEqual(layout.rows.flatMap { $0 }.filter { $0.action == .globe }.count, needs ? 1 : 0, "\(mode) / \(layer)")
                    if layer == .numpad {
                        XCTAssertLessThanOrEqual(layout.rows.last!.reduce(0) { $0 + $1.width }, layout.columns + 0.001)
                    }
                }
            }
        }
    }

    func testStoreBuildDoesNotRetainRawTypingDebugLog() {
        #if APP_STORE
        let session = ZhuyinSession()
        session.note("synthetic-sensitive-input")
        XCTAssertTrue(session.log.isEmpty)
        #else
        XCTFail("App Store test target missing APP_STORE compilation flag")
        #endif
    }
}
