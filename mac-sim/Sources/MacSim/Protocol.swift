// BLE Audio 協定定義（mac-sim 與 ios/ 共用同一份檔案）。
// 規格文件：docs/research/ble-gatt.md
import CoreBluetooth
import Foundation

enum AudioProtocol {
    static let serviceUUID = CBUUID(string: "1C4854DF-5173-4C5C-A90E-9CE03FB69429")
    static let audioUUID   = CBUUID(string: "E01BC75C-CFE0-4002-86A1-CB3443FE13AC")
    static let controlUUID = CBUUID(string: "3ED2127A-8539-4300-94F5-2D99FCF1B173")
    static let statusUUID  = CBUUID(string: "9AAA06BA-BAC7-4399-B21A-FE46726B4825")

    static let localName = "BLEAudioSim"

    static let headerSize = 10
    static let frameIntervalMs = 20
    static let fakePayloadSize = 60
    /// ATT MTU 至少要多大才能一次送完一個模擬封包（ATT header 3 bytes）。
    static let requiredMTU = headerSize + fakePayloadSize + 3

    enum Opcode: UInt8 {
        case start = 0x01
        case stop = 0x02
        case resend = 0x10
    }

    enum Flags {
        static let resend: UInt8 = 1 << 0
        static let segmentStart: UInt8 = 1 << 1
    }
}

struct AudioPacket: Equatable {
    var seq: UInt32
    var timestamp: UInt32
    var flags: UInt8
    var payload: Data

    func encode() -> Data {
        var d = Data(capacity: AudioProtocol.headerSize + payload.count)
        d.appendLE(seq)
        d.appendLE(timestamp)
        d.append(flags)
        d.append(UInt8(clamping: payload.count))
        d.append(payload.prefix(255))
        return d
    }

    static func decode(_ data: Data) -> AudioPacket? {
        let b = [UInt8](data)
        guard b.count >= AudioProtocol.headerSize else { return nil }
        let len = Int(b[9])
        guard b.count >= AudioProtocol.headerSize + len else { return nil }
        return AudioPacket(
            seq: readLE32(b, 0),
            timestamp: readLE32(b, 4),
            flags: b[8],
            payload: Data(b[AudioProtocol.headerSize ..< AudioProtocol.headerSize + len])
        )
    }
}

struct DeviceStatus: Equatable {
    var streaming: Bool
    var sent: UInt32

    func encode() -> Data {
        var d = Data([streaming ? 1 : 0])
        d.appendLE(sent)
        return d
    }

    static func decode(_ data: Data) -> DeviceStatus? {
        let b = [UInt8](data)
        guard b.count >= 5 else { return nil }
        return DeviceStatus(streaming: b[0] == 1, sent: readLE32(b, 1))
    }
}

private func readLE32(_ b: [UInt8], _ o: Int) -> UInt32 {
    UInt32(b[o]) | UInt32(b[o + 1]) << 8 | UInt32(b[o + 2]) << 16 | UInt32(b[o + 3]) << 24
}

extension Data {
    mutating func appendLE(_ v: UInt32) {
        append(contentsOf: [UInt8(v & 0xFF), UInt8(v >> 8 & 0xFF), UInt8(v >> 16 & 0xFF), UInt8(v >> 24 & 0xFF)])
    }
}
