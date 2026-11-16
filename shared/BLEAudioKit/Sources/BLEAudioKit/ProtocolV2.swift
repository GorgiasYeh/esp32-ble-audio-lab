// BLE Audio 協定 v0.2 編解碼。規格：docs/research/ble-gatt.md（v0.2 一節）。
// 規格與本檔不一致時以規格為準，並同時修正兩邊與 ProtocolV2Tests 的位元組範例。
import CoreBluetooth
import Foundation

public enum ProtocolV2 {
    public static let versionMajor: UInt8 = 0
    public static let versionMinor: UInt8 = 3  // 0.3：加入 unpair（ADR 0012）

    /// v0.2 新增：檔案傳輸 Notify。其餘 UUID 沿用 `AudioProtocol`。
    public static let fileUUID = CBUUID(string: "4233C421-F3CC-4E34-951A-27B8C6A14B35")

    /// 每個 Opus frame 的長度（v0.2 固定）。
    public static let frameMs = 20
    public static let streamHeaderSize = 10
    public static let fileChunkHeaderSize = 8
    public static let fileEntrySize = 23

    public enum Opcode: UInt8, CaseIterable {
        case getInfo = 0x00
        case startRecording = 0x01
        case stopRecording = 0x02
        case getStatus = 0x03
        case setTime = 0x04
        case addMarker = 0x05
        case unpair = 0x06  // ADR 0012：刪除這支手機的綁定並斷線
        case resend = 0x10
        case listFiles = 0x20
        case readFile = 0x21
        case deleteFile = 0x22
        case getMarkers = 0x23
        case setFault = 0x30
    }

    public enum Result: UInt8 {
        case ok = 0x00
        case unknownOpcode = 0x01
        case badParam = 0x02
        case invalidState = 0x03
        case notFound = 0x04
        case noSpace = 0x05
        case storageError = 0x06
        case unsupported = 0x07
        case busy = 0x08
    }

    public enum Source: UInt8 {
        case device = 0   // 實體按鍵 / 觸控
        case app = 1      // Control 指令
        case auto = 2     // 裝置自動（低電量、空間滿）
    }

    /// getInfo 的 capabilities 位元。
    public enum Capabilities {
        /// 支援 setFault（只有虛擬裝置）。
        public static let faultInjection: UInt16 = 1 << 0
    }

    public enum StreamFlags {
        public static let resend: UInt8 = 1 << 0
        public static let sessionStart: UInt8 = 1 << 1
        public static let sessionEnd: UInt8 = 1 << 2
    }

    public enum Warning: UInt8 {
        case batteryLow = 0x01
        case storageNearlyFull = 0x02
        case storageError = 0x03
        case storageFull = 0x04
    }

    public enum StopReason: UInt8 {
        case user = 0
        case batteryLow = 1
        case storageFull = 2
        case error = 3
    }
}

// MARK: - Control（App → 裝置，Write With Response）

/// Control 寫入：`[opcode u8][req_id u8][參數]`。
public enum Command: Equatable {
    case getInfo
    case startRecording
    case stopRecording
    case getStatus
    case setTime(unix: UInt32, tzOffsetMin: Int16)
    case addMarker
    case unpair
    case resend(session: UInt32, fromSeq: UInt32, toSeq: UInt32)
    case listFiles(startIndex: UInt16)
    case readFile(session: UInt32, offset: UInt32, length: UInt32)
    case deleteFile(session: UInt32)
    case getMarkers(session: UInt32, startIndex: UInt16)
    /// 只有虛擬裝置支援；韌體回 `unsupported`。dropPermille：每千個封包丟幾個。
    case setFault(dropPermille: UInt16, disconnectAfterMs: UInt32, throttlePercent: UInt8)

    public var opcode: ProtocolV2.Opcode {
        switch self {
        case .getInfo: .getInfo
        case .startRecording: .startRecording
        case .stopRecording: .stopRecording
        case .getStatus: .getStatus
        case .setTime: .setTime
        case .addMarker: .addMarker
        case .unpair: .unpair
        case .resend: .resend
        case .listFiles: .listFiles
        case .readFile: .readFile
        case .deleteFile: .deleteFile
        case .getMarkers: .getMarkers
        case .setFault: .setFault
        }
    }

