import Accelerate
import Foundation

/// Packed vector encoding used in `messageEmbedding.vector`: little-endian IEEE 754
/// half-precision floats, `dimension × 2` bytes. Vectors are L2-normalized before
/// packing, so cosine similarity is a plain dot product.
public enum VectorCodec {
    public static func pack(_ vector: [Float]) -> Data {
        var halves = vector.map { Float16($0) }
        return halves.withUnsafeMutableBytes { Data($0) }
    }

    /// nil if `data` isn't a whole number of half floats.
    public static func unpack(_ data: Data) -> [Float]? {
        guard data.count % 2 == 0 else { return nil }
        return data.withUnsafeBytes { raw in
            raw.bindMemory(to: Float16.self).map { Float($0) }
        }
    }

    /// Scales `vector` to unit length. A zero vector stays zero.
    public static func normalized(_ vector: [Float]) -> [Float] {
        var norm: Float = 0
        vDSP_svesq(vector, 1, &norm, vDSP_Length(vector.count))
        norm = norm.squareRoot()
        guard norm > 0, norm.isFinite else { return vector }
        var scale = 1 / norm
        var out = [Float](repeating: 0, count: vector.count)
        vDSP_vsmul(vector, 1, &scale, &out, 1, vDSP_Length(vector.count))
        return out
    }
}

/// An in-memory, row-major matrix of unit vectors (Float16, half the memory of Float32)
/// with brute-force cosine top-k. 100k × 812-dim vectors take ≈160 MB.
///
/// Scoring converts fixed-size row blocks to Float32 (vImage) and multiplies each block by
/// the query with `vDSP_mmul`, so the Float32 scratch stays small. Blocks are scored in
/// parallel. A value type with no locking; `SemanticIndex` guards its copy with a lock.
public struct VectorMatrix: Sendable {
    public let dimension: Int
    public private(set) var ids: [Int64] = []
    private var storage: [Float16] = []
    private var rowOf: [Int64: Int] = [:]

    public init(dimension: Int) { self.dimension = dimension }

    /// Bulk construction from already-normalized packed rows (benchmarks, tests).
    public init(dimension: Int, ids: [Int64], storage: [Float16]) {
        precondition(storage.count == ids.count * dimension)
        self.dimension = dimension
        self.ids = ids
        self.storage = storage
        self.rowOf = Dictionary(uniqueKeysWithValues: ids.enumerated().map { ($1, $0) })
    }

    public var count: Int { ids.count }

    /// Inserts or replaces the vector for `id`. `vector` must be normalized and `dimension` long.
    public mutating func upsert(id: Int64, vector: [Float]) {
        precondition(vector.count == dimension)
        if let row = rowOf[id] {
            let base = row * dimension
            for i in 0 ..< dimension { storage[base + i] = Float16(vector[i]) }
        } else {
            rowOf[id] = ids.count
            ids.append(id)
            storage.reserveCapacity(storage.count + dimension)
            for v in vector { storage.append(Float16(v)) }
        }
    }

    /// Inserts packed Float16 bytes directly (load path; no Float32 round trip).
    mutating func upsert(id: Int64, packed: Data) {
        guard packed.count == dimension * 2 else { return }
        packed.withUnsafeBytes { raw in
            let halves = raw.bindMemory(to: Float16.self)
            if let row = rowOf[id] {
                let base = row * dimension
                for i in 0 ..< dimension { storage[base + i] = halves[i] }
            } else {
                rowOf[id] = ids.count
                ids.append(id)
                storage.append(contentsOf: halves)
            }
        }
    }

    /// Removes rows (swap-with-last, O(1) each).
    mutating func remove(ids removed: some Sequence<Int64>) {
        for id in removed {
            guard let row = rowOf.removeValue(forKey: id) else { continue }
            let last = ids.count - 1
            if row != last {
                let movedID = ids[last]
                ids[row] = movedID
                rowOf[movedID] = row
                let src = last * dimension, dst = row * dimension
                for i in 0 ..< dimension { storage[dst + i] = storage[src + i] }
            }
            ids.removeLast()
            storage.removeLast(dimension)
        }
    }

    func contains(_ id: Int64) -> Bool { rowOf[id] != nil }

    func vector(for id: Int64) -> [Float]? {
        guard let row = rowOf[id] else { return nil }
        return storage[row * dimension ..< (row + 1) * dimension].map { Float($0) }
    }

    /// The `k` best rows by dot product with `query` (normalized), best first, keeping only
    /// scores ≥ `minimum`. Ties break on the larger id so results are deterministic.
    public func topK(_ query: [Float], k: Int, minimum: Float = -.infinity) -> [(id: Int64, score: Float)] {
        guard k > 0, count > 0, query.count == dimension else { return [] }
        let scores = scoreAll(query)
        var picked: [(id: Int64, score: Float)] = []
        picked.reserveCapacity(min(count, k * 4))
        // Cheap pre-filter: find the k-th best score with a partial selection over a copy.
        var threshold = minimum
        if count > k {
            var copy = scores
            let kth = copy.count - k
            copy.withUnsafeMutableBufferPointer { buffer in
                Self.nthElement(buffer, kth)
            }
            threshold = max(threshold, copy[kth])
        }
        for (row, score) in scores.enumerated() where score >= threshold {
            picked.append((ids[row], score))
        }
        picked.sort { $0.score != $1.score ? $0.score > $1.score : $0.id > $1.id }
        return Array(picked.prefix(k))
    }

    /// Dot product of `query` with every row.
    public func scoreAll(_ query: [Float]) -> [Float] {
        let n = count, d = dimension
        var scores = [Float](repeating: 0, count: n)
        let block = 2048
        let blocks = (n + block - 1) / block
        storage.withUnsafeBufferPointer { matrix in
            scores.withUnsafeMutableBufferPointer { out in
                let matrixBase = UnsafeMutableRawPointer(mutating: matrix.baseAddress!)
                let outBase = out.baseAddress!
                DispatchQueue.concurrentPerform(iterations: blocks) { b in
                    let start = b * block
                    let rows = min(block, n - start)
                    let scratch = UnsafeMutablePointer<Float>.allocate(capacity: rows * d)
                    defer { scratch.deallocate() }
                    var src = vImage_Buffer(data: matrixBase.advanced(by: start * d * 2), height: 1,
                                            width: vImagePixelCount(rows * d), rowBytes: rows * d * 2)
                    var dst = vImage_Buffer(data: scratch, height: 1, width: vImagePixelCount(rows * d), rowBytes: rows * d * 4)
                    vImageConvert_Planar16FtoPlanarF(&src, &dst, vImage_Flags(kvImageNoFlags))
                    query.withUnsafeBufferPointer { q in
                        // (rows × d) · (d × 1) → rows × 1
                        vDSP_mmul(scratch, 1, q.baseAddress!, 1, outBase.advanced(by: start), 1,
                                  vDSP_Length(rows), 1, vDSP_Length(d))
                    }
                }
            }
        }
        return scores
    }

    /// Quickselect: afterwards `buffer[n]` holds the value that would be there if sorted ascending.
    static func nthElement(_ buffer: UnsafeMutableBufferPointer<Float>, _ n: Int) {
        var lo = 0, hi = buffer.count - 1
        while lo < hi {
            let pivot = buffer[(lo + hi) / 2]
            var i = lo, j = hi
            while i <= j {
                while buffer[i] < pivot { i += 1 }
                while buffer[j] > pivot { j -= 1 }
                if i <= j { buffer.swapAt(i, j); i += 1; j -= 1 }
            }
            if n <= j { hi = j } else if n >= i { lo = i } else { return }
        }
    }
}
