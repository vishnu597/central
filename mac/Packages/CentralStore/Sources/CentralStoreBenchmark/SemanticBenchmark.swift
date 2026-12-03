import CentralStore
import Foundation

// `swift run -c release CentralStoreBenchmark semantic [vectorCount]`
//
// 1. Brute-force cosine top-50 over synthetic unit vectors (Float16) at the dimensions of
//    the shipped embedders (300 = word average, 812 = hybrid).
// 2. On-device embedding throughput for each NaturalLanguage strategy on this Mac.
func runSemanticBenchmark(vectorCount n: Int) {
    var rng = SplitMix64(state: 42)
    func uniform() -> Float { Float(rng.next() >> 40) / Float(1 << 23) - 1 }
    print("Semantic: brute-force top-50, \(n) vectors, 50 queries each")
    print("| dim | memory MB | p50 ms | p95 ms |")
    print("|---:|---:|---:|---:|")
    for d in [300, 512, 812] {
        let scale = 1 / Float(d).squareRoot()
        var storage = [Float16](repeating: 0, count: n * d)
        storage.withUnsafeMutableBufferPointer { b in for i in 0 ..< b.count { b[i] = Float16(uniform() * scale) } }
        let m = VectorMatrix(dimension: d, ids: (0 ..< Int64(n)).map { $0 }, storage: storage)
        let queries = (0 ..< 50).map { _ in VectorCodec.normalized((0 ..< d).map { _ in uniform() }) }
        _ = m.topK(queries[0], k: 50)
        var samples: [Double] = []
        for q in queries {
            let t = DispatchTime.now().uptimeNanoseconds
            _ = m.topK(q, k: 50)
            samples.append(Double(DispatchTime.now().uptimeNanoseconds - t) / 1e6)
        }
        samples.sort()
        print(String(format: "| %d | %.0f | %.2f | %.2f |", d, Double(n * d * 2) / 1e6, samples[25], samples[47]))
    }

    let texts = (0 ..< 200).map { i in
        "Quarterly budget review \(i): please see the attached spreadsheet with the revised forecast and travel expenses for the offsite."
    }
    print("\nEmbedding throughput (200 texts)")
    for strategy in NLTextEmbedder.Strategy.allCases {
        guard let e = NLTextEmbedder(strategy: strategy) else { print("\(strategy.rawValue): unavailable"); continue }
        _ = e.embed([texts[0]])
        let t = DispatchTime.now().uptimeNanoseconds
        _ = e.embed(texts)
        let ms = Double(DispatchTime.now().uptimeNanoseconds - t) / 1e6 / Double(texts.count)
        print(String(format: "%@: dim %d, %.2f ms/text (%@)", strategy.rawValue, e.dimension, ms, e.modelID))
    }
}
