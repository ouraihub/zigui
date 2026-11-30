// The ABI is instance.zig; the coverage and pixel bounds mirror raster.zig.
struct Instance {
    float4 rect;
    float4 color;
    float4 border_color;
    float4 radii;
    float4 clip_rect;
    float4 uv;
    float4 extra;
    float border_width;
    uint kind;
    float clip_radius;
    float pad;
};

StructuredBuffer<Instance> instances : register(t0);
Texture2D<float> atlas : register(t1);
Texture2D<float4> image_pixels : register(t2);
cbuffer Frame : register(b0) {
    float2 target_size;
    uint first_instance;
    uint frame_padding;
};

struct Varying {
    float4 position : SV_Position;
    nointerpolation uint index : INSTANCE_INDEX;
};

Varying vertex(uint vertex_id : SV_VertexID, uint instance_id : SV_InstanceID) {
    instance_id += first_instance;
    Instance i = instances[instance_id];
    // Admit whole pixels in the same range as raster.drawOne; coverage uses the original
    // floating-point rectangle and clip. Quantizing the quad to these pixel bounds also
    // keeps D3D's triangle coverage from dropping AA pixels along fractional edges.
    float2 lo = max(0.0, floor(max(i.rect.xy, i.clip_rect.xy)));
    float2 hi = min(target_size, ceil(min(i.rect.xy + i.rect.zw, i.clip_rect.zw)));
    lo = min(lo, target_size);
    hi = max(lo, hi);
    float2 corner = float2(vertex_id & 1, vertex_id >> 1);
    float2 p = lerp(lo, hi, corner);
    Varying o;
    // TL, TR, BL, BR is clockwise in the D3D viewport's y-down coordinates.
    o.position = float4(p / target_size * float2(2.0, -2.0) + float2(-1.0, 1.0), 0, 1);
    o.index = instance_id;
    return o;
}

float roundRectDistance(float4 rect, float4 radii, float2 p) {
    float2 half_size = rect.zw / 2;
    float2 centered = p - (rect.xy + half_size);
    bool below = centered.y > 0;
    float corner = centered.x > 0 ? (below ? radii.z : radii.y) : (below ? radii.w : radii.x);
    float radius = min(corner, min(half_size.x, half_size.y));
    float2 q = abs(centered) - half_size + radius;
    return min(max(q.x, q.y), 0.0) + length(max(q, 0.0)) - radius;
}

float clipCoverage(Instance i, float2 p) {
    float4 r = float4(i.clip_rect.xy, i.clip_rect.zw - i.clip_rect.xy);
    return saturate(0.5 - roundRectDistance(r, i.clip_radius.xxxx, p));
}

float4 quad(Instance i, float2 p) {
    float outer = saturate(0.5 - roundRectDistance(i.rect, i.radii, p));
    if (outer <= 0) return 0;
    float bw = i.border_width;
    if (bw <= 0) return i.color * outer;
    float4 inset = float4(i.rect.xy + bw, max(0.0, i.rect.zw - 2 * bw));
    float4 radii = max(0.0, i.radii - bw);
    float inner = all(inset.zw > 0) ? saturate(0.5 - roundRectDistance(inset, radii, p)) : 0;
    return i.color * inner + i.border_color * (outer - inner);
}

float glyphCoverage(Instance i, float2 p) {
    float2 d = floor(p) - i.rect.xy;
    if (any(d < 0) || any(d >= i.uv.zw)) return 0;
    return atlas.Load(int3(int2(i.uv.xy + d), 0));
}

float3 subpixelCoverage(Instance i, float2 p) {
    float2 d = floor(p) - i.rect.xy;
    if (any(d < 0) || any(d >= i.uv.zw)) return 0;
    int3 t = int3(int2(i.uv.xy + d * float2(3, 1)), 0);
    return float3(atlas.Load(t), atlas.Load(t + int3(1, 0, 0)), atlas.Load(t + int3(2, 0, 0)));
}

float segmentCoverage(Instance i, float2 p) {
    float2 a = i.uv.xy;
    float2 d = i.uv.zw - a;
    float len2 = dot(d, d);
    float t = len2 > 0 ? saturate(dot(p - a, d) / len2) : 0;
    float dist = length(a + d * t - p) - i.extra.x / 2;
    float cov = saturate(0.5 - dist);
    float dash = i.extra.y;
    if (dash <= 0 || cov <= 0) return cov;
    float period = dash + i.extra.z;
    float along = t * sqrt(len2) + i.extra.w;
    float local = along - floor(along / period) * period;
    return cov * saturate(min(local, dash - local) + 0.5);
}

