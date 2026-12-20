import Foundation

/// Reverse-mode operations for the Liquid and Qwen decoders. Each closure captures
/// only the inputs needed by its derivative. No weight-sized gradients.
final class MetalDecoder {
    typealias Matrix = MetalMatrix
    typealias Backward = (Matrix) throws -> Matrix
    typealias Op = (Matrix, Backward)
    typealias Factors = DecoderPass.Factors

    private let batch: MetalBatch
    private let epsilon: Float
    private let adapters: Factors
    private(set) var gradients = [String: (Matrix, Matrix)]()

    init(batch: MetalBatch, epsilon: Float, adapters: Factors) {
        self.batch = batch
        self.epsilon = epsilon
        self.adapters = adapters
    }

    private func linear(_ x: Matrix, _ w: Matrix, _ key: String) throws -> Op {
        let y = try batch.product(x, w, transB: true)
        return try projected(x, base: y, key: key, weight: w)
    }

    // The compact path receives the base projection directly from llama.cpp.
    // Only the two LoRA matrices need derivatives at this boundary.
    func projected(_ x: Matrix, base: Matrix, key: String, weight: Matrix? = nil) throws -> Op {
        guard let factor = adapters[key] else {
            guard let weight else { return (base, { $0 }) }
            return (base, { [batch] dy in try batch.product(dy, weight) })
        }
        let a = try batch.math.upload(factor.a, columns: x.cols)
        let b = try batch.math.upload(factor.b, columns: a.rows)
        let low = try batch.product(x, a, transB: true)
        let y = try batch.product(low, b, transB: true, into: base, accumulate: true)
        return (y, { [self] dy in
            let dl = try batch.product(dy, b)
            gradients[key] = (try batch.product(dl, x, transA: true), try batch.product(dy, low, transA: true))
            guard let weight else { return dy }
            let dx = try batch.product(dy, weight)
            return try batch.product(dl, a, into: dx, accumulate: true)
        })
    }

    func norm(_ x: Matrix, _ w: Matrix) throws -> Op {
        guard w.count > 0, x.count.isMultiple(of: w.count) else { throw MetalTrainingError.shape }
        let count = x.count / w.count
        let inverse = try batch.empty(1, count)
        let y = try batch.empty(x.rows, x.cols)
        let p = [UInt32(w.count), epsilon.bitPattern]
        try batch.kernel("rms", [x,w,y,inverse], p, count: count, grouped: true)
        return (y, { [batch] dy in
            let dx = try batch.empty(x.rows, x.cols)
            try batch.kernel("rmsGrad", [x,w,inverse,dy,dx], p, count: count, grouped: true)
            return dx
        })
    }

    private func convolution(_ x: Matrix, _ filter: Matrix, _ size: Int) throws -> Op {
        let h = x.cols / 3
        guard x.cols == h * 3, filter.count == size * h else { throw MetalTrainingError.shape }
        let sum = try batch.empty(x.rows, h)
        let y = try batch.empty(x.rows, h)
        let p = [UInt32(h), UInt32(size), UInt32(x.rows)]
        try batch.kernel("shortConv", [x,filter,sum,y], p, count: y.count)
        return (y, { [batch] dy in
            let dx = try batch.empty(x.rows, x.cols)
            try batch.kernel("shortGrad", [x,filter,sum,dy,dx], p, count: dy.count)
            return dx
        })
    }

