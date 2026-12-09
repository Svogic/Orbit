#include <metal_stdlib>
using namespace metal;

struct TileProjectionUniforms {
    float3x3 worldToCamera;
    float3x3 intrinsics;
    float2 imageSize;
    float2 outputSize;
    float vignetteK1;
    float vignetteK2;
    float exposureGain;
    float _pad;
    float3 camOffset;   // camera position minus panorama pivot (world space, metres)
    float sceneDepth;   // assumed distance to non-ground scenery (metres)
    float camHeight;    // assumed height of the pivot above the ground (metres)
    float seamStart;    // where the Soft-Voronoi blend begins (higher = narrower blend, less ghosting)
    float _pad2;
    float _pad3;
};

struct FinalizeUniforms {
    float sharpenStrength;
    float _pad0;
    float _pad1;
    float _pad2;
};

static inline float3 srgbToLinear(float3 c) {
    c = clamp(c, 0.0f, 1.0f);
    float3 low = c / 12.92f;
    float3 high = pow((c + 0.055f) / 1.055f, 2.4f);
    return select(high, low, c <= 0.04045f);
}

static inline float3 linearToSrgb(float3 c) {
    c = max(c, 0.0f);
    float3 low = c * 12.92f;
    float3 high = 1.055f * pow(c, 1.0f / 2.4f) - 0.055f;
    return clamp(select(high, low, c <= 0.0031308f), 0.0f, 1.0f);
}

/// Compresses highlights on luminance and scales RGB together, so bright blue sky and
/// clouds keep their hue instead of drifting to cyan.
static inline float3 softHighlightRolloff(float3 c) {
    c = max(c, 0.0f);
    float L = dot(c, float3(0.2126f, 0.7152f, 0.0722f));
    if (L > 0.88f) {
        float Lc = 0.88f + (L - 0.88f) / (1.0f + (L - 0.88f) * 1.4f);
        c *= (Lc / L);
    }
    float m = max(c.r, max(c.g, c.b));
    return (m > 1.0f) ? (c / m) : c;
}

/// Distance along an output ray to the surface it is assumed to hit. Downward rays hit a
/// ground plane, everything else hits a sphere of the estimated scene depth.
static inline float rayHitDistance(float3 dir, constant TileProjectionUniforms& u) {
    float d = u.sceneDepth;
    if (dir.y < -0.05f) {
        d = min(d, u.camHeight / (-dir.y));
    }
    return d;
}

static inline bool projectEquirectPixelToTileUV(
    uint2 gid,
    constant TileProjectionUniforms& u,
    thread float2& outUV,
    thread float& outZFront
) {
    float uNorm = (float(gid.x) + 0.5f) / u.outputSize.x;
    float vNorm = (float(gid.y) + 0.5f) / u.outputSize.y;

    float lon = (uNorm - 0.5f) * (2.0f * M_PI_F);
    float lat = (0.5f - vNorm) * M_PI_F;

    float cosLat = cos(lat);
    float3 dirWorld = float3(
        cosLat * sin(lon),
        sin(lat),
        -cosLat * cos(lon)
    );

    // Ray from the real camera position (not the pivot) to the assumed surface point.
    float3 hitPoint = dirWorld * rayHitDistance(dirWorld, u);
    float3 dirCam = normalize(u.worldToCamera * (hitPoint - u.camOffset));
    if (dirCam.z >= -0.05f) {
        return false;
    }

    float zFront = -dirCam.z;
    float fx = u.intrinsics[0][0];
    float fy = u.intrinsics[1][1];
    float cx = u.intrinsics[2][0];
    float cy = u.intrinsics[2][1];

    float px = fx * (dirCam.x / zFront) + cx;
    float py = fy * (-dirCam.y / zFront) + cy;
    float2 uv = float2(px / u.imageSize.x, py / u.imageSize.y);

    const float margin = 0.002f;
    if (uv.x <= margin || uv.x >= (1.0f - margin) || uv.y <= margin || uv.y >= (1.0f - margin)) {
        return false;
    }

    outUV = uv;
    outZFront = zFront;
    return true;
}