float cross2(float2 a, float2 b) {
    return a.x * b.y - a.y * b.x;
}

float triangleCoverage(Instance i, float2 p) {
    float2 v[3] = { i.uv.xy, i.uv.zw, i.extra.xy };
    uint mask = (uint)i.extra.z;
    float area = cross2(v[1] - v[0], v[2] - v[0]);
    if (area == 0) return 0;
    float orientation = area > 0 ? 1.0 : -1.0;
    float cov = 1;
    [unroll] for (uint e = 0; e < 3; ++e) {
        float2 edge = v[(e + 1) % 3] - v[e];
        float len = length(edge);
        if (len == 0) return 0;
        float d = orientation * cross2(edge, p - v[e]) / len;
        bool smooth_edge = (mask & (1u << e)) != 0;
        cov = min(cov, smooth_edge ? saturate(d + 0.5) : (d >= 0 ? 1.0 : 0.0));
    }
    return cov;
}

float erfApprox(float x) {
    float s = x < 0 ? -1.0 : 1.0;
    float a = abs(x);
    float t = 1 + (0.278393 + (0.230389 + 0.078108 * (a * a)) * a) * a;
    t *= t;
    return s - s / (t * t);
}

float shadowX(float x, float y, float sigma, float corner, float hw, float hh) {
    float delta = min(hh - corner - abs(y), 0.0);
    float curved = hw - corner + sqrt(max(0.0, corner * corner - delta * delta));
    float k = sqrt(0.5) / sigma;
    return 0.5 * (erfApprox((x + curved) * k) - erfApprox((x - curved) * k));
}

float shadowCoverage(Instance i, float2 p) {
    float sigma = max(0.25, i.extra.x);
    float hw = i.uv.z / 2;
    float hh = i.uv.w / 2;
    float corner = min(i.radii.x, min(hw, hh));
    float px = p.x - (i.uv.x + hw);
    float py = p.y - (i.uv.y + hh);
    float low = py - hh;
    float high = py + hh;
    float start = clamp(-3 * sigma, low, high);
    float end = clamp(3 * sigma, low, high);
    float step_y = (end - start) / 4;
    float y = start + step_y / 2;
    float value = 0;
    [unroll] for (uint j = 0; j < 4; ++j) {
        float gaussian = exp(-(y * y) / (2 * sigma * sigma)) / (sqrt(6.283185307179586) * sigma);
        value += shadowX(px, py - y, sigma, corner, hw, hh) * gaussian * step_y;
        y += step_y;
    }
    return saturate(value);
}

float4 pixel(Varying input) : SV_Target {
    Instance i = instances[input.index];
    float2 p = input.position.xy;
    float clip_cov = clipCoverage(i, p);
    if (clip_cov <= 0) return 0;
    float4 src = 0;
    switch (i.kind) {
        case 0: src = quad(i, p); break;
        case 1: src = i.color * glyphCoverage(i, p); break;
        case 2: src = i.color * shadowCoverage(i, p); break;
        case 3: src = i.color * segmentCoverage(i, p); break;
        case 4: src = i.color * triangleCoverage(i, p); break;
        case 5: {
            float2 uv = (p - i.rect.xy) / i.rect.zw;
            if (all(uv >= 0) && all(uv < 1)) {
                uint w, h;
                image_pixels.GetDimensions(w, h);
                float2 size = float2(w, h);
                src = image_pixels.Load(int3(int2(min(uv * size, size - 1)), 0));
            }
            break;
        }
        case 6: {
            float3 rgb = subpixelCoverage(i, p);
            src = i.color * ((rgb.r + rgb.g + rgb.b) / 3);
            break;
        }
    }
    return src.a > 0 ? src * clip_cov : 0;
}

struct SubpixelOutput {
    float4 ink : SV_Target0;
    float4 coverage : SV_Target1;
};

SubpixelOutput pixelSubpixel(Varying input) {
    Instance i = instances[input.index];
    float2 p = input.position.xy;
    float3 coverage = subpixelCoverage(i, p) * clipCoverage(i, p);
    SubpixelOutput result;
    result.ink = float4(i.color.rgb * coverage, 0);
    result.coverage = float4(i.color.a * coverage, 0);
    return result;
}
