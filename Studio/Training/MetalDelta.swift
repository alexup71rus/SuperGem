import Foundation

/// A recurrent row is 128 floats. Each SIMD group owns a row during
/// prediction and a column during the parameter-gradient calculation.
struct MetalDelta {
    typealias Matrix = MetalMatrix
    typealias Gradients = (qkv: Matrix, alpha: Matrix, beta: Matrix)
    static let stride = 16
    let batch: MetalBatch
    let keys: Int
    let values: Int
    let kernel: Int
    let epsilon: Float

    func forward(_ x: Matrix, alpha: Matrix, beta: Matrix, bias: Matrix, decay: Matrix,
                 filter: Matrix, recording: Bool) throws -> (Matrix, (Matrix) throws -> Gradients) {
        let n = x.rows, width = values * 128
        let channels = (2 * keys + values) * 128
        guard keys > 0, values > 0, values.isMultiple(of: keys), x.cols == channels,
              alpha.count == n * values, beta.count == alpha.count,
              bias.count == values, decay.count == values, filter.count == kernel * channels,
              n.isMultiple(of: Self.stride) else { throw MetalTrainingError.shape }
        let p = [UInt32(n), UInt32(keys), UInt32(values), UInt32(kernel), epsilon.bitPattern, recording ? 1 : 0]
        let inputs = try batch.empty(n, channels)
        let slope = try batch.empty(n, channels)
        let inverse = try batch.empty(n, 2 * keys)
        let coeff = try batch.empty(n, values * 2)
        try batch.kernel("deltaInputs", [x,filter,inputs,slope,inverse], p, count: x.count / 128, grouped: true)
        try batch.kernel("deltaCoefficients", [alpha,beta,bias,decay,coeff], p, count: alpha.count)
        let core = try batch.empty(n, width)
        let residual = try recording ? batch.empty(n, width) : batch.empty(1, 1)
        // Metal validates at least one float4 even when writes are disabled.
        let states = try recording ? batch.empty(n / Self.stride, width * 128) : batch.empty(1, 4)
        try batch.kernel("deltaRows", [inputs,coeff,core,residual,states], p, count: width * 32)
        return (core, { dy in
            guard recording, dy.count == n * width else { throw MetalTrainingError.shape }
            let dv = try batch.empty(n, width)
            try batch.kernel("deltaValueGrad", [inputs,coeff,dy,dv], p, count: width * 32)
            let dq = try batch.empty(n, width), dk = try batch.empty(n, width)
            let dr = try batch.empty(n, width)
            try batch.kernel("deltaColumns", [inputs,coeff,dy,dv,residual,states,dq,dk,dr], p, count: width * 32)
            let da = try batch.empty(n, values), db = try batch.empty(n, values)
            try batch.kernel("deltaScalarGrad", [dr,residual,dv,coeff,alpha,bias,decay,da,db], p,
                             count: n * values, grouped: true)
            let ds = try batch.empty(n, channels)
            try batch.kernel("deltaL2Grad", [dq,dk,dv,inputs,slope,inverse,ds], p,
                             count: ds.count / 128, grouped: true)
            let dx = try batch.empty(n, channels)
            try batch.kernel("deltaFilterGrad", [ds,filter,dx], p, count: dx.count)
            return (dx, da, db)
        })
    }
}

