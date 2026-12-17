// Writes test/vectors.json from the watch app's own protocol code, so the web page can be
// checked byte for byte against it (test/check.mjs). Run from the PeakWeb folder:
//
//   swiftc -parse-as-library ../Sources/PeakProtocol.swift test/make-vectors.swift -o /tmp/make-vectors && /tmp/make-vectors > test/vectors.json
//
// vectors.json is kept in the repository, so the web check runs without Swift.
import Foundation

func hex(_ d: Data) -> String { PeakProtocol.hex(d) }

/// Copied from PeakLink.rgb(hue:saturation:) (PeakLink.swift needs WatchKit, so it can't be compiled here).
func rgb(hue: Double, saturation: Double) -> [Int] {
    let h = (hue - floor(hue)) * 6, s = min(1, max(0, saturation))
    let i = Int(h) % 6, f = h - floor(h)
    let p = 1 - s, q = 1 - s * f, t = 1 - s * (1 - f)
    let (r, g, b): (Double, Double, Double)
    switch i {
    case 0: (r, g, b) = (1, t, p)
    case 1: (r, g, b) = (q, 1, p)
    case 2: (r, g, b) = (p, 1, t)
    case 3: (r, g, b) = (p, q, 1)
    case 4: (r, g, b) = (t, p, 1)
    default: (r, g, b) = (1, p, q)
    }
    return [Int((r * 255).rounded()), Int((g * 255).rounded()), Int((b * 255).rounded())]
}

@main
struct MakeVectors {
    static func main() throws {
        var out: [String: Any] = [:]

        let seeds: [Data] = [
            Data(repeating: 0, count: 16),
            Data((0..<16).map { UInt8($0) }),
            Data((0..<16).map { UInt8(255 - $0 * 7) }),
            Data((0..<20).map { UInt8(($0 * 37 + 11) & 0xff) }),   // longer than 16: only the first 16 count
        ]
        out["unlock"] = seeds.map { ["seed": hex($0), "token": hex(PeakProtocol.unlockToken(seed: $0)), "legacy": hex(PeakProtocol.unlockToken(seed: $0, legacy: true))] }

        let P = PeakProtocol.Path.self
        out["packets"] = [
            ["what": "seed", "hex": hex(PeakProtocol.packet(seq: 1, opcode: .getAccessSeed))],
            ["what": "read battery", "hex": hex(PeakProtocol.packet(seq: 258, opcode: .readShort, payload: PeakProtocol.readPayload(path: P.battery)))],
            ["what": "start heat", "hex": hex(PeakProtocol.packet(seq: 0x1234, opcode: .writeShort, payload: PeakProtocol.writePayload(path: P.modeCommand, data: Data([7]))))],
            ["what": "name", "hex": hex(PeakProtocol.packet(seq: 65535, opcode: .writeShort, payload: PeakProtocol.writePayload(path: P.name, data: Data("Hi".utf8))))],
            ["what": "glow piece 2", "hex": hex(PeakProtocol.packet(seq: 9, opcode: .writeShort, payload: PeakProtocol.writePayload(path: P.lanternColor, data: Data([1, 2, 3]), offset: 80, flags: 0)))],
        ]

        let colours: [(PeakProtocol.LightPattern, String, UInt8, UInt8, UInt8)] = [
            (.solid, "solid", 47, 224, 138), (.pulse, "pulse", 255, 0, 128), (.orbit, "orbit", 10, 20, 30), (.disco, "disco", 1, 2, 3),
        ]
        out["colors"] = colours.map { item -> [String: Any] in
            let doc = PeakProtocol.colorDocument(item.0, r: item.2, g: item.3, b: item.4)
            return ["pattern": item.1, "rgb": [Int(item.2), Int(item.3), Int(item.4)], "doc": hex(doc),
                    "pieces": PeakProtocol.colorPieces(doc).map { ["offset": Int($0.offset), "flags": Int($0.flags), "data": hex($0.data)] }]
        }

        out["rgb"] = [(0.0, 0.0), (0.0, 1.0), (0.1, 0.5), (0.42, 0.8), (0.5, 1.0), (0.66, 0.33), (0.83, 0.9), (0.999, 1.0), (1.25, 0.6)]
            .map { ["h": $0.0, "s": $0.1, "rgb": rgb(hue: $0.0, saturation: $0.1)] }

        out["celsius"] = stride(from: 400, through: 620, by: 5).map { ["f": $0, "bytes": hex(PeakProtocol.bytes(PeakProtocol.celsius(fromFahrenheit: $0)))] }
        out["seconds"] = stride(from: 15, through: 180, by: 5).map { ["s": $0, "bytes": hex(PeakProtocol.bytes(Float($0)))] }
        let readings: [Float] = (0...450).map { Float($0) } + [21.37, 203.4, 255.55, 288.88, 0.25, 76.6]
        out["fahrenheit"] = readings.map { ["bytes": hex(PeakProtocol.bytes($0)), "f": PeakProtocol.fahrenheit(fromCelsius: $0)] }

        let json = try JSONSerialization.data(withJSONObject: out, options: [.prettyPrinted, .sortedKeys])
        print(String(decoding: json, as: UTF8.self))
    }
}
