import CryptoKit
import Foundation

/// Deterministic dual-star Constellation identity (matches Python `get_constellation`).
/// Seed: SHA-256(`aurum-iv:constellation:{rel}:{vidA}:{vidB}`) with sorted VIDs.
public enum AurumConstellation {
    public struct MemoryStar: Equatable, Sendable, Identifiable {
        public var id: String { memoryId }
        public let memoryId: String
        public let title: String
        public let memoryDate: String?
        public let memoryType: String?
        public let x: Double
        public let y: Double
        public let magnitude: Double
    }

    public struct PrimaryStar: Equatable, Sendable {
        public let label: String
        public let x: Double
        public let y: Double
    }

    public struct Map: Equatable, Sendable {
        public let bound: Bool
        public let relationshipId: String
        public let catalogCode: String
        public let orbitAngleDeg: Int
        public let binarySeparation: Int
        public let primaryStars: [PrimaryStar]
        public let memoryStars: [MemoryStar]

        public static let unbound = Map(
            bound: false,
            relationshipId: "",
            catalogCode: "",
            orbitAngleDeg: 0,
            binarySeparation: 0,
            primaryStars: [],
            memoryStars: []
        )
    }

    public struct StarredMemory: Sendable {
        public let memoryId: String
        public let title: String
        public let memoryDate: String?
        public let memoryType: String?
        public init(memoryId: String, title: String, memoryDate: String?, memoryType: String?) {
            self.memoryId = memoryId
            self.title = title
            self.memoryDate = memoryDate
            self.memoryType = memoryType
        }
    }

    public static func build(
        relationshipId: String,
        localVid: String,
        peerVid: String,
        localDisplayName: String,
        peerDisplayName: String,
        starred: [StarredMemory]
    ) -> Map {
        guard !relationshipId.isEmpty, !localVid.isEmpty, !peerVid.isEmpty else {
            return .unbound
        }
        let vids = [localVid, peerVid].sorted()
        let seedMaterial = Data("aurum-iv:constellation:\(relationshipId):\(vids[0]):\(vids[1])".utf8)
        let seed = Data(SHA256.hash(data: seedMaterial))

        let orbitAngle = Int(u16(seed, 0) % 180)
        let separation = 84 + Int(seed[2] % 34)
        let catalogCode = "AIV-\(seed.subdata(in: 3..<6).map { String(format: "%02X", $0) }.joined())"

        var stars: [MemoryStar] = []
        for mem in starred {
            let h = Data(SHA256.hash(data: Data("\(relationshipId):\(mem.memoryId)".utf8)))
            let theta = (Double(u16(h, 0)) / 65535.0) * 2.0 * Double.pi
            let radius = 58.0 + Double(h[2] % 95)
            let x = (220.0 + cos(theta) * radius * 1.35).rounded(1)
            let y = (140.0 + sin(theta) * radius * 0.78).rounded(1)
            let magnitude = (2.2 + Double(h[3] % 25) / 10.0).rounded(2)
            stars.append(
                MemoryStar(
                    memoryId: mem.memoryId,
                    title: mem.title,
                    memoryDate: mem.memoryDate,
                    memoryType: mem.memoryType,
                    x: x,
                    y: y,
                    magnitude: magnitude
                )
            )
        }

        return Map(
            bound: true,
            relationshipId: relationshipId,
            catalogCode: catalogCode,
            orbitAngleDeg: orbitAngle,
            binarySeparation: separation,
            primaryStars: [
                PrimaryStar(
                    label: localDisplayName,
                    x: (220.0 - Double(separation) / 2.0).rounded(1),
                    y: 140
                ),
                PrimaryStar(
                    label: peerDisplayName,
                    x: (220.0 + Double(separation) / 2.0).rounded(1),
                    y: 140
                ),
            ],
            memoryStars: stars
        )
    }

    private static func u16(_ data: Data, _ offset: Int) -> UInt16 {
        guard data.count >= offset + 2 else { return 0 }
        return UInt16(data[offset]) << 8 | UInt16(data[offset + 1])
    }
}

private extension Double {
    func rounded(_ places: Int) -> Double {
        let p = pow(10.0, Double(places))
        return (self * p).rounded() / p
    }
}