    private func attention(_ x: Matrix, heads: Int, kv: Int, geo: AttentionGeometry, gate: Bool, joint: Bool, factors: [Float]?,
                           project: (Matrix, String) throws -> Op, weight: (String) throws -> Matrix) throws -> Op {
        let n = x.rows, d = geo.dimension
        guard geo.usesFactors == (factors != nil),
              factors.map({ $0.count == geo.rotated / 2 && $0.allSatisfy { $0.isFinite && $0 > 0 } }) ?? true
        else { throw MetalTrainingError.shape }
        let angles = CausalAttention.rotaryAngles(rows: n, width: geo.rotated, frequency: geo.frequency, factors: factors)
        let cosines = try batch.math.upload(angles.cosine.isEmpty ? [1] : angles.cosine, columns: 1)
        let sines = try batch.math.upload(angles.sine.isEmpty ? [0] : angles.sine, columns: 1)
        func pack(_ src: Matrix, _ count: Int, rotary: Bool, inverse: Bool = false) throws -> Matrix {
            guard src.count == n * count * d else { throw MetalTrainingError.shape }
            let out = try batch.empty(inverse ? n : n * count, inverse ? count * d : d)
            let p = [UInt32(d), UInt32(count), UInt32(n), rotary ? UInt32(geo.rotated / 2) : 0, inverse ? 1 : 0]
            try batch.kernel("packHeads", [src,out,cosines,sines], p, count: src.count)
            return out
        }

        let (rawQ, backQ) = try project(x, "attn_q")
        let (rawK, backK) = try project(x, "attn_k")
        let (rawV, backV) = try project(x, "attn_v")
        let query: Matrix
        let jointGate: Matrix?
        if joint {
            guard !gate, rawQ.cols == 2 * heads * d else { throw MetalTrainingError.shape }
            query = try batch.empty(n, heads * d)
            let packedGate = try batch.empty(n, heads * d)
            try batch.kernel("splitQuery", [rawQ,query,packedGate], [UInt32(d)], count: query.count)
            jointGate = packedGate
        } else { query = rawQ; jointGate = nil }
        let (qNorm, dqNorm) = try norm(query, weight("attn_q_norm"))
        let (kNorm, dkNorm) = try norm(rawK, weight("attn_k_norm"))
        let q = try pack(qNorm, heads, rotary: true)
        let k = try pack(kNorm, kv, rotary: true)
        let v = try pack(rawV, kv, rotary: false)
        // Each KV head is one batch. Its query heads are consecutive sets
        // of n rows. Transposed products sum their contributions to K and V.
        let scale = Double(1 / sqrtf(Float(d)))
        // Long sequences need not keep a square matrix for every head.
        // Consecutive groups are independent. Recompute just their scores
        // on the reverse pass when a full matrix would exceed 256 MiB.
        let parts = n * n * heads * 4 > 256 * 1_048_576 ? kv : 1
        let groups = kv / parts
        func scores(_ part: Int) throws -> Matrix {
            let prob = try batch.product(q.slice(part, of: parts), k.slice(part, of: parts),
                                         transB: true, batch: groups, scale: scale)
            try batch.kernel("maskSoftmax", [prob], [UInt32(n), UInt32(geo.window)], count: prob.rows, grouped: true)
            return prob
        }
        let cached = try parts == 1 ? scores(0) : nil
        let merged = try batch.empty(q.rows, d)
        for i in 0..<parts {
            _ = try batch.product(cached ?? scores(i), v.slice(i, of: parts), batch: groups, into: merged.slice(i, of: parts))
        }
        let core = try pack(merged, heads, rotary: false, inverse: true)
        let gated = gate ? try project(x, "attn_gate") : nil
        let y: Matrix
        if let jointGate {
            y = try batch.empty(core.rows, core.cols)
            try batch.kernel("gateHead", [core,jointGate,y], [1], count: core.count)
        } else if let (g, _) = gated {
            guard g.count == core.count / d else { throw MetalTrainingError.shape }
            y = try batch.empty(core.rows, core.cols)
            try batch.kernel("gateHead", [core,g,y], [UInt32(d)], count: core.count)
        } else { y = core }
        let (output, backOutput) = try project(y, "attn_output")
        return (output, { [batch] dy in
            let incoming = try backOutput(dy)
            let dc: Matrix
            var extra: Matrix?
            if let jointGate {
                dc = try batch.empty(core.rows, core.cols)
                try batch.kernel("gateHead", [incoming,jointGate,dc], [1], count: core.count)
            } else if let (g, backGate) = gated {
                let dg = try batch.empty(g.rows, g.cols)
                dc = try batch.empty(core.rows, core.cols)
                try batch.kernel("gateGrad", [core,g,incoming,dc,dg], [UInt32(d)], count: g.count, grouped: true)
                extra = try backGate(dg)
            } else { dc = incoming }
            let up = try pack(dc, heads, rotary: false)
            let dv = try batch.empty(v.rows, d), dk = try batch.empty(k.rows, d), dq = try batch.empty(q.rows, d)
            for i in 0..<parts {
                let prob = try cached ?? scores(i)
                let gradient = try up.slice(i, of: parts)
                _ = try batch.product(prob, gradient, transA: true, batch: groups, into: dv.slice(i, of: parts))
                let ds = try batch.product(gradient, v.slice(i, of: parts), transB: true, batch: groups)
                try batch.kernel("softmaxGrad", [prob,ds], [UInt32(n)], count: ds.rows, grouped: true)
                _ = try batch.product(ds, q.slice(i, of: parts), transA: true, batch: groups, scale: scale, into: dk.slice(i, of: parts))
                _ = try batch.product(ds, k.slice(i, of: parts), batch: groups, scale: scale, into: dq.slice(i, of: parts))
            }
            var dx = try backV(pack(dv, kv, rotary: false, inverse: true))
            if let extra { dx = try batch.add(extra, dx) }
            dx = try batch.add(dx, backK(dkNorm(pack(dk, kv, rotary: true, inverse: true))))
            let qGrad = try dqNorm(pack(dq, heads, rotary: true, inverse: true))
            if let jointGate {
                let packed = try batch.empty(n, 2 * heads * d)
                try batch.kernel("joinQueryGrad", [qGrad,core,jointGate,incoming,packed], [UInt32(d)], count: qGrad.count)
                return try batch.add(dx, backQ(packed))
            }
            return try batch.add(dx, backQ(qGrad))
        })
    }

