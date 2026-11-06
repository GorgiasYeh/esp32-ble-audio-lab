// BLE Audio 協定的 GATT 識別碼。訊息格式見 ProtocolV2.swift，規格：docs/research/ble-gatt.md
import CoreBluetooth
import Foundation

public enum AudioProtocol {
    public static let serviceUUID = CBUUID(string: "1C4854DF-5173-4C5C-A90E-9CE03FB69429")
    public static let audioUUID   = CBUUID(string: "E01BC75C-CFE0-4002-86A1-CB3443FE13AC")
    public static let controlUUID = CBUUID(string: "3ED2127A-8539-4300-94F5-2D99FCF1B173")
    public static let statusUUID  = CBUUID(string: "9AAA06BA-BAC7-4399-B21A-FE46726B4825")
    public static var fileUUID: CBUUID { ProtocolV2.fileUUID }

    public static let localName = "BLEAudioSim"

    /// v0.2 要求的最小 ATT MTU（每則訊息都要放進一個 notify）。
    public static let minimumMTU = 185
}

extension Data {
    mutating func appendLE(_ v: UInt32) {
        append(contentsOf: [UInt8(v & 0xFF), UInt8(v >> 8 & 0xFF), UInt8(v >> 16 & 0xFF), UInt8(v >> 24 & 0xFF)])
    }
}
