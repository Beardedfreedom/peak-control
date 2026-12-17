import CryptoKit
import Foundation

/// The Puffco Peak Pro's "Lorax" command format, ported from the PeakDial ESP32 firmware
/// (the version verified against a real Peak Pro). The unlock keys and the lamp format were
/// first published by PuffcoBLE (https://github.com/Fr0st3h/PuffcoBLE, MIT licence).
///
/// Everything here is plain bytes in, bytes out, with no Bluetooth, so it can be checked
/// on a Mac: web/test/make-vectors.swift writes this file's output for the web page's check.
enum PeakProtocol {
    // MARK: Bluetooth identifiers

    static let loraxService = "E276967F-EA8A-478A-A92E-D78F5DD15DD5"
    /// Older "flat" firmware. The test only reports it; it does not drive it.
    static let classicServices = ["F9A98C15-C651-4F34-B656-D100BF580000", "06CAF9C0-74D3-454F-9BE9-E30CD999C17A"]

    /// Characteristics are matched by the first group of their UUID, as the ESP32 build does.
    static let versionPrefix = "05434BCA"
    static let commandPrefix = "60133D5C"
    static let replyPrefix = "8DC5EC05"

    // MARK: Unlock keys

    static let loraxKey: [UInt8] = [0x64, 0xc6, 0x45, 0x62, 0x56, 0xf2, 0x6f, 0x5b, 0x1c, 0xa1, 0x27, 0x37, 0xa5, 0xdd, 0x71, 0xfb]
    static let legacyKey: [UInt8] = [0x15, 0x4a, 0xd9, 0x73, 0x45, 0xa2, 0x96, 0x15, 0x01, 0xb5, 0xe4, 0xf6, 0x26, 0x50, 0x9c, 0xf8]

    enum Opcode: UInt8 {
        case getAccessSeed = 0
        case unlockAccess = 1
        case readShort = 16
        case writeShort = 17
    }

    // MARK: Paths used by the test

    enum Path {
        static let name = "/u/sys/name"
        static let firmware = "/p/sys/fw/ver"
        static let battery = "/p/bat/soc"            // float, percent
        static let charging = "/p/bat/chg/stat"
        static let chamberTemp = "/p/app/htr/temp"    // float, °C
        static let heatState = "/p/app/stat/id"       // one byte
        static let profileTemp = "/u/app/hc/0/temp"   // float, °C
        static let profileTime = "/u/app/hc/0/time"   // float, seconds
        static let profileSlot = "/p/app/hcs"         // one byte, slot index
        static let modeCommand = "/p/app/mc"          // 7 = start heat, 8 = stop
        static let stealth = "/u/app/ui/stlm"         // one byte: 1 = the Peak's lights stay off
        static let sessionColor = "/u/app/hc/0/colr"  // CBOR lamp document, the colour shown during a session
        static let elapsed = "/p/app/stat/elap"       // float, seconds into the current session
        static let total = "/p/app/stat/tott"         // float, seconds the current session lasts
        static let lanternCommand = "/p/app/ltrn/cmd" // one byte: 1 = glow on, 0 = glow off
        static let lanternColor = "/p/app/ltrn/colr"  // CBOR lamp document, the idle glow's colour
        static let lanternTime = "/p/app/ltrn/time"   // float, seconds the glow stays on
    }

    static let startHeat: UInt8 = 7
    static let stopHeat: UInt8 = 8

    // MARK: Building packets

    /// Every command is `seq (2 bytes, little-endian) + opcode + payload`.
    static func packet(seq: UInt16, opcode: Opcode, payload: Data = Data()) -> Data {
        var out = Data([UInt8(seq & 0xff), UInt8(seq >> 8), opcode.rawValue])
        out.append(payload)
        return out
    }

    /// The unlock answer: the first 16 bytes of SHA-256(key + the Peak's 16-byte seed).
    static func unlockToken(seed: Data, legacy: Bool = false) -> Data {
        var input = Data(legacy ? legacyKey : loraxKey)
        input.append(Data(Array(seed).prefix(16)))
        return Data(SHA256.hash(data: input).prefix(16))
    }

    /// `offset (2) + size (2) + path`. The Peak Pro answers status 122 to large short reads,
    /// so the size stays at 125 as on the ESP32.
    static func readPayload(path: String, limit: UInt16 = 125, offset: UInt16 = 0) -> Data {
        var out = Data([UInt8(offset & 0xff), UInt8(offset >> 8), UInt8(limit & 0xff), UInt8(limit >> 8)])
        out.append(Data(path.utf8))
        return out
    }

    /// `offset (2) + flags (1) + path + 0x00 + data`. Name writes carry flag 0x04.
    static func writePayload(path: String, data: Data, offset: UInt16 = 0, flags: UInt8 = 0) -> Data {
        let flag = flags | (path.contains("/name") ? 0x04 : 0x00)
        var out = Data([UInt8(offset & 0xff), UInt8(offset >> 8), flag])
        out.append(Data(path.utf8))
        out.append(0)
        out.append(data)
        return out
    }

    // MARK: Light colours

    /// The Peak Pro stores a light colour as a small CBOR "lamp" document. This is a line-by-line
    /// port of `pd_color_cbor` in the PeakDial firmware, which was checked against the Peak's own
    /// readback.
    enum LightPattern: UInt8, CaseIterable {
        case solid = 1, pulse = 5, orbit = 7, disco = 3

