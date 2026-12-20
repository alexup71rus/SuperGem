// Compiled by the system Metal runtime so the Studio worker and CLI use the
// same kernels without a separate shader bundle or a Metal toolchain install.
enum TrainingShaders {
    static let source = """
    #include <metal_stdlib>
    using namespace metal;

    // One 256-thread group per row. All threads enter both barriers.
    template<bool maximum>
    inline float reduceRow(float x, threadgroup float *work, uint lane) {
        uint simdLane = lane % 32, warp = lane / 32;
        float a = maximum ? simd_max(x) : simd_sum(x);
        if (simdLane == 0) work[warp] = a;
        threadgroup_barrier(mem_flags::mem_threadgroup);
        float b = simdLane < 8 ? work[simdLane] : (maximum ? -INFINITY : 0.0f);
        float out = maximum ? simd_max(b) : simd_sum(b);
        threadgroup_barrier(mem_flags::mem_threadgroup);
        return out;
    }

    kernel void add(device const float *x, device const float *y, device float *out,
                    uint i [[thread_position_in_grid]]) {
        out[i] = x[i] + y[i];
    }

    kernel void rms(device const float *x, device const float *weight, device float *out,
                    device float *inverse, constant uint *p [[buffer(15)]],
                    uint r [[threadgroup_position_in_grid]], uint lane [[thread_index_in_threadgroup]]) {
        threadgroup float work[8];
        uint width = p[0], base = r*width;
        float s = 0;
        for (uint j=lane; j<width; j+=256) s += x[base+j]*x[base+j];
        float inv = rsqrt(reduceRow<false>(s,work,lane)/float(width) + as_type<float>(p[1]));
        if (lane==0) inverse[r] = inv;
        for (uint j=lane; j<width; j+=256) out[base+j] = x[base+j]*inv*weight[j];
    }

    kernel void rmsGrad(device const float *x, device const float *weight, device const float *inverse,
                        device const float *dy, device float *dx, constant uint *p [[buffer(15)]],
                        uint r [[threadgroup_position_in_grid]], uint lane [[thread_index_in_threadgroup]]) {
        threadgroup float work[8];
        uint width = p[0], base = r*width;
        float inv = inverse[r], s = 0;
        for (uint j=lane; j<width; j+=256) s += (x[base+j]*inv)*(weight[j]*dy[base+j]);
        float avg = reduceRow<false>(s,work,lane)/float(width);
        for (uint j=lane; j<width; j+=256) dx[base+j] = (dy[base+j]*weight[j] - x[base+j]*inv*avg)*inv;
    }

    inline float sigmoidAt(float x) { return 1.0f/(1.0f+exp(-x)); }

    kernel void swiglu(device const float *g, device const float *u, device float *out,
                       uint i [[thread_position_in_grid]]) {
        out[i] = g[i]*sigmoidAt(g[i])*u[i];
    }

    kernel void swigluGrad(device const float *g, device const float *u, device const float *dy,
                           device float *dg, device float *du, uint i [[thread_position_in_grid]]) {
        float s = sigmoidAt(g[i]);
        dg[i] = dy[i]*u[i]*s*(1+g[i]*(1-s));
        du[i] = dy[i]*g[i]*s;
    }

    // Liquid's causal depthwise convolution over the product of B and X.
    kernel void shortConv(device const float *x, device const float *filter, device float *sum,
                          device float *out, constant uint *p [[buffer(15)]], uint i [[thread_position_in_grid]]) {
        uint h=p[0], k=p[1], r=i/h, j=i%h;
        float s = 0;
        for (uint lag=0; lag<min(k,r+1); ++lag) {
            uint a = (r-lag)*3*h+j;
            s += filter[j*k+k-1-lag]*x[a]*x[a+2*h];
        }
        sum[i]=s;
        out[i]=s*x[(3*r+1)*h+j];
    }

    kernel void shortGrad(device const float *x, device const float *filter, device const float *sum,
                          device const float *dy, device float *dx, constant uint *p [[buffer(15)]],
                          uint i [[thread_position_in_grid]]) {
        uint h=p[0], k=p[1], r=i/h, j=i%h, a=3*r*h+j;
        float s=0;
        for (uint lag=0; lag<min(k,p[2]-r); ++lag) {
            s += dy[i+lag*h]*x[a+h+3*lag*h]*filter[j*k+k-1-lag];
        }
        dx[a]=s*x[a+2*h];
        dx[a+h]=dy[i]*sum[i];
        dx[a+2*h]=s*x[a];
    }

    // [token, head, channel] <-> [head, token, channel]. Apply split-half
    // RoPE on the way in, transpose its rotation on the way back.
    kernel void packHeads(device const float *x, device float *out, device const float *cs,
                          device const float *sn, constant uint *p [[buffer(15)]],
                          uint i [[thread_position_in_grid]]) {
        uint d=p[0], heads=p[1], n=p[2], pairs=p[3], j=i%d, t=i/d/heads;
        uint packed=((i/d%heads)*n+t)*d+j;
        uint src=p[4] ? packed:i, dst=p[4] ? i:packed;
        float a=x[src];
        if (j<2*pairs) {
            uint pos=t*pairs+(j%pairs);
            float other=x[j<pairs ? src+pairs : src-pairs];
            a=a*cs[pos]+((j<pairs) != bool(p[4]) ? -other:other)*sn[pos];
        }
        out[dst]=a;
    }

    kernel void maskSoftmax(device float *scores, constant uint *p [[buffer(15)]],
                            uint r [[threadgroup_position_in_grid]], uint lane [[thread_index_in_threadgroup]]) {
        threadgroup float work[8];
        uint n=p[0], end=r%n+1, start=p[1] && p[1]<end ? end-p[1]:0;
        device float *s=scores+r*n;
        float m=-INFINITY;
        for (uint j=start+lane; j<end; j+=256) m=max(m,s[j]);
        m=reduceRow<true>(m,work,lane);
        float total=0;
        for (uint j=lane; j<n; j+=256) {
            float e=(j>=start && j<end) ? exp(s[j]-m) : 0;
            s[j]=e;
            total+=e;
        }
        total=reduceRow<false>(total,work,lane);
        for (uint j=lane; j<n; j+=256) s[j]/=total;
    }

    kernel void softmaxGrad(device const float *prob, device float *grad, constant uint *p [[buffer(15)]],
                            uint r [[threadgroup_position_in_grid]], uint lane [[thread_index_in_threadgroup]]) {
        threadgroup float work[8];
        uint n=p[0], base=r*n;
        float dot=0;
        for (uint j=lane; j<n; j+=256) dot+=prob[base+j]*grad[base+j];
        dot=reduceRow<false>(dot,work,lane);
        for (uint j=lane; j<n; j+=256) grad[base+j]=prob[base+j]*(grad[base+j]-dot);
    }

    kernel void gateHead(device const float *x, device const float *gate, device float *y,
                         constant uint *p [[buffer(15)]], uint i [[thread_position_in_grid]]) {
        y[i]=x[i]*sigmoidAt(gate[i/p[0]]);
    }

    kernel void gateGrad(device const float *x, device const float *gate, device const float *dy,
                         device float *dx, device float *dg, constant uint *p [[buffer(15)]],
                         uint r [[threadgroup_position_in_grid]], uint lane [[thread_index_in_threadgroup]]) {
        threadgroup float work[8];
        float s=sigmoidAt(gate[r]), sum=0;
        for (uint j=lane; j<p[0]; j+=256) {
            uint i=r*p[0]+j;
            dx[i]=s*dy[i];
            sum+=dy[i]*x[i];
        }
        float dot=reduceRow<false>(sum,work,lane);
        if (lane==0) dg[r]=dot*s*(1-s);
    }

    // Write new moments separately so a failed submission never publishes
    // part of a step. Each moment buffer holds two consecutive vectors.
    kernel void adam(device const float *weights, device const float *grad, device const float *past,
                     device float *next, device float *updated, constant uint *p [[buffer(15)]],
                     uint i [[thread_position_in_grid]]) {
        uint n=p[0];
        float rate=as_type<float>(p[1]), bias1=as_type<float>(p[2]), bias2=as_type<float>(p[3]);
        float g=grad[i], m=0.9f*past[i]+0.1f*g, v=0.999f*past[n+i]+0.001f*g*g;
        next[i]=m;
        next[n+i]=v;
        float w=weights[i]-rate*(m/bias1)/(sqrt(v/bias2)+1e-8f);
        updated[i]=isfinite(m) && isfinite(v) ? w : NAN;
    }

    // Exclude the target from the reduction to retain a small loss/gradient
    // when the correct token takes nearly all probability mass.
    kernel void objective(device const float *logits, device const int *labels, device float *loss, device float *grad,
                          constant uint *p [[buffer(15)]], uint r [[threadgroup_position_in_grid]],
                          uint lane [[thread_index_in_threadgroup]]) {
        threadgroup float work[8];
        uint cols=p[0], target=uint(labels[r]);
        device const float *v=logits+r*cols;
        float actual=v[target], m=-INFINITY;
        for (uint j=lane; j<cols; j+=256) m=max(m,v[j]);
        m=reduceRow<true>(m,work,lane);
        float other=0;
        for (uint j=lane; j<cols; j+=256) if (j!=target) other+=exp(v[j]-m);
        other=reduceRow<false>(other,work,lane);
        float t=exp(actual-m), z=t+other;
        if (lane==0) {
            if (t>0.5f) {
                float x=other/t, y=1+x;
                loss[r]=y==1 ? x : log(y)*(x/(y-1));
            } else loss[r]=(m-actual)+log(z);
        }
        if (p[1]) for (uint j=lane; j<cols; j+=256) {
            uint width=p[1], index=((j/width)*p[2]+r)*width+j%width;
            grad[index]=(j==target ? -other : exp(v[j]-m))/(z*float(p[3]));
        }
    }

    kernel void sumParts(device const float *parts, device float *out, constant uint *p [[buffer(15)]],
                         uint i [[thread_position_in_grid]]) {
        float s=0;
        for (uint a=0; a<p[1]; ++a) s+=parts[a*p[0]+i];
        out[i]=s;
    }
    """
}