    public func encode(reqID: UInt8) -> Data {
        var w = ByteWriter()
        w.u8(opcode.rawValue)
        w.u8(reqID)
        switch self {
        case .getInfo, .startRecording, .stopRecording, .getStatus, .addMarker, .unpair: break
        case let .setTime(unix, tz): w.u32(unix); w.i16(tz)
        case let .resend(s, from, to): w.u32(s); w.u32(from); w.u32(to)
        case let .listFiles(i): w.u16(i)
        case let .readFile(s, off, len): w.u32(s); w.u32(off); w.u32(len)
        case let .deleteFile(s): w.u32(s)
        case let .getMarkers(s, i): w.u32(s); w.u16(i)
        case let .setFault(d, ms, t): w.u16(d); w.u32(ms); w.u8(t)
        }
        return w.data
    }

    public enum DecodeError: Error, Equatable {
        case tooShort
        case unknownOpcode(UInt8, reqID: UInt8)
        case badParam(ProtocolV2.Opcode, reqID: UInt8)
    }

    /// 裝置端解碼。失敗時帶回 opcode / req_id，方便回錯誤碼。
    public static func decode(_ data: Data) -> Swift.Result<(reqID: UInt8, command: Command), DecodeError> {
        var r = ByteReader(data)
        guard let op = r.u8(), let reqID = r.u8() else { return .failure(.tooShort) }
        guard let opcode = ProtocolV2.Opcode(rawValue: op) else { return .failure(.unknownOpcode(op, reqID: reqID)) }
        let cmd: Command?
        switch opcode {
        case .getInfo: cmd = .getInfo
        case .startRecording: cmd = .startRecording
        case .stopRecording: cmd = .stopRecording
        case .getStatus: cmd = .getStatus
        case .addMarker: cmd = .addMarker
        case .unpair: cmd = .unpair
        case .setTime:
            cmd = r.u32().flatMap { u in r.i16().map { .setTime(unix: u, tzOffsetMin: $0) } }
        case .resend:
            if let s = r.u32(), let f = r.u32(), let t = r.u32(), f <= t {
                cmd = .resend(session: s, fromSeq: f, toSeq: t)
            } else { cmd = nil }
        case .listFiles: cmd = r.u16().map { .listFiles(startIndex: $0) }
        case .readFile:
            if let s = r.u32(), let o = r.u32(), let l = r.u32() { cmd = .readFile(session: s, offset: o, length: l) } else { cmd = nil }
        case .deleteFile: cmd = r.u32().map { .deleteFile(session: $0) }
        case .getMarkers:
            if let s = r.u32(), let i = r.u16() { cmd = .getMarkers(session: s, startIndex: i) } else { cmd = nil }
        case .setFault:
            if let d = r.u16(), let ms = r.u32(), let t = r.u8(), d <= 1000, t <= 100 {
                cmd = .setFault(dropPermille: d, disconnectAfterMs: ms, throttlePercent: t)
            } else { cmd = nil }
        }
        guard let cmd else { return .failure(.badParam(opcode, reqID: reqID)) }
        return .success((reqID, cmd))
    }
}

// MARK: - Status（裝置 → App，Read + Notify）

public struct StatusSnapshot: Equatable {
    public enum State: UInt8 { case idle = 0, recording = 1 }

    public var state: State
    /// 0 = 未錄音。
    public var session: UInt32
    /// 本段已錄的 frame 數（× 20 ms = 時長）。
    public var frames: UInt32
    public var markers: UInt16
    public var batteryPercent: UInt8
    public var charging: Bool
    public var timeValid: Bool
    public var syncing: Bool
    /// SD 剩餘可錄分鐘數（依目前碼率估算）。
    public var freeMinutes: UInt16
    /// 尚未被 App 確認刪除的檔案數。
    public var unsyncedFiles: UInt16
    /// 最近一次狀態變化的來源。
    public var source: ProtocolV2.Source

    public init(state: State = .idle, session: UInt32 = 0, frames: UInt32 = 0, markers: UInt16 = 0,
                batteryPercent: UInt8 = 100, charging: Bool = false, timeValid: Bool = false, syncing: Bool = false,
                freeMinutes: UInt16 = 0, unsyncedFiles: UInt16 = 0, source: ProtocolV2.Source = .device) {
        self.state = state; self.session = session; self.frames = frames; self.markers = markers
        self.batteryPercent = batteryPercent; self.charging = charging; self.timeValid = timeValid
        self.syncing = syncing; self.freeMinutes = freeMinutes; self.unsyncedFiles = unsyncedFiles
        self.source = source
    }

