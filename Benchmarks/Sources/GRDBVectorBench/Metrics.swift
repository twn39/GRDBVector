import Darwin
import Foundation
import SQLiteVector

@inline(never)
func blackHole<T>(_ value: T) {
    withUnsafePointer(to: value) { _ in }
}

struct SplitMix64: RandomNumberGenerator, Sendable {
    private var state: UInt64

    init(seed: UInt64) {
        self.state = seed
    }

    mutating func next() -> UInt64 {
        state &+= 0x9e3779b97f4a7c15
        var z = state
        z = (z ^ (z >> 30)) &* 0xbf58476d1ce4e5b9
        z = (z ^ (z >> 27)) &* 0x94d049bb133111eb
        return z ^ (z >> 31)
    }

    mutating func nextUnitFloat() -> Float {
        Float(next() >> 40) / Float(1 << 24)
    }

    mutating func nextGaussian() -> Float {
        let u1 = max(nextUnitFloat(), 1e-7)
        let u2 = nextUnitFloat()
        return sqrt(-2.0 * log(u1)) * cos(2.0 * .pi * u2)
    }
}

struct SyntheticDataset: Sendable {
    let dimension: Int
    let corpusFloat32: [Data]
    let corpusFloat16: [Data]
    let queriesFloat32: [Data]
    let queriesFloat16: [Data]
    let buckets: [Int]

    static func generate(
        rowCount: Int,
        queryCount: Int,
        dimension: Int,
        seed: UInt64,
        clusterCount: Int = 32
    ) -> SyntheticDataset {
        var rng = SplitMix64(seed: seed)
        let effectiveClusters = max(1, min(clusterCount, rowCount))

        var centroids: [[Float]] = []
        centroids.reserveCapacity(effectiveClusters)
        for _ in 0..<effectiveClusters {
            var c = [Float](repeating: 0, count: dimension)
            for d in 0..<dimension {
                c[d] = rng.nextGaussian()
            }
            centroids.append(VectorEncoding.normalized(c))
        }

        func sampleNearCentroid(_ centroid: [Float], noiseScale: Float) -> [Float] {
            var v = [Float](repeating: 0, count: dimension)
            for d in 0..<dimension {
                v[d] = centroid[d] + rng.nextGaussian() * noiseScale
            }
            return VectorEncoding.normalized(v)
        }

        var corpusF32: [Data] = []
        var corpusF16: [Data] = []
        var buckets: [Int] = []
        corpusF32.reserveCapacity(rowCount)
        corpusF16.reserveCapacity(rowCount)
        buckets.reserveCapacity(rowCount)

        for i in 0..<rowCount {
            let centroid = centroids[i % effectiveClusters]
            let vec = sampleNearCentroid(centroid, noiseScale: 0.25)
            corpusF32.append(VectorEncoding.encodeFloat32(vec))
            corpusF16.append(VectorEncoding.encodeFloat16(vec))
            buckets.append(i % 4)
        }

        var queriesF32: [Data] = []
        var queriesF16: [Data] = []
        queriesF32.reserveCapacity(queryCount)
        queriesF16.reserveCapacity(queryCount)

        for i in 0..<queryCount {
            let centroid = centroids[(i * 7) % effectiveClusters]
            let vec = sampleNearCentroid(centroid, noiseScale: 0.20)
            queriesF32.append(VectorEncoding.encodeFloat32(vec))
            queriesF16.append(VectorEncoding.encodeFloat16(vec))
        }

        return SyntheticDataset(
            dimension: dimension,
            corpusFloat32: corpusF32,
            corpusFloat16: corpusF16,
            queriesFloat32: queriesF32,
            queriesFloat16: queriesF16,
            buckets: buckets
        )
    }
}

struct LatencyStats: Codable, Sendable {
    let samples: Int
    let minMs: Double
    let p50Ms: Double
    let p95Ms: Double
    let p99Ms: Double
    let meanMs: Double
    let qps: Double

    static func compute(milliseconds: [Double], totalElapsedMs: Double? = nil) -> LatencyStats {
        guard !milliseconds.isEmpty else {
            return LatencyStats(samples: 0, minMs: 0, p50Ms: 0, p95Ms: 0, p99Ms: 0, meanMs: 0, qps: 0)
        }
        let sorted = milliseconds.sorted()
        let total = sorted.reduce(0, +)
        let mean = total / Double(sorted.count)
        let elapsed = totalElapsedMs ?? total
        let qps = elapsed > 0 ? (Double(sorted.count) / (elapsed / 1000.0)) : 0

        func percentile(_ p: Double) -> Double {
            let idx = min(sorted.count - 1, max(0, Int(ceil(p * Double(sorted.count))) - 1))
            return sorted[idx]
        }

        return LatencyStats(
            samples: sorted.count,
            minMs: sorted[0],
            p50Ms: percentile(0.50),
            p95Ms: percentile(0.95),
            p99Ms: percentile(0.99),
            meanMs: mean,
            qps: qps
        )
    }
}

struct EncodingResult: Codable, Sendable {
    let name: String
    let dimension: Int
    let p50Us: Double
    let p95Us: Double
    let opsPerSecond: Double
}

struct SearchResult: Codable, Sendable {
    let name: String
    let buildMs: Double
    let latency: LatencyStats
    let recallAtK: Double?
    let quantizedMemoryMB: Double
    let physFootprintMB: Double
    let dbFileMB: Double
}

struct ConcurrencyResult: Codable, Sendable {
    let name: String
    let readers: Int
    let writerActive: Bool
    let readLatency: LatencyStats
    let writeCommits: Int
    let writeP50Ms: Double?
}

struct EnvironmentInfo: Codable, Sendable {
    let timestamp: String
    let osVersion: String
    let cpuCores: Int
    let physicalMemoryGB: Double
    let sqliteVectorVersion: String
    let sqliteVectorBackend: String
    let turboQuantBackend: String
    let rows: Int
    let dimension: Int
    let queries: Int
    let k: Int
    let seed: UInt64
}

struct BenchmarkReport: Codable, Sendable {
    let environment: EnvironmentInfo
    let encoding: [EncodingResult]
    let search: [SearchResult]
    let concurrency: [ConcurrencyResult]
}

extension Duration {
    var milliseconds: Double {
        let (seconds, attoseconds) = components
        return Double(seconds) * 1_000.0 + Double(attoseconds) / 1e15
    }

    var microseconds: Double {
        let (seconds, attoseconds) = components
        return Double(seconds) * 1_000_000.0 + Double(attoseconds) / 1e12
    }
}

func processPhysFootprintMB() -> Double {
    var info = task_vm_info_data_t()
    var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
    let kr = withUnsafeMutablePointer(to: &info) { ptr in
        ptr.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { intPtr in
            task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), intPtr, &count)
        }
    }
    guard kr == KERN_SUCCESS else { return 0 }
    return Double(info.phys_footprint) / (1024.0 * 1024.0)
}

func databaseFilesMB(basePath: String) -> Double {
    let fm = FileManager.default
    let candidates = [basePath, "\(basePath)-wal", "\(basePath)-shm"]
    var total: Int64 = 0
    for path in candidates {
        if let attrs = try? fm.attributesOfItem(atPath: path),
           let size = attrs[.size] as? NSNumber {
            total += size.int64Value
        }
    }
    return Double(total) / (1024.0 * 1024.0)
}
