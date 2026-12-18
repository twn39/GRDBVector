import Foundation

public enum VectorType: String, Sendable, Hashable, CaseIterable, Codable {
    case float32 = "FLOAT32"
    case float16 = "FLOAT16"
    case bfloat16 = "FLOATB16"
    case int8 = "INT8"
    case uint8 = "UINT8"
    case oneBit = "1BIT"
}

public enum DistanceMetric: String, Sendable, Hashable, CaseIterable, Codable {
    case l2 = "L2"
    case squaredL2 = "SQUARED_L2"
    case l1 = "L1"
    case cosine = "COSINE"
    case dot = "DOT"
    case hamming = "HAMMING"
}

public enum QuantizationType: String, Sendable, Hashable, CaseIterable, Codable {
    case int8 = "INT8"
    case uint8 = "UINT8"
    case oneBit = "1BIT"
    case turbo2 = "TURBO2"
    case turbo3 = "TURBO3"
    case turbo4 = "TURBO4"
}

public struct VectorOptions: Sendable, Hashable, Codable {
    public var dimension: Int
    public var type: VectorType
    public var distance: DistanceMetric
    public var normalized: Bool
    public var maxMemoryMB: Int?

    public init(
        dimension: Int,
        type: VectorType = .float32,
        distance: DistanceMetric = .cosine,
        normalized: Bool = false,
        maxMemoryMB: Int? = nil
    ) {
        self.dimension = dimension
        self.type = type
        self.distance = distance
        self.normalized = normalized
        self.maxMemoryMB = maxMemoryMB
    }

    public var sqlOptionString: String {
        var parts = [
            "type=\(type.rawValue)",
            "dimension=\(dimension)",
            "distance=\(distance.rawValue)",
        ]
        if normalized {
            parts.append("normalized=1")
        }
        if let maxMemoryMB {
            parts.append("max_memory=\(maxMemoryMB)MB")
        }
        return parts.joined(separator: ",")
    }
}

public struct QuantizeOptions: Sendable, Hashable, Codable {
    public var type: QuantizationType
    public var maxMemoryMB: Int?

    public init(type: QuantizationType = .int8, maxMemoryMB: Int? = nil) {
        self.type = type
        self.maxMemoryMB = maxMemoryMB
    }

    public var sqlOptionString: String {
        var parts = ["qtype=\(type.rawValue)"]
        if let maxMemoryMB {
            parts.append("max_memory=\(maxMemoryMB)MB")
        }
        return parts.joined(separator: ",")
    }
}

public struct VectorMatch: Sendable, Hashable, Codable {
    public let rowid: Int64
    public let distance: Double

    public init(rowid: Int64, distance: Double) {
        self.rowid = rowid
        self.distance = distance
    }
}