    static let size = 18

    func write(_ w: inout ByteWriter) {
        w.u8(state.rawValue)
        w.u8((charging ? 1 : 0) | (timeValid ? 2 : 0) | (syncing ? 4 : 0))
        w.u32(session); w.u32(frames); w.u16(markers)
        w.u8(batteryPercent); w.u16(freeMinutes); w.u16(unsyncedFiles); w.u8(source.rawValue)
    }

    static func read(_ r: inout ByteReader) -> StatusSnapshot? {
        guard let st = r.u8().flatMap(State.init), let fl = r.u8(), let se = r.u32(), let fr = r.u32(),
              let mk = r.u16(), let bat = r.u8(), let free = r.u16(), let un = r.u16(),
              let src = r.u8().flatMap(ProtocolV2.Source.init) else { return nil }
        return StatusSnapshot(state: st, session: se, frames: fr, markers: mk, batteryPercent: bat,
                              charging: fl & 1 != 0, timeValid: fl & 2 != 0, syncing: fl & 4 != 0,
                              freeMinutes: free, unsyncedFiles: un, source: src)
    }
}

public struct DeviceInfo: Equatable {
    public var protoMajor: UInt8
    public var protoMinor: UInt8
    /// bit0 = 支援 setFault（虛擬裝置）
    public var capabilities: UInt16
    public var firmware: String

    public init(protoMajor: UInt8 = ProtocolV2.versionMajor, protoMinor: UInt8 = ProtocolV2.versionMinor,
                capabilities: UInt16 = 0, firmware: String) {
        self.protoMajor = protoMajor; self.protoMinor = protoMinor
        self.capabilities = capabilities; self.firmware = firmware
    }

    public static let capFaultInjection: UInt16 = 1 << 0
}

public struct FileEntry: Equatable {
    public var session: UInt32
    /// 開始時間（unix 秒）；裝置未對時為 0。
    public var startUnix: UInt32
    public var frames: UInt32
    public var size: UInt32
    public var crc32: UInt32
    public var markers: UInt16
    /// 正在錄的那一段（還不能讀）。
    public var recording: Bool

    public init(session: UInt32, startUnix: UInt32, frames: UInt32, size: UInt32, crc32: UInt32,
                markers: UInt16, recording: Bool = false) {
        self.session = session; self.startUnix = startUnix; self.frames = frames; self.size = size
        self.crc32 = crc32; self.markers = markers; self.recording = recording
    }
}

/// Status Notify 的所有訊息：`[kind u8][內容]`。
public enum DeviceMessage: Equatable {
    case status(StatusSnapshot)
    case response(Response)
    case sessionStarted(session: UInt32, startUnix: UInt32, source: ProtocolV2.Source)
    case sessionStopped(session: UInt32, frames: UInt32, reason: ProtocolV2.StopReason, source: ProtocolV2.Source)
    case marker(session: UInt32, frame: UInt32, index: UInt16, source: ProtocolV2.Source)
    case warning(ProtocolV2.Warning)

    public enum Kind: UInt8 {
        case status = 0x01
        case response = 0x02
        case sessionStarted = 0x10
        case sessionStopped = 0x11
        case marker = 0x12
        case warning = 0x13
    }

    public struct Response: Equatable {
        /// 原樣帶回請求的 opcode（unknown_opcode 時不在 `Opcode` 列舉內）。
        public var rawOpcode: UInt8
        public var reqID: UInt8
        public var result: ProtocolV2.Result
        public var body: Body

        public var opcode: ProtocolV2.Opcode? { ProtocolV2.Opcode(rawValue: rawOpcode) }

        public init(opcode: ProtocolV2.Opcode, reqID: UInt8, result: ProtocolV2.Result, body: Body = .none) {
            self.init(rawOpcode: opcode.rawValue, reqID: reqID, result: result, body: body)
        }

        public init(rawOpcode: UInt8, reqID: UInt8, result: ProtocolV2.Result, body: Body = .none) {
            self.rawOpcode = rawOpcode; self.reqID = reqID; self.result = result; self.body = body
        }
    }

