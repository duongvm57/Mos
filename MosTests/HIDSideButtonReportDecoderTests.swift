import XCTest
@testable import Mos_Debug

final class HIDSideButtonReportDecoderTests: XCTestCase {

    private typealias T = HIDSideButtonReportDecoder.Transition

    func testBackButtonPressAndRelease() {
        var decoder = HIDSideButtonReportDecoder()
        XCTAssertEqual(decoder.decode([0x01, 0x08, 0, 0]), [T(button: 3, down: true)])
        XCTAssertEqual(decoder.decode([0x01, 0x00, 0, 0]), [T(button: 3, down: false)])
    }

    func testForwardButtonPressAndRelease() {
        var decoder = HIDSideButtonReportDecoder()
        XCTAssertEqual(decoder.decode([0x01, 0x10]), [T(button: 4, down: true)])
        XCTAssertEqual(decoder.decode([0x01, 0x00]), [T(button: 4, down: false)])
    }

    func testPrimaryButtonsAndMotionAreIgnored() {
        var decoder = HIDSideButtonReportDecoder()
        XCTAssertEqual(decoder.decode([0x01, 0x07, 0x05, 0xFB]), [])
        // 按住侧键时移动或点击主键不重复发送
        XCTAssertEqual(decoder.decode([0x01, 0x09]), [T(button: 3, down: true)])
        XCTAssertEqual(decoder.decode([0x01, 0x0B, 0x10, 0x02]), [])
    }

    func testBothSideButtonsTogether() {
        var decoder = HIDSideButtonReportDecoder()
        XCTAssertEqual(decoder.decode([0x01, 0x18]), [T(button: 3, down: true), T(button: 4, down: true)])
        XCTAssertEqual(decoder.decode([0x01, 0x10]), [T(button: 3, down: false)])
    }

    func testShortReportIsIgnored() {
        var decoder = HIDSideButtonReportDecoder()
        XCTAssertEqual(decoder.decode([0x01]), [])
        XCTAssertEqual(decoder.decode([]), [])
    }

    func testReleaseAllReleasesOnlyPressedButtons() {
        var decoder = HIDSideButtonReportDecoder()
        _ = decoder.decode([0x01, 0x10])
        XCTAssertEqual(decoder.releaseAll(), [T(button: 4, down: false)])
        XCTAssertEqual(decoder.releaseAll(), [])
        XCTAssertEqual(decoder.pressedState, 0)
    }

    func testSupportedDevicesIncludeDeluxM729DB() {
        XCTAssertTrue(HIDSideButtonDevice.supported.contains(HIDSideButtonDevice(vendorID: 0x248A, productID: 0x8266)))
    }
}