        var name: String {
            switch self {
            case .solid: return "Solid"
            case .pulse: return "Pulse"
            case .orbit: return "Orbit"
            case .disco: return "Disco"
            }
        }
    }

    static func colorDocument(_ pattern: LightPattern, r: UInt8, g: UInt8, b: UInt8) -> Data {
        var out: [UInt8] = []
        func head(_ major: UInt8, _ value: Int) {
            if value < 24 {
                out.append((major << 5) | UInt8(value))
            } else if value <= 255 {
                out.append((major << 5) | 24); out.append(UInt8(value))
            } else {
                out.append((major << 5) | 25); out.append(UInt8((value >> 8) & 0xff)); out.append(UInt8(value & 0xff))
            }
        }
        func text(_ t: String) { head(3, t.utf8.count); out.append(contentsOf: t.utf8) }
        func pair(_ key: String, _ value: Int) { text(key); head(0, value) }

        let mode = pattern.rawValue
        head(5, 1); text("lamp")
        head(5, 2); text("name")
        text(mode == 1 ? "solid" : "pikaled2")
        text("param"); head(5, mode == 1 ? 1 : 8)
        if mode != 1 { pair("anim", mode == 5 ? 5 : 7) }
        text("color")
        let count = mode == 3 ? 6 : mode == 7 ? 2 : 1
        head(2, count * 3)
        if mode == 3 {
            out.append(contentsOf: [255, 0, 0, 255, 128, 0, 255, 255, 0, 0, 255, 0, 0, 80, 255, 180, 0, 255])
        } else {
            out.append(contentsOf: [r, g, b])
            if mode == 7 { out.append(contentsOf: [0, 0, 0]) }
        }
        if mode != 1 {
            pair("plNum", 0); pair("speed", mode == 3 ? 64 : 20)
            pair("bright", 255)
            text("offset"); head(4, 20)
            // Physical LED offsets from the source reference's circling preset.
            let offsets = [15360, 18773, 1707, 5120, 8533, 11947, 15360, 10240, 10240, 5120,
                           2844, 1138, 853, 19627, 19342, 17636, 0, 0, 0, 0]
            for o in offsets { head(0, mode == 5 ? 0 : o) }
            pair("plDenom", 0); pair("colorLen", count)
        }
        return Data(out)
    }

    /// A colour document goes over in 80-byte pieces, each confirmed before the next.
    /// The first piece carries flag 0x04 so the Peak replaces the old file instead of patching it.
    static func colorPieces(_ document: Data, size: Int = 80) -> [(offset: UInt16, flags: UInt8, data: Data)] {
        stride(from: 0, to: document.count, by: size).map { start in
            let piece = document.subdata(in: start..<min(document.count, start + size))
            return (UInt16(start), start == 0 ? 0x04 : 0x00, piece)
        }
    }

    // MARK: Reading replies

    struct Reply {
        let seq: UInt16
        let status: UInt8
        let payload: Data
    }

    /// Every reply is `seq (2 bytes) + status (0 = OK) + payload`.
    static func parseReply(_ data: Data) -> Reply? {
        let bytes = Array(data)
        guard bytes.count >= 3 else { return nil }
        return Reply(seq: UInt16(bytes[0]) | (UInt16(bytes[1]) << 8), status: bytes[2], payload: Data(bytes.dropFirst(3)))
    }

    /// A four-byte little-endian float, or nil when the payload is some other size or not a number.
    static func float(_ data: Data) -> Float? {
        let b = Array(data)
        guard b.count == 4 else { return nil }
        let bits = UInt32(b[0]) | (UInt32(b[1]) << 8) | (UInt32(b[2]) << 16) | (UInt32(b[3]) << 24)
        let value = Float(bitPattern: bits)
        return value.isFinite ? value : nil
    }

    static func bytes(_ value: Float) -> Data {
        let bits = value.bitPattern
        return Data([UInt8(bits & 0xff), UInt8((bits >> 8) & 0xff), UInt8((bits >> 16) & 0xff), UInt8((bits >> 24) & 0xff)])
    }

    static func celsius(fromFahrenheit f: Int) -> Float { Float(f - 32) * 5.0 / 9.0 }
    static func fahrenheit(fromCelsius c: Float) -> Int { Int((c * 1.8 + 32.0).rounded()) }

    /// Text paths (name, firmware) come back as bytes, sometimes with a trailing zero.
    static func text(_ data: Data) -> String {
        let trimmed = Array(data).prefix { $0 != 0 }
        return String(decoding: trimmed, as: UTF8.self)
    }

    static func hex(_ data: Data) -> String { data.map { String(format: "%02x", $0) }.joined() }

    /// What the heat-state byte means, using the knob firmware's names (`peakdial_ui.c`).
    /// State 4 was seen from the watch right after pairing (chamber at 76°F); the earlier
    /// builds have no name for it, so it is reported by number.
    static func describe(heatState: Int) -> String {
        switch heatState {
        case 5: return "idle"
        case 7: return "heating"
        case 8: return "session active"
        case 9: return "cooling"
        case 13: return "sleeping"
        default: return "state \(heatState)"
        }
    }

    /// Short values that are a number, not text: firmware came back as the single byte 0x21 (33).
    static func number(_ data: Data) -> Int? {
        let b = Array(data)
        guard (1...4).contains(b.count) else { return nil }
        return b.enumerated().reduce(0) { $0 | (Int($1.element) << (8 * $1.offset)) }
    }
}
