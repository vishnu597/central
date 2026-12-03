import CentralStore

/// Test embedder: "purchase" ≈ "receipt"/"order"/"shipped"; every other word goes elsewhere.
struct PurchaseEmbedder: TextEmbedder {
    let modelID = "purchase-test-v1"
    let dimension = 4
    var minimumSimilarity: Float { 0.5 }
    func embed(_ texts: [String]) -> [[Float]] {
        texts.map { text in
            var v: [Float] = [0, 0, 0, 0]
            for w in EmbeddingText.contentWords(text) {
                if ["purchase", "receipt", "order", "shipped"].contains(w) { v[0] += 1 } else { v[1 + w.count % 3] += 0.3 }
            }
            return v
        }
    }
}
