import Foundation
import XCTest
@testable import MXSwipe

final class HIDPPPacketTests: XCTestCase {
    func testRequestEncodingUsesLongReportAndSoftwareID() {
        let data = HIDPPPacket.request(
            deviceIndex: 2,
            featureIndex: 0x07,
            function: 3,
            parameters: [0x01, 0xA0, 0x33]
        )
        let bytes = [UInt8](data)

        XCTAssertEqual(bytes.count, 20)
        XCTAssertEqual(bytes[0], 0x11)
        XCTAssertEqual(bytes[1], 2)
        XCTAssertEqual(bytes[2], 0x07)
        XCTAssertEqual(bytes[3], 0x3A)
        XCTAssertEqual(Array(bytes[4 ... 6]), [0x01, 0xA0, 0x33])
    }

    func testRequestEncodingSupportsCustomSoftwareID() {
        let data = HIDPPPacket.request(
            deviceIndex: 2,
            featureIndex: 0x07,
            function: 3,
            parameters: [0x01],
            softwareID: 0x0D
        )
        let bytes = [UInt8](data)

        XCTAssertEqual(bytes[3], 0x3D)
    }

    func testReceiverNotificationRegisterReadUsesShortReport() {
        let data = HIDPPPacket.shortRegisterRequest(
            deviceIndex: 0xFF,
            command: 0x81,
            address: 0x00,
            parameters: []
        )

        XCTAssertEqual(
            [UInt8](data),
            [0x10, 0xFF, 0x81, 0x00, 0x00, 0x00, 0x00]
        )
    }

    func testReceiverNotificationRegisterWritePreservesAllFlags() {
        let data = HIDPPPacket.shortRegisterRequest(
            deviceIndex: 0xFF,
            command: 0x80,
            address: 0x00,
            parameters: [0x10, 0x09, 0x04]
        )

        XCTAssertEqual(
            [UInt8](data),
            [0x10, 0xFF, 0x80, 0x00, 0x10, 0x09, 0x04]
        )
    }

    func testReceiverNotificationRegisterResponseDecodesFlagBytes() {
        let packet = HIDPPPacket.parse(
            Data([0x10, 0xFF, 0x81, 0x00, 0x10, 0x09, 0x04])
        )

        XCTAssertEqual(packet?.deviceIndex, 0xFF)
        XCTAssertEqual(packet?.featureIndex, 0x81)
        XCTAssertEqual(packet?.function, 0)
        XCTAssertEqual(packet?.softwareID, 0)
        XCTAssertEqual(packet?.parameters, [0x10, 0x09, 0x04])
    }

    func testParseReportThatIncludesReportID() {
        let packet = HIDPPPacket.parse(
            Data([0x11, 0x02, 0x07, 0x1A, 0xFF, 0xFE, 0x00])
        )

        XCTAssertEqual(packet?.reportID, 0x11)
        XCTAssertEqual(packet?.deviceIndex, 2)
        XCTAssertEqual(packet?.featureIndex, 0x07)
        XCTAssertEqual(packet?.function, 1)
        XCTAssertEqual(packet?.softwareID, 0x0A)
        XCTAssertEqual(packet?.parameters, [0xFF, 0xFE, 0x00])
    }

    func testParseReportWithoutReportID() {
        let packet = HIDPPPacket.parse(
            Data([0x02, 0x07, 0x00, 0x01, 0xA0, 0x00])
        )

        XCTAssertNil(packet?.reportID)
        XCTAssertEqual(packet?.deviceIndex, 2)
        XCTAssertEqual(packet?.featureIndex, 0x07)
        XCTAssertEqual(packet?.function, 0)
        XCTAssertEqual(packet?.softwareID, 0)
        XCTAssertEqual(packet?.parameters, [0x01, 0xA0, 0x00])
    }

    func testErrorCodeIsDecoded() {
        let packet = HIDPPPacket.parse(
            Data([0x11, 0x02, 0xFF, 0x0A, 0x07, 0x02])
        )

        XCTAssertTrue(packet?.isError == true)
        XCTAssertEqual(packet?.errorCode, 0x02)
    }

    func testBoltUnavailableSlotErrorIsDecoded() throws {
        // Captured from the receiver during discovery on macOS 27.
        let packet = try XCTUnwrap(HIDPPPacket.parse(
            Data([0x10, 0x01, 0x8F, 0x00, 0x0A, 0x09, 0x00])
        ))
        XCTAssertTrue(packet.isError)
        XCTAssertEqual(packet.deviceIndex, 1)
        XCTAssertEqual(packet.errorCode, 0x09)
        XCTAssertEqual(packet.parameters.first, HIDPPPacket.softwareID)
    }

    func testLongReportFeature8FIsNotALegacyError() throws {
        let packet = try XCTUnwrap(HIDPPPacket.parse(
            HIDPPPacket.request(
                deviceIndex: 2,
                featureIndex: 0x8F,
                function: 0,
                parameters: [0x0A, 0x09]
            )
        ))
        XCTAssertFalse(packet.isError)
        XCTAssertNil(packet.errorCode)
    }

    func testDeviceConnectionNotificationReportsEstablishedLink() {
        let packet = HIDPPPacket.parse(
            Data([0x10, 0x02, 0x41, 0x04, 0x21, 0x2D, 0x40])
        )

        XCTAssertTrue(packet?.isDeviceConnectionNotification == true)
        XCTAssertTrue(packet?.reportsEstablishedLink == true)
    }

    func testDeviceConnectionNotificationReportsMissingLink() {
        let packet = HIDPPPacket.parse(
            Data([0x10, 0x02, 0x41, 0x04, 0x61, 0x2D, 0x40])
        )

        XCTAssertTrue(packet?.isDeviceConnectionNotification == true)
        XCTAssertFalse(packet?.reportsEstablishedLink == true)
    }

    func testFeatureNotificationIsNotADeviceConnectionNotification() {
        let packet = HIDPPPacket.parse(
            Data([0x11, 0x02, 0x07, 0x00, 0x01, 0xA0, 0x00])
        )

        XCTAssertFalse(packet?.isDeviceConnectionNotification == true)
        XCTAssertFalse(packet?.reportsEstablishedLink == true)
    }

    func testHapticOffRequestClearsEnableBitAndRetainsValidIntensity() {
        let data = HIDPPPacket.request(
            deviceIndex: 1,
            featureIndex: 0x0B,
            function: 2,
            parameters: SensePanel.hapticOff
        )
        let bytes = [UInt8](data)

        XCTAssertEqual(bytes[3], 0x2A)
        XCTAssertEqual(Array(bytes[4 ... 5]), [0x00, 0x32])
    }

    func testSensePanelReportingConstantsMatchMXMaster4Protocol() {
        XCTAssertEqual(SensePanel.controlID, 0x01A0)
        XCTAssertEqual(SensePanel.divertWithRawXY, 0x33)
        XCTAssertEqual(SensePanel.restoreDefault, 0x22)
    }

    func testParseBufferMatchesParseData() throws {
        let raw: [UInt8] = [0x11, 0x02, 0x07, 0x1A, 0xFF, 0xFE, 0x00]
        let fromBuffer = try XCTUnwrap(raw.withUnsafeBufferPointer(HIDPPPacket.parse))
        XCTAssertEqual(fromBuffer, HIDPPPacket.parse(Data(raw)))
    }
}