    /// 回應內容依 opcode 決定；result ≠ ok 時一律 `.none`。
    public enum Body: Equatable {
        case none
        case info(DeviceInfo)
        case session(UInt32)                 // start / stop
        case status(StatusSnapshot)          // getStatus
        case files(total: UInt16, startIndex: UInt16, entries: [FileEntry])
        case readFile(length: UInt32)        // 實際會送出的 bytes
        case markers(total: UInt16, startIndex: UInt16, frames: [UInt32])
    }

    public func encode() -> Data {
        var w = ByteWriter()
        switch self {
        case let .status(s):
            w.u8(Kind.status.rawValue); s.write(&w)
        case let .response(r):
            w.u8(Kind.response.rawValue); w.u8(r.rawOpcode); w.u8(r.reqID); w.u8(r.result.rawValue)
            switch r.body {
            case .none: break
            case let .info(i):
                w.u8(i.protoMajor); w.u8(i.protoMinor); w.u16(i.capabilities)
                let fw = Data(i.firmware.utf8.prefix(32)); w.u8(UInt8(fw.count)); w.bytes(fw)
            case let .session(s): w.u32(s)
            case let .status(s): s.write(&w)
            case let .files(total, start, entries):
                w.u16(total); w.u16(start); w.u8(UInt8(entries.count))
                for e in entries {
                    w.u32(e.session); w.u32(e.startUnix); w.u32(e.frames); w.u32(e.size); w.u32(e.crc32)
                    w.u16(e.markers); w.u8(e.recording ? 1 : 0)
                }
            case let .readFile(len): w.u32(len)
            case let .markers(total, start, frames):
                w.u16(total); w.u16(start); w.u8(UInt8(frames.count)); frames.forEach { w.u32($0) }
            }
        case let .sessionStarted(s, t, src):
            w.u8(Kind.sessionStarted.rawValue); w.u32(s); w.u32(t); w.u8(src.rawValue)
        case let .sessionStopped(s, f, reason, src):
            w.u8(Kind.sessionStopped.rawValue); w.u32(s); w.u32(f); w.u8(reason.rawValue); w.u8(src.rawValue)
        case let .marker(s, f, i, src):
            w.u8(Kind.marker.rawValue); w.u32(s); w.u32(f); w.u16(i); w.u8(src.rawValue)
        case let .warning(code):
            w.u8(Kind.warning.rawValue); w.u8(code.rawValue)
        }
        return w.data
    }

    public static func decode(_ data: Data) -> DeviceMessage? {
        var r = ByteReader(data)
        guard let kind = r.u8().flatMap(Kind.init) else { return nil }
        switch kind {
        case .status:
            return StatusSnapshot.read(&r).map { .status($0) }
        case .response:
            guard let raw = r.u8(), let req = r.u8(),
                  let res = r.u8().flatMap(ProtocolV2.Result.init) else { return nil }
            guard res == .ok else { return .response(.init(rawOpcode: raw, reqID: req, result: res)) }
            guard let op = ProtocolV2.Opcode(rawValue: raw), let body = decodeBody(op, &r) else { return nil }
            return .response(.init(opcode: op, reqID: req, result: res, body: body))
        case .sessionStarted:
            guard let s = r.u32(), let t = r.u32(), let src = r.u8().flatMap(ProtocolV2.Source.init) else { return nil }
            return .sessionStarted(session: s, startUnix: t, source: src)
        case .sessionStopped:
            guard let s = r.u32(), let f = r.u32(), let reason = r.u8().flatMap(ProtocolV2.StopReason.init),
                  let src = r.u8().flatMap(ProtocolV2.Source.init) else { return nil }
            return .sessionStopped(session: s, frames: f, reason: reason, source: src)
        case .marker:
            guard let s = r.u32(), let f = r.u32(), let i = r.u16(),
                  let src = r.u8().flatMap(ProtocolV2.Source.init) else { return nil }
            return .marker(session: s, frame: f, index: i, source: src)
        case .warning:
            return r.u8().flatMap(ProtocolV2.Warning.init).map { .warning($0) }
        }
    }

