import Foundation

/// One layer's reverse pass. Only the selected low-rank pairs receive parameter
/// gradients. The input gradient must also traverse every frozen operation.
final class DecoderPass {
    typealias Factors = [String: LoRAWeights]
    private typealias Mat = LoRAOptimizer
    private typealias Reverse = (inout Factors) throws -> Void
    private final class Node {
        let values: [Float]
        var gradient = [Float]()
        init(_ values: [Float]) { self.values = values }

        func add(_ incoming: [Float]) {
            if gradient.isEmpty { gradient = incoming }
            else {
                for i in gradient.indices { gradient[i] += incoming[i] }
            }
        }
    }

    private let start: Node
    private let end: Node
    private var reverse: [Reverse]
    var output: [Float] { end.values }

    init(_ input: [Float], layout: DecoderLayout, weights: [String: [Float]], epsilon: Float,
         adapters: Factors, recording: Bool) throws {
        let h = layout.hidden
        let rows = input.count / h
        guard rows > 0, input.count == h * rows else { throw LocalEngineError.generation }
        let prefix = "blk.\(layout.index)."
        var steps = [Reverse]()
        func weight(_ name: String, _ ext: String = ".weight") throws -> [Float] {
            guard let tensor = weights[prefix + name + ext] else { throw LocalEngineError.generation }
            return tensor
        }
        func linear(_ x: Node, _ projection: String) throws -> Node {
            try Task.checkCancellation()
            let key = prefix + projection + ".weight"
            let w = try weight(projection)
            let n = x.values.count / rows
            guard n > 0, x.values.count == rows * n, w.count.isMultiple(of: n) else { throw LocalEngineError.generation }
            let m = w.count / n
            var y = Mat.multiply(x.values, w, rows: rows, inner: n, columns: m, transposeRight: true)
            let factor = adapters[key]
            if let factor {
                let rank = factor.a.count / n
                guard rank > 0, factor.a.count == n * rank, factor.b.count == m * rank else {
                    throw StudioAdapter.Failure.incompatible
                }
                let low = Mat.multiply(x.values, factor.a, rows: rows, inner: n, columns: rank, transposeRight: true)
                Mat.multiplyAdd(low, factor.b, into: &y, rows: rows, inner: rank, columns: m, transposeRight: true, beta: 1)
            }
            let out = Node(y)
            if recording {
                steps.append { gradients in
                    let dy = out.gradient
                    var dx = Mat.multiply(dy, w, rows: rows, inner: m, columns: n)
                    if let factor {
                        let rank = factor.a.count / n
                        let low = Mat.multiply(x.values, factor.a, rows: rows, inner: n, columns: rank, transposeRight: true)
                        let dLow = Mat.multiply(dy, factor.b, rows: rows, inner: m, columns: rank)
                        let da = Mat.multiply(dLow, x.values, rows: rank, inner: rows, columns: n, transposeLeft: true)
                        let db = Mat.multiply(dy, low, rows: m, inner: rows, columns: rank, transposeLeft: true)
                        Mat.multiplyAdd(dLow, factor.a, into: &dx, rows: rows, inner: rank, columns: n, beta: 1)
                        gradients[key] = .init(a: da, b: db)
                    }
                    x.add(dx)
                }
            }
            return out
        }

        func normalized(_ x: Node, _ name: String) throws -> Node {
            let norm = try RMSNormalization(x.values, rows: rows, width: h, epsilon: epsilon)
            let w = try weight(name)
            let y = Node(norm.applying(w))
            if recording { steps.append { _ in x.add(norm.backward(y.gradient, weights: w)) } }
            return y
        }

        func residual(_ x: Node, _ f: Node) -> Node {
            var sum = x.values
            for i in sum.indices { sum[i] += f.values[i] }
            let y = Node(sum)
            if recording { steps.append { _ in x.add(y.gradient); f.add(y.gradient) } }
            return y
        }

        func swiglu(_ gate: Node, _ up: Node) -> Node {
            var activated = gate.values
            for i in activated.indices { activated[i] *= up.values[i] / (1 + expf(-gate.values[i])) }
            let y = Node(activated)
            if recording {
                steps.append { _ in
                    var dg = y.gradient
                    var du = dg
                    for i in dg.indices {
                        let g = gate.values[i]
                        let s = 1 / (1 + expf(-g))
                        dg[i] *= up.values[i] * s * (1 + g * (1 - s))
                        du[i] *= g * s
                    }
                    gate.add(dg)
                    up.add(du)
                }
            }
            return y
        }

        func mix(_ x: Node) throws -> Node {
            switch layout.mixer {
            case let .shortConv(kernel):
                let bcx = try linear(x, "shortconv.in_proj")
                let conv = try weight("shortconv.conv")
                var values = [Float](repeating: 0, count: h * rows)
                for k in 0..<min(rows, kernel) {
                    let tap = kernel - 1 - k
                    for t in k..<rows {
                        for i in 0..<h {
                            let j = (t - k) * 3 * h + i
                            values[t * h + i] += conv[i * kernel + tap] * bcx.values[j] * bcx.values[j + 2 * h]
                        }
                    }
                }
                var gated = values
                for i in gated.indices { gated[i] *= bcx.values[(i / h * 3 + 1) * h + i % h] }
                let y = Node(gated)
                if recording {
                    steps.append { _ in
                        var grad = [Float](repeating: 0, count: 3 * h * rows)
                        for t in 0..<rows {
                            for i in 0..<h { grad[(3 * t + 1) * h + i] = y.gradient[t * h + i] * values[t * h + i] }
                        }
                        for k in 0..<min(rows, kernel) {
                            let tap = kernel - 1 - k
                            for t in k..<rows {
                                for i in 0..<h {
                                    let j = (t - k) * 3 * h + i
                                    let d = y.gradient[t * h + i] * bcx.values[(3 * t + 1) * h + i] * conv[i * kernel + tap]
                                    grad[j] += d * bcx.values[j + 2 * h]
                                    grad[j + 2 * h] += d * bcx.values[j]
                                }
                            }
                        }
                        bcx.add(grad)
                    }
                }
                return try linear(y, "shortconv.out_proj")
            case let .attention(geometry, heads, kvHeads, separateGate, jointGate):
                let q = try linear(x, "attn_q")
                let k = try linear(x, "attn_k")
                let v = try linear(x, "attn_v")
                let gate = separateGate ? try linear(x, "attn_gate") : nil
                let attention = try CausalAttention(q: q.values, k: k.values, v: v.values, gate: gate?.values,
                                                    rows: rows, heads: heads, kvHeads: kvHeads, geometry: geometry,
                                                    jointGate: jointGate, qNorm: weight("attn_q_norm"), kNorm: weight("attn_k_norm"),
                                                    epsilon: epsilon, factors: geometry.usesFactors ? weights["rope_freqs.weight"] : nil)
                let y = Node(attention.output)
                if recording {
                    steps.append { _ in
                        let d = try attention.backward(y.gradient)
                        q.add(d.q)
                        k.add(d.k)
                        v.add(d.v)
                        if let dg = d.gate { gate?.add(dg) }
                    }
                }
                return try linear(y, "attn_output")
            case let .delta(keys, values, dimension, kernel):
                let qkv = try linear(x, "attn_qkv")
                let gate = try linear(x, "attn_gate")
                let alpha = try linear(x, "ssm_alpha")
                let beta = try linear(x, "ssm_beta")
                let recurrent = try DeltaNet(qkv: qkv.values, gate: gate.values, alpha: alpha.values, beta: beta.values,
                                             rows: rows, keyHeads: keys, valueHeads: values, dimension: dimension, kernel: kernel,
                                             convolution: weight("ssm_conv1d"), decay: weight("ssm_a", ""),
                                             bias: weight("ssm_dt", ".bias"), norm: weight("ssm_norm"), epsilon: epsilon)
                let y = Node(recurrent.output)
                if recording {
                    steps.append { _ in
                        let d = try recurrent.backward(y.gradient)
                        qkv.add(d.qkv)
                        gate.add(d.gate)
                        alpha.add(d.alpha)
                        beta.add(d.beta)
                    }
                }
                return try linear(y, "ssm_out")
            }
        }

        start = Node(input)
        let mixed = try mix(normalized(start, "attn_norm"))
        let mid = try residual(start, layout.sandwich ? normalized(mixed, "post_attention_norm") : mixed)
        let base = try normalized(mid, layout.feedNorm)
        let hidden = try swiglu(linear(base, "ffn_gate"), linear(base, "ffn_up"))
        let down = try linear(hidden, "ffn_down")
        end = try residual(mid, layout.sandwich ? normalized(down, "post_ffw_norm") : down)
        reverse = steps
    }

    func backward(_ gradient: [Float], into gradients: inout Factors) throws -> [Float] {
        guard !reverse.isEmpty, gradient.count == end.values.count else { throw LocalEngineError.generation }
        end.add(gradient)
        while let operation = reverse.popLast() {
            try Task.checkCancellation()
            try operation(&gradients)
        }
        return start.gradient
    }
}