static inline float computeTileCenterScore(float2 uv, float zFront) {
    float edgeDist = min(min(uv.x, 1.0f - uv.x), min(uv.y, 1.0f - uv.y));
    float t = clamp(edgeDist / 0.35f, 0.0f, 1.0f);
    float smoothEdge = t * t * (3.0f - 2.0f * t);
    float cosTheta = clamp(zFront, 0.0f, 1.0f);
    return smoothEdge * pow(cosTheta, 3.0f);
}

/// Pass 1: Finds the maximum tile center-quality score at every equirectangular pixel.
/// Used by Pass 2 to build a smooth, C1-continuous Soft-Voronoi seam weight (eliminating
/// both hard binary cut artifacts and wide-overlap double-image ghosting).
kernel void updateBestTileScore(
    texture2d<float, access::read_write> bestScoreTex [[texture(0)]],
    constant TileProjectionUniforms& u [[buffer(0)]],
    uint2 gid [[thread_position_in_grid]]
) {
    if (gid.x >= bestScoreTex.get_width() || gid.y >= bestScoreTex.get_height()) {
        return;
    }

    float2 uv;
    float zFront;
    if (!projectEquirectPixelToTileUV(gid, u, uv, zFront)) {
        return;
    }

    float score = computeTileCenterScore(uv, zFront);
    float prevBest = bestScoreTex.read(gid).r;
    if (score > prevBest) {
        bestScoreTex.write(float4(score, 0.0f, 0.0f, 0.0f), gid);
    }
}

/// Pass 2: Projects a single ARKit YCbCr camera frame onto an equirectangular canvas in linear light
/// with gentle lens vignetting compensation and a smooth Soft-Voronoi weight mask.
kernel void projectTileToEquirect(
    texture2d<float, access::sample> yTex [[texture(0)]],
    texture2d<float, access::sample> cbcrTex [[texture(1)]],
    texture2d<float, access::read> bestScoreTex [[texture(2)]],
    texture2d<float, access::write> outPremulColor [[texture(3)]],
    texture2d<float, access::write> outWeight [[texture(4)]],
    constant TileProjectionUniforms& u [[buffer(0)]],
    uint2 gid [[thread_position_in_grid]]
) {
    if (gid.x >= outPremulColor.get_width() || gid.y >= outPremulColor.get_height()) {
        return;
    }

    float2 uv;
    float zFront;
    if (!projectEquirectPixelToTileUV(gid, u, uv, zFront)) {
        outPremulColor.write(float4(0.0f), gid);
        outWeight.write(float4(0.0f), gid);
        return;
    }

    constexpr sampler linearClamp(coord::normalized, address::clamp_to_edge, filter::linear, mip_filter::linear);

    // Pick a mip level from how many source pixels land on one output pixel (kills aliasing).
    float srcPxPerOutPx = u.intrinsics[0][0] / (zFront * zFront) * (2.0f * M_PI_F / u.outputSize.x);
    float lod = max(0.0f, log2(max(srcPxPerOutPx, 1e-3f)) - 0.5f);
    float yVal = yTex.sample(linearClamp, uv, level(lod)).r;
    float2 cbcr = cbcrTex.sample(linearClamp, uv, level(max(0.0f, lod - 1.0f))).rg;
    float4 ycbcr = float4(yVal, cbcr.x, cbcr.y, 1.0f);

    const float4x4 ycbcrToRGB = float4x4(
        float4(+1.0000f, +1.0000f, +1.0000f, +0.0000f),
        float4(+0.0000f, -0.3441f, +1.7720f, +0.0000f),
        float4(+1.4020f, -0.7141f, +0.0000f, +0.0000f),
        float4(-0.7010f, +0.5291f, -0.8860f, +1.0000f)
    );

    float3 srgb = clamp((ycbcrToRGB * ycbcr).rgb, 0.0f, 1.0f);
    float3 linearRGB = srgbToLinear(srgb);

    // Subtle radial lens vignetting compensation in linear light
    float2 principalUV = float2(u.intrinsics[2][0] / u.imageSize.x, u.intrinsics[2][1] / u.imageSize.y);
    float2 delta = (uv - principalUV) * 2.0f;
    float r2 = dot(delta, delta) * 0.5f;
    float vigFalloff = max(0.50f, 1.0f - u.vignetteK1 * r2 - u.vignetteK2 * r2 * r2);
    linearRGB *= (u.exposureGain / vigFalloff);

    // Soft-Voronoi weight: 1.0 inside this tile's territory, smooth C1 cubic feather
    // in a tight seam zone (ratio 0.85..1.0), and 0.0 outside -> no hard cuts AND no ghosting!
    float myScore = computeTileCenterScore(uv, zFront);
    float bestScore = max(bestScoreTex.read(gid).r, 1e-5f);
    float ratio = clamp(myScore / bestScore, 0.0f, 1.0f);
    float softVoronoi = smoothstep(u.seamStart, 1.0f, ratio);
    float weight = softVoronoi * softVoronoi + 1e-4f * myScore;

    outPremulColor.write(float4(linearRGB, 1.0f), gid);
    outWeight.write(float4(weight, 0.0f, 0.0f, 1.0f), gid);
}