    private static func decodeBody(_ op: ProtocolV2.Opcode, _ r: inout ByteReader) -> Body? {
        switch op {
        case .getInfo:
            guard let ma = r.u8(), let mi = r.u8(), let cap = r.u16(), let n = r.u8(), let fw = r.bytes(Int(n)) else { return nil }
            return .info(DeviceInfo(protoMajor: ma, protoMinor: mi, capabilities: cap,
                                    firmware: String(decoding: fw, as: UTF8.self)))
        case .startRecording, .stopRecording:
            return r.u32().map { .session($0) }
        case .getStatus:
            return StatusSnapshot.read(&r).map { .status($0) }
        case .listFiles:
            guard let total = r.u16(), let start = r.u16(), let n = r.u8() else { return nil }
            var entries: [FileEntry] = []
            for _ in 0 ..< n {
                guard let s = r.u32(), let t = r.u32(), let f = r.u32(), let sz = r.u32(), let c = r.u32(),
                      let m = r.u16(), let rec = r.u8() else { return nil }
                entries.append(FileEntry(session: s, startUnix: t, frames: f, size: sz, crc32: c, markers: m, recording: rec != 0))
            }
            return .files(total: total, startIndex: start, entries: entries)
        case .readFile:
            return r.u32().map { .readFile(length: $0) }
        case .getMarkers:
            guard let total = r.u16(), let start = r.u16(), let n = r.u8() else { return nil }
            var frames: [UInt32] = []
            for _ in 0 ..< n { guard let f = r.u32() else { return nil }; frames.append(f) }
            return .markers(total: total, startIndex: start, frames: frames)
        case .setTime, .addMarker, .unpair, .resend, .deleteFile, .setFault:
            return Body.none
        }
    }

    /// 一則回應最多放幾筆，才能塞進一個 notify（MTU − 3）。
    public static func maxFileEntries(mtu: Int) -> Int { max(0, (mtu - 3 - 9) / ProtocolV2.fileEntrySize) }
    public static func maxMarkerFrames(mtu: Int) -> Int { max(0, (mtu - 3 - 9) / 4) }
}

// MARK: - Audio（裝置 → App，Notify）

/// v0.2 串流封包：`[session u32][seq u32][flags u8][count u8]` + count 個 `[len u8][Opus frame]`。
/// seq 是第一個 frame 在本段的 frame 序號（每 frame 20 ms），所以缺口以 frame 計。
public struct StreamPacket: Equatable {
    public var session: UInt32
    public var seq: UInt32
    public var flags: UInt8
    public var frames: [Data]

    public init(session: UInt32, seq: UInt32, flags: UInt8 = 0, frames: [Data]) {
        self.session = session; self.seq = seq; self.flags = flags; self.frames = frames
    }

    /// 下一個封包預期的 seq。
    public var nextSeq: UInt32 { seq &+ UInt32(frames.count) }
    /// 本封包第一個 frame 距本段開始的毫秒數。
    public var offsetMs: UInt64 { UInt64(seq) * UInt64(ProtocolV2.frameMs) }

    public func encode() -> Data {
        var w = ByteWriter()
        w.u32(session); w.u32(seq); w.u8(flags); w.u8(UInt8(frames.count))
        for f in frames { w.u8(UInt8(f.count)); w.bytes(f) }
        return w.data
    }

    public static func decode(_ data: Data) -> StreamPacket? {
        var r = ByteReader(data)
        guard let s = r.u32(), let q = r.u32(), let fl = r.u8(), let n = r.u8() else { return nil }
        var frames: [Data] = []
        for _ in 0 ..< n {
            guard let len = r.u8(), let f = r.bytes(Int(len)) else { return nil }
            frames.append(f)
        }
        return StreamPacket(session: s, seq: q, flags: fl, frames: frames)
    }

    /// 每個 frame 長度不超過 255，且能放進 MTU（frame 數不同時封包大小也不同）。
    public static func encodedSize(frameSizes: [Int]) -> Int {
        ProtocolV2.streamHeaderSize + frameSizes.reduce(0) { $0 + 1 + $1 }
    }
}

// MARK: - File（裝置 → App，Notify）

/// 檔案分塊：`[session u32][offset u32][data]`，長度由 notify 長度決定。
public struct FileChunk: Equatable {
    public var session: UInt32
    public var offset: UInt32
    public var data: Data

    public init(session: UInt32, offset: UInt32, data: Data) {
        self.session = session; self.offset = offset; self.data = data
    }

