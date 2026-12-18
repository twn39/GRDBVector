import Accelerate
import Foundation

public enum VectorEncoding {
    public static func normalized(_ values: [Float]) -> [Float] {
        guard !values.isEmpty else { return [] }
        let sumSq = vDSP.sumOfSquares(values)
        guard sumSq > 0, sumSq.isFinite else { return values }
        let norm = sqrt(sumSq)
        return vDSP.divide(values, norm)
    }

    public static func encodeFloat32(_ values: [Float]) -> Data {
        guard !values.isEmpty else { return Data() }
        return values.withUnsafeBufferPointer { Data(buffer: $0) }
    }

    public static func decodeFloat32(_ data: Data) -> [Float] {
        let count = data.count / MemoryLayout<Float>.stride
        guard count > 0 else { return [] }
        return [Float](unsafeUninitializedCapacity: count) { buffer, initializedCount in
            let byteCount = count * MemoryLayout<Float>.stride
            data.copyBytes(to: UnsafeMutableRawBufferPointer(buffer), count: byteCount)
            initializedCount = count
        }
    }

    public static func encodeFloat16(_ values: [Float]) -> Data {
        guard !values.isEmpty else { return Data() }
        let count = values.count
        var output = Data(count: count * MemoryLayout<UInt16>.stride)
        values.withUnsafeBufferPointer { srcPtr in
            output.withUnsafeMutableBytes { dstRaw in
                var src = vImage_Buffer(
                    data: UnsafeMutableRawPointer(mutating: srcPtr.baseAddress),
                    height: 1,
                    width: vImagePixelCount(count),
                    rowBytes: count * MemoryLayout<Float>.stride
                )
                var dst = vImage_Buffer(
                    data: dstRaw.baseAddress,
                    height: 1,
                    width: vImagePixelCount(count),
                    rowBytes: count * MemoryLayout<UInt16>.stride
                )
                vImageConvert_PlanarFtoPlanar16F(&src, &dst, 0)
            }
        }
        return output
    }

    public static func decodeFloat16(_ data: Data) -> [Float] {
        let count = data.count / MemoryLayout<UInt16>.stride
        guard count > 0 else { return [] }
        return [Float](unsafeUninitializedCapacity: count) { dstPtr, initializedCount in
            data.withUnsafeBytes { srcRaw in
                var src = vImage_Buffer(
                    data: UnsafeMutableRawPointer(mutating: srcRaw.baseAddress),
                    height: 1,
                    width: vImagePixelCount(count),
                    rowBytes: count * MemoryLayout<UInt16>.stride
                )
                var dst = vImage_Buffer(
                    data: dstPtr.baseAddress,
                    height: 1,
                    width: vImagePixelCount(count),
                    rowBytes: count * MemoryLayout<Float>.stride
                )
                vImageConvert_Planar16FtoPlanarF(&src, &dst, 0)
            }
            initializedCount = count
        }
    }
}