/// Computes the bleed-free Laplacian band (curr - blurred) using normalized convolution
/// and accumulates it into the running multi-band pyramid accumulator.
kernel void accumulateLaplacianBand(
    texture2d<float, access::read> currPremul [[texture(0)]],
    texture2d<float, access::read> blurPremul [[texture(1)]],
    texture2d<float, access::read> weightTex [[texture(2)]],
    texture2d<float, access::read_write> accumBand [[texture(3)]],
    uint2 gid [[thread_position_in_grid]]
) {
    if (gid.x >= accumBand.get_width() || gid.y >= accumBand.get_height()) {
        return;
    }

    float4 curr = currPremul.read(gid);
    if (curr.a <= 1e-3f) {
        return;
    }

    float w = weightTex.read(gid).r;
    float effW = w * smoothstep(0.04f, 0.55f, curr.a);
    if (effW <= 1e-6f) {
        return;
    }

    float4 blur = blurPremul.read(gid);
    float3 currRGB = curr.rgb / curr.a;
    float3 lowRGB = (blur.a > 1e-4f) ? (blur.rgb / blur.a) : currRGB;
    float3 laplacian = currRGB - lowRGB;

    float4 prev = accumBand.read(gid);
    accumBand.write(float4(prev.rgb + laplacian * effW, prev.a + effW), gid);
}

/// Accumulates the coarsest low-frequency base band of the pyramid.
kernel void accumulateBaseBand(
    texture2d<float, access::read> currPremul [[texture(0)]],
    texture2d<float, access::read> weightTex [[texture(1)]],
    texture2d<float, access::read_write> accumBand [[texture(2)]],
    uint2 gid [[thread_position_in_grid]]
) {
    if (gid.x >= accumBand.get_width() || gid.y >= accumBand.get_height()) {
        return;
    }

    float4 curr = currPremul.read(gid);
    if (curr.a <= 1e-3f) {
        return;
    }

    float w = weightTex.read(gid).r;
    float effW = w * smoothstep(0.04f, 0.55f, curr.a);
    if (effW <= 1e-6f) {
        return;
    }

    float3 baseRGB = curr.rgb / curr.a;
    float4 prev = accumBand.read(gid);
    accumBand.write(float4(prev.rgb + baseRGB * effW, prev.a + effW), gid);
}

/// 2x bilinear downsample with equirectangular horizontal wraparound.
kernel void downsample2xWrap(
    texture2d<float, access::sample> srcTex [[texture(0)]],
    texture2d<float, access::write> dstTex [[texture(1)]],
    uint2 gid [[thread_position_in_grid]]
) {
    uint dstW = dstTex.get_width();
    uint dstH = dstTex.get_height();
    if (gid.x >= dstW || gid.y >= dstH) {
        return;
    }

    constexpr sampler wrapSampler(
        coord::normalized,
        s_address::repeat,
        t_address::clamp_to_edge,
        filter::linear
    );

    float2 uv = (float2(gid) + 0.5f) / float2(float(dstW), float(dstH));
    float4 val = srcTex.sample(wrapSampler, uv);
    dstTex.write(val, gid);
}

/// Normalizes the coarsest accumulated base band (sumRGB / sumWeight).
kernel void normalizeBaseBand(
    texture2d<float, access::read> accumBase [[texture(0)]],
    texture2d<float, access::write> reconBase [[texture(1)]],
    uint2 gid [[thread_position_in_grid]]
) {
    if (gid.x >= reconBase.get_width() || gid.y >= reconBase.get_height()) {
        return;
    }

    float4 acc = accumBase.read(gid);
    if (acc.a > 1e-5f) {
        reconBase.write(float4(acc.rgb / acc.a, 1.0f), gid);
    } else {
        reconBase.write(float4(0.0f), gid);
    }
}