    func layer(_ input: Matrix, layout: DecoderLayout, weights: [String: Matrix], recording: Bool = true) throws -> Op {
        func weight(_ name: String) throws -> Matrix {
            guard let w = weights["blk.\(layout.index).\(name).weight"] else { throw MetalTrainingError.shape }
            return w
        }
        func project(_ x: Matrix, _ name: String) throws -> Op {
            try linear(x, weight(name), "blk.\(layout.index).\(name).weight")
        }
        func post(_ x: Matrix, _ name: String) throws -> Op {
            if layout.sandwich { return try norm(x, weight(name)) }
            return (x, { $0 })
        }
        let (x, backNorm) = try norm(input, weight("attn_norm"))
        let mixer: Op
        switch layout.mixer {
        case .shortConv(let size):
            let (projected, before) = try project(x, "shortconv.in_proj")
            let (mixed, conv) = try convolution(projected, weight("shortconv.conv"), size)
            let (result, after) = try project(mixed, "shortconv.out_proj")
            mixer = (result, { dy in try before(conv(after(dy))) })
        case let .attention(geo, heads, kv, gate, joint):
            mixer = try attention(x, heads: heads, kv: kv, geo: geo, gate: gate, joint: joint,
                                  factors: geo.usesFactors ? weights["rope_freqs.weight"]?.read() : nil,
                                  project: project, weight: weight)
        case let .delta(keys, values, dimension, kernel):
            guard dimension == 128, let decay = weights["blk.\(layout.index).ssm_a"],
                  let bias = weights["blk.\(layout.index).ssm_dt.bias"] else { throw MetalTrainingError.shape }
            let delta = MetalDelta(batch: batch, keys: keys, values: values, kernel: kernel, epsilon: epsilon)
            let (combined, backQKV) = try project(x, "attn_qkv")
            let (gate, undoGate) = try project(x, "attn_gate")
            let (alpha, backAlpha) = try project(x, "ssm_alpha")
            let (beta, backBeta) = try project(x, "ssm_beta")
            let (core, back) = try delta.forward(combined, alpha: alpha, beta: beta, bias: bias, decay: decay,
                                                 filter: weight("ssm_conv1d"), recording: recording)
            let (unit, undoNorm) = try norm(core, weight("ssm_norm"))
            let activated = try batch.empty(unit.rows, unit.cols)
            try batch.kernel("swiglu", [gate,unit,activated], count: unit.count)
            let (result, undoOutput) = try project(activated, "ssm_out")
            mixer = (result, { [batch] dy in
                let incoming = try undoOutput(dy)
                let dg = try batch.empty(unit.rows, unit.cols)
                let du = try batch.empty(unit.rows, unit.cols)
                try batch.kernel("swigluGrad", [gate,unit,incoming,dg,du], count: incoming.count)
                let gradients = try back(undoNorm(du))
                let dx = try batch.add(backQKV(gradients.qkv), undoGate(dg))
                return try batch.add(dx, batch.add(backAlpha(gradients.alpha), backBeta(gradients.beta)))
            })
        }
        let (mixed, backMixer) = mixer
        let (postMix, backPostMix) = try post(mixed, "post_attention_norm")
        let mid = try batch.add(input, postMix)
        let (ffn, backFFN) = try norm(mid, weight(layout.feedNorm))
        let (g, backGate) = try project(ffn, "ffn_gate")
        let (u, backUp) = try project(ffn, "ffn_up")
        let activation = try batch.empty(g.rows, g.cols)
        try batch.kernel("swiglu", [g,u,activation], count: g.count)
        let (down, backDown) = try project(activation, "ffn_down")
        let (postDown, backPostDown) = try post(down, "post_ffw_norm")
        let result = try batch.add(mid, postDown)
        return (result, { [batch] dy in
            let hidden = try backDown(backPostDown(dy))
            let dg = try batch.empty(g.rows, g.cols)
            let du = try batch.empty(g.rows, g.cols)
            try batch.kernel("swigluGrad", [g,u,hidden,dg,du], count: hidden.count)
            let df = try batch.add(backUp(du), backGate(dg))
            let dm = try batch.add(dy, backFFN(df))
            return try batch.add(dm, backNorm(backMixer(backPostMix(dm))))
        })
    }
}