extension TrainingShaders {
    static let delta = """
    kernel void splitQuery(device const float *x, device float *q, device float *gate, constant uint *p [[buffer(15)]],
                           uint i [[thread_position_in_grid]]) {
        uint j = (i/p[0])*2*p[0]+i%p[0];
        q[i]=x[j];
        gate[i]=x[j+p[0]];
    }
    kernel void joinQueryGrad(device const float *dq, device const float *core, device const float *g,
                              device const float *dy, device float *dx, constant uint *p [[buffer(15)]],
                              uint i [[thread_position_in_grid]]) {
        uint j=(i/p[0])*2*p[0]+i%p[0];
        float s=sigmoidAt(g[i]);
        dx[j]=dq[i];
        dx[j+p[0]]=dy[i]*core[i]*s*(1-s);
    }

    constant uint deltaChunk = \(MetalDelta.stride);
    constant float queryScale = 0.08838834764831844f; // 1 / sqrt(128)
    kernel void deltaInputs(device const float *x, device const float *weights, device float *out,
                            device float *slope, device float *inverse, constant uint *p [[buffer(15)]],
                            uint r [[threadgroup_position_in_grid]], uint j [[thread_index_in_threadgroup]]) {
        threadgroup float work[8];
        uint groups=2*p[1]+p[2], t=r/groups, h=r%groups, i=r*128+j, k=p[3];
        float a=0;
        if (j<128) {
            for (uint lag=0; lag<min(k,t+1); ++lag)
                a+=x[i-lag*groups*128]*weights[(h*128+j)*k+k-1-lag];
        }
        float s=sigmoidAt(a), v=a*s;
        if (h<2*p[1]) {
            float inv=rsqrt(reduceRow<false>(v*v,work,j)+as_type<float>(p[4]));
            if (j==0) inverse[t*2*p[1]+h]=inv;
            v*=inv;
        }
        if (j<128) {
            out[i]=v;
            slope[i]=s*(1+a*(1-s));
        }
    }

    kernel void deltaCoefficients(device const float *alpha, device const float *beta, device const float *bias,
                                  device const float *decay, device float2 *coeff, constant uint *p [[buffer(15)]],
                                  uint i [[thread_position_in_grid]]) {
        uint h=i%p[2];
        float a=alpha[i]+bias[h], x=exp(-abs(a)), y=1+x;
        float softplus=max(0.0f,a)+(y==1 ? x : log(y)*(x/(y-1)));
        coeff[i]=float2(exp(decay[h]*softplus),sigmoidAt(beta[i]));
    }

    // One state row per output channel. Store every 16th state exactly.
    // The full per-token tape would use 2 GiB per 1024 tokens per block.
    kernel void deltaRows(device const float *x, device const float2 *coeff, device float *out,
                          device float *residual, device float4 *states, constant uint *p [[buffer(15)]],
                          uint i [[thread_position_in_grid]]) {
        uint j=i%32, c=i/32, h=c/128, kh=h%p[1], width=p[2]*128;
        uint keyWidth=p[1]*128, channels=keyWidth*2+width;
        float4 state=0;
        device const float4 *vec=(device const float4 *)x;
        for (uint t=0; t<p[0]; ++t) {
            if (p[5] && t%deltaChunk==0) states[((t/deltaChunk)*width+c)*32+j]=state;
            uint off=(t*channels+kh*128)/4+j;
            float4 q=vec[off], k=vec[off+keyWidth/4];
            float2 z=coeff[t*p[2]+h];
            float e=x[t*channels+2*keyWidth+c]-z.x*simd_sum(dot(state,k));
            state=state*z.x+(z.y*e)*k;
            float y=simd_sum(dot(state,q))*queryScale;
            if (j==0) {
                out[t*width+c]=y;
                if (p[5]) residual[t*width+c]=e;
            }
        }
    }

    // The value gradient depends only on the adjoint, Q, K and the gates.
    // This first reverse scan avoids storing a second matrix tape.
    kernel void deltaValueGrad(device const float4 *x, device const float2 *coeff, device const float *dy,
                               device float *dv, constant uint *p [[buffer(15)]], uint i [[thread_position_in_grid]]) {
        uint j=i%32,c=i/32,h=c/128,kh=h%p[1],width=p[2]*128;
        float4 g=0;
        for (uint rev=p[0];rev>0;--rev) {
            uint t=rev-1,off=(t*(2*p[1]+p[2])+kh)*32+j;
            float4 q=x[off],k=x[off+p[1]*32];
            float2 z=coeff[t*p[2]+h];
            g+=dy[t*width+c]*queryScale*q;
            float v=simd_sum(dot(g,k))*z.y;
            g=(g-v*k)*z.x;
            if (j==0) dv[t*width+c]=v;
        }
    }

    // Scan the same adjoint by column. Reconstruct only a short window
    // of forward states in registers. Never invert the decay or a gate.
    kernel void deltaColumns(device const float *x, device const float2 *coeff, device const float4 *dy,
                             device const float4 *dv, device const float4 *residual, device const float *states,
                             device float *dq, device float *dk, device float *dr, constant uint *p [[buffer(15)]],
                             uint i [[thread_position_in_grid]]) {
        uint j=i%32, key=i/32,h=key/128,kh=h%p[1],width=p[2]*128;
        uint channels=(2*p[1]+p[2])*128, keyWidth=p[1]*128, column=key%128, qcol=kh*128+column;
        float4 g=0;
        for (uint end=p[0];end>0;end-=deltaChunk) {
            uint start=end-deltaChunk;
            uint pos=((start/deltaChunk)*width+h*128+j*4)*128+column;
            float4 s[deltaChunk+1];
            s[0]=float4(states[pos],states[pos+128],states[pos+256],states[pos+384]);
            #pragma unroll
            for (uint u=0;u<deltaChunk;++u) {
                uint t=start+u,id=(t*p[2]+h)*32+j;
                float2 z=coeff[t*p[2]+h];
                float k=x[t*channels+keyWidth+qcol];
                s[u+1]=z.x*s[u]+(z.y*residual[id])*k;
            }
            #pragma unroll
            for (uint rev=deltaChunk;rev>0;--rev) {
                uint t=start+rev-1,id=(t*p[2]+h)*32+j;
                float q=x[t*channels+qcol],k=x[t*channels+keyWidth+qcol];
                float2 z=coeff[t*p[2]+h];
                float4 v=dv[id],d=dy[id];
                g+=d*queryScale*q;
                float query=simd_sum(dot(s[rev],d))*queryScale;
                float keyGrad=simd_sum(z.y*dot(g,residual[id])-z.x*dot(s[rev-1],v));
                g-=v*k;
                float retention=simd_sum(dot(g,s[rev-1]));
                g*=z.x;
                if (j==0) {
                    dq[t*width+key]=query;
                    dk[t*width+key]=keyGrad;
                    dr[t*width+key]=retention;
                }
            }
        }
    }
    kernel void deltaScalarGrad(device const float *dr, device const float *residual, device const float *dv,
                                device const float2 *coeff, device const float *alpha, device const float *bias,
                                device const float *decay, device float *da, device float *db,
                                constant uint *p [[buffer(15)]], uint r [[threadgroup_position_in_grid]],
                                uint j [[thread_index_in_threadgroup]]) {
        threadgroup float work[8];
        uint i=r*128+j, h=r%p[2];
        float d=reduceRow<false>(j<128 ? dr[i] : 0,work,j);
        float b=reduceRow<false>(j<128 ? dv[i]*residual[i] : 0,work,j);
        if (j==0) {
            da[r]=d*coeff[r].x*decay[h]*sigmoidAt(alpha[r]+bias[h]);
            db[r]=b*(1-coeff[r].y);
        }
    }
    kernel void deltaL2Grad(device const float *dq, device const float *dk, device const float *dv,
                            device const float *x, device const float *slope, device const float *inv,
                            device float *ds, constant uint *p [[buffer(15)]],
                            uint r [[threadgroup_position_in_grid]], uint j [[thread_index_in_threadgroup]]) {
        threadgroup float work[8];
        uint groups=2*p[1]+p[2], t=r/groups, h=r%groups, i=r*128+j;
        if (h<2*p[1]) {
            float grad=0;
            if (j<128) for (uint k=h%p[1];k<p[2];k+=p[1]) {
                uint slot=(t*p[2]+k)*128+j;
                grad+=(h<p[1] ? dq[slot] : dk[slot]);
            }
            float a=j<128 ? x[i] : 0;
            float dotSum=reduceRow<false>(grad*a,work,j);
            if (j<128) ds[i]=inv[t*2*p[1]+h]*(grad-a*dotSum)*slope[i];
        } else if (j<128) {
            ds[i]=dv[(t*p[2]+h-2*p[1])*128+j]*slope[i];
        }
    }
    kernel void deltaFilterGrad(device const float *ds, device const float *weights, device float *dx,
                                constant uint *p [[buffer(15)]], uint i [[thread_position_in_grid]]) {
        uint channels=(2*p[1]+p[2])*128, h=i%channels, t=i/channels,k=p[3];
        float v=0;
        for (uint lag=0; lag<min(k,p[0]-t); ++lag) v+=ds[i+lag*channels]*weights[h*k+k-1-lag];
        dx[i]=v;
    }
    """
}