/// Collapses one level of the Laplacian pyramid:
/// reconFine = normalizedBandFine + bilinearWrapUpsample(reconCoarse)
kernel void collapseLaplacianLevel(
    texture2d<float, access::read> accumFine [[texture(0)]],
    texture2d<float, access::sample> reconCoarse [[texture(1)]],
    texture2d<float, access::write> reconFine [[texture(2)]],
    uint2 gid [[thread_position_in_grid]]
) {
    uint w = reconFine.get_width();
    uint h = reconFine.get_height();
    if (gid.x >= w || gid.y >= h) {
        return;
    }

    constexpr sampler wrapSampler(
        coord::normalized,
        s_address::repeat,
        t_address::clamp_to_edge,
        filter::linear
    );

    float2 uv = (float2(gid) + 0.5f) / float2(float(w), float(h));
    float4 coarse = reconCoarse.sample(wrapSampler, uv);
    float4 fineAcc = accumFine.read(gid);

    if (fineAcc.a > 1e-5f) {
        float3 lap = fineAcc.rgb / fineAcc.a;
        float3 coarseRGB = (coarse.a > 1e-4f) ? (coarse.rgb / coarse.a) : float3(0.0f);
        reconFine.write(float4(coarseRGB + lap, 1.0f), gid);
    } else {
        reconFine.write(float4(0.0f), gid);
    }
}

/// Converts the reconstructed linear-light equirectangular panorama to sRGB RGBA8
/// with optional halo-free detail sharpening (off by default to keep indoor shadows noise-free).
kernel void finalizeEquirectOutput(
    texture2d<float, access::read> reconLinear [[texture(0)]],
    texture2d<float, access::write> outRGBA8 [[texture(1)]],
    constant FinalizeUniforms& fu [[buffer(0)]],
    uint2 gid [[thread_position_in_grid]]
) {
    uint w = outRGBA8.get_width();
    uint h = outRGBA8.get_height();
    if (gid.x >= w || gid.y >= h) {
        return;
    }

    float4 v = reconLinear.read(gid);
    if (v.a <= 0.01f) {
        outRGBA8.write(float4(0.05f, 0.06f, 0.08f, 1.0f), gid);
        return;
    }

    float3 centerSRGB = linearToSrgb(softHighlightRolloff(v.rgb));

    if (fu.sharpenStrength > 0.01f) {
        uint xm = (gid.x == 0) ? (w - 1) : (gid.x - 1);
        uint xp = (gid.x + 1 == w) ? 0 : (gid.x + 1);
        uint ym = (gid.y == 0) ? 0 : (gid.y - 1);
        uint yp = (gid.y + 1 == h) ? (h - 1) : (gid.y + 1);

        float4 vn = reconLinear.read(uint2(gid.x, ym));
        float4 vs = reconLinear.read(uint2(gid.x, yp));
        float4 vw = reconLinear.read(uint2(xm, gid.y));
        float4 ve = reconLinear.read(uint2(xp, gid.y));

        if (vn.a > 0.5f && vs.a > 0.5f && vw.a > 0.5f && ve.a > 0.5f) {
            float3 nS = linearToSrgb(softHighlightRolloff(vn.rgb));
            float3 sS = linearToSrgb(softHighlightRolloff(vs.rgb));
            float3 wS = linearToSrgb(softHighlightRolloff(vw.rgb));
            float3 eS = linearToSrgb(softHighlightRolloff(ve.rgb));

            float3 avgNeighbors = 0.25f * (nS + sS + wS + eS);
            float3 detail = clamp(centerSRGB - avgNeighbors, -0.06f, 0.06f);
            centerSRGB = clamp(centerSRGB + detail * fu.sharpenStrength, 0.0f, 1.0f);
        }
    }

    outRGBA8.write(float4(centerSRGB, 1.0f), gid);
}

/// Clears a float texture to zeros.
kernel void clearTextureFloat(
    texture2d<float, access::write> tex [[texture(0)]],
    uint2 gid [[thread_position_in_grid]]
) {
    if (gid.x >= tex.get_width() || gid.y >= tex.get_height()) {
        return;
    }
    tex.write(float4(0.0f), gid);
}