    public func encode() -> Data {
        var w = ByteWriter()
        w.u32(session); w.u32(offset); w.bytes(data)
        return w.data
    }

    public static func decode(_ data: Data) -> FileChunk? {
        var r = ByteReader(data)
        guard let s = r.u32(), let o = r.u32() else { return nil }
        return FileChunk(session: s, offset: o, data: r.rest())
    }
}

// MARK: - 裝置端檔案格式（.baf）

/// 裝置上每段錄音一個檔：16 bytes header + 連續的 `[len u8][Opus frame]`。
/// App 讀回後轉成 .ogg；CRC32 算整個檔案（IEEE 802.3，與 zlib 相同）。
public struct RecordingFileHeader: Equatable {
    public static let magic = Data("BAF1".utf8)
    public static let size = 16

    public var session: UInt32
    public var startUnix: UInt32
    public var sampleRate: UInt16
    public var channels: UInt8
    public var frameMs: UInt8

    public init(session: UInt32, startUnix: UInt32, sampleRate: UInt16 = 16000, channels: UInt8 = 1,
                frameMs: UInt8 = UInt8(ProtocolV2.frameMs)) {
        self.session = session; self.startUnix = startUnix; self.sampleRate = sampleRate
        self.channels = channels; self.frameMs = frameMs
    }

    public func encode() -> Data {
        var w = ByteWriter()
        w.bytes(Self.magic); w.u32(session); w.u32(startUnix); w.u16(sampleRate); w.u8(channels); w.u8(frameMs)
        return w.data
    }

    public static func decode(_ data: Data) -> RecordingFileHeader? {
        var r = ByteReader(data)
        guard r.bytes(4) == magic, let s = r.u32(), let t = r.u32(), let sr = r.u16(), let ch = r.u8(),
              let fm = r.u8() else { return nil }
        return RecordingFileHeader(session: s, startUnix: t, sampleRate: sr, channels: ch, frameMs: fm)
    }
}

public enum CRC32 {
    private static let table: [UInt32] = (0 ..< 256).map { i -> UInt32 in
        var c = UInt32(i)
        for _ in 0 ..< 8 { c = c & 1 != 0 ? 0xEDB8_8320 ^ (c >> 1) : c >> 1 }
        return c
    }

    public static func update(_ crc: UInt32, _ data: Data) -> UInt32 {
        var c = ~crc
        for b in data { c = table[Int((c ^ UInt32(b)) & 0xFF)] ^ (c >> 8) }
        return ~c
    }

    public static func checksum(_ data: Data) -> UInt32 { update(0, data) }
}

// MARK: - 位元組讀寫（little-endian）

struct ByteWriter {
    var data = Data()
    mutating func u8(_ v: UInt8) { data.append(v) }
    mutating func u16(_ v: UInt16) { data.append(contentsOf: [UInt8(v & 0xFF), UInt8(v >> 8)]) }
    mutating func i16(_ v: Int16) { u16(UInt16(bitPattern: v)) }
    mutating func u32(_ v: UInt32) { data.appendLE(v) }
    mutating func bytes(_ d: Data) { data.append(d) }
}

struct ByteReader {
    private let b: [UInt8]
    private var i = 0
    init(_ d: Data) { b = [UInt8](d) }

    mutating func u8() -> UInt8? {
        guard i < b.count else { return nil }
        defer { i += 1 }
        return b[i]
    }

    mutating func u16() -> UInt16? {
        guard i + 2 <= b.count else { return nil }
        defer { i += 2 }
        return UInt16(b[i]) | UInt16(b[i + 1]) << 8
    }

    mutating func i16() -> Int16? { u16().map { Int16(bitPattern: $0) } }

    mutating func u32() -> UInt32? {
        guard i + 4 <= b.count else { return nil }
        defer { i += 4 }
        return UInt32(b[i]) | UInt32(b[i + 1]) << 8 | UInt32(b[i + 2]) << 16 | UInt32(b[i + 3]) << 24
    }

    mutating func bytes(_ n: Int) -> Data? {
        guard n >= 0, i + n <= b.count else { return nil }
        defer { i += n }
        return Data(b[i ..< i + n])
    }

    mutating func rest() -> Data {
        defer { i = b.count }
        return Data(b[i...])
    }
}
