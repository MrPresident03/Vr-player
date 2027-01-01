// PSVR2 Player — 180°/360° video playback on PlayStation VR2 under macOS.
//
// Video is output to the headset display (4000x2040, side-by-side), head
// orientation is read from the headset's SLAM stream over USB (see cpsvr2.c),
// lens distortion is corrected using the calibration of the specific headset unit.
//
// Keys: Space — pause, R — recenter, F — projection, G — stereo layout,
// V — vertical flip, arrows — seek / volume, 9/0 — brightness,
// +/- — fisheye FOV or flat screen size, Q — quit.
// While a web page is up (webview.swift) keys and mouse belong to the page.

import AppKit
import AVFoundation
import Carbon.HIToolbox
import CoreAudio
import Metal
import MetalKit
import VideoToolbox
import simd
import UniformTypeIdentifiers

// MARK: - Metal shader

let shaderSource = #"""
#include <metal_stdlib>
using namespace metal;

struct VSOut {
    float4 pos [[position]];
    float2 uv;
};

vertex VSOut vs_main(uint vid [[vertex_id]]) {
    float2 p[3] = { float2(-1.0, -1.0), float2(3.0, -1.0), float2(-1.0, 3.0) };
    VSOut o;
    o.pos = float4(p[vid], 0.0, 1.0);
    // uv: (0,0) — top-left of the screen, y goes down
    o.uv = float2(p[vid].x * 0.5 + 0.5, 1.0 - (p[vid].y * 0.5 + 0.5));
    return o;
}

struct Uniforms {
    float4x4 rot;
    float4x4 panelInv; // world -> panel space (gaze anchor at the moment it was shown)
    float4 calibL;   // k1,k2,k3,k4 of the left eye
    float4 calibR;
    float4 p0;       // mode, stereo, fisheyeFovRad, flipV
    float4 p1;       // gyro in world axes (xyz) + scanout duration (w), seconds
    float4 p2;       // x: chromatic, y: the panel, 0 away … 1 there, zw: cursor (panel texture uv)
    float4 p3;       // panel in tan space: center (xy), half-sizes (zw)
    float4 p4;       // x: has video, y: 1 full-range YUV + 2 for 10 bits, z: BT.2020, w: BGRA frame
    float4 p5;       // x: passthrough on, y: camera FOV (rad), z: brightness, w: camera mode
    float4 p6;       // x: camera convergence, y: 3D depth, + farther (sine of the angle each eye's video is turned by; on the flat screen a part of its width), z: mipmapped sphere video, w: cubic luma
    float4 p7;       // flat screen: half-sizes in tan units (xy), eye disparity (z), background brightness (w)
    float4 p8;       // subtitles: x on, y center (tan up), zw half-sizes in tan units
    float4 p9;       // web page: x cursor on, yz its place on the flat screen (uv); w the Mac's screens: 0 no,
                     // 1 flat … 2 bent all around the head (p7.xy are half-sizes along the bend)
    float4 p10;      // where the flat screen stands: cos/sin of its yaw (left +), cos/sin of its pitch (up +)
    float4 p11;      // surroundings: x part of the panorama straight ahead (u), y light from the screen,
                     // z a picture for each eye, w their brightness behind a 180° video
    float4 p12;      // clock: x 0 off, 1 in the scene, 2 fixed to the view; yz center, w half width (tan units)
    float4 p13;      // zoom of a 180°/360° video: where the eye stands (xyz) in the sphere it is on, radius 1
    float4 p14;      // where the head has moved to (xyz, metres), w: 1 / how far away what stands around is
    float4 p15;      // x: 1 / the flat screen's distance (metres), y: the floor of the place below the eyes (metres),
                     // z: how much the video is sharpened (0…1), w: its colours go through the table (HDR)
    float4 p16;      // where the head has moved to, as seen from the panel (xyz, in units of its distance)
};

constant float FX = 0.3585564;
constant float FY = 0.3762281;
constant float PI = 3.14159265358979;

// Stereo layout: uv inside one eye's picture -> uv in the whole frame
static float2 layout_uv(float2 uv, int stereo, int eye) {
    if (stereo == 1) {
        uv.x = uv.x * 0.5 + (eye == 1 ? 0.5 : 0.0);
    } else if (stereo == 2) {
        uv.y = uv.y * 0.5 + (eye == 1 ? 0.5 : 0.0);
    }
    return uv;
}

// rim: 1 inside the picture, 0 outside, in between over the last degree
static float2 project_dir(float3 w, int mode, int stereo, int eye, float fovRad, thread float &rim) {
    float u, v;
    rim = 1.0;
    if (mode == 2) {
        // equidistant fisheye, forward axis -Z
        float cosT = clamp(-w.z, -1.0, 1.0);
        float theta = acos(cosT);
        rim = saturate((fovRad * 0.5 - theta) / 0.02);
        if (rim <= 0.0) { return float2(0.0); }
        float2 xy = w.xy;
        float len = length(xy);
        float2 d = len > 1e-6 ? xy / len : float2(0.0);
        float r = theta / fovRad;   // 0..0.5 at the edge
        u = 0.5 + r * d.x;
        v = 0.5 - r * d.y;
    } else {
        float lon = atan2(w.x, -w.z);
        float lat = asin(clamp(w.y, -1.0, 1.0));
        if (mode == 1) {
            // half-equirect 180°
            rim = saturate(-w.z / 0.02);
            if (rim <= 0.0) { return float2(0.0); }
            u = lon / PI + 0.5;
        } else {
            u = lon / (2.0 * PI) + 0.5;
        }
        v = 0.5 - lat / PI;
    }
    return layout_uv(float2(u, v), stereo, eye);
}

// World direction -> as seen from the flat screen's own straight ahead
static float3 to_screen(float3 w, float4 q) {
    float3 v = float3(q.x * w.x - q.y * w.z, w.y, q.y * w.x + q.x * w.z);
    return float3(v.x, q.z * v.y + q.w * v.z, -q.w * v.y + q.z * v.z);
}

// Where a ray from there meets the plane one unit ahead
static float2 on_plane(float3 w, float3 from) {
    return from.xy + w.xy * ((1.0 + from.z) / -w.z);
}

// Flat screen (mode 3): a rectangle across the forward axis, p.xy are its
// half-sizes in tan units. p.z is the per-eye disparity that puts it at a
// finite distance (like the UI panel), otherwise the parallax of 3D movies
// would diverge. from: where the head has moved to, in units of the screen's
// distance. Returns the uv inside one eye's picture
static float2 flat_uv(float3 w, int eye, float4 p, float3 from, thread bool &valid) {
    valid = false;
    if (w.z > -1e-3) {
        return float2(0.0);
    }
    float2 at = on_plane(w, from);
    float sx = at.x + (eye == 0 ? -p.z : p.z);
    float sy = at.y;
    float2 uv = float2(sx / (2.0 * p.x) + 0.5, 0.5 - sy / (2.0 * p.y));
    valid = all(uv >= 0.0) && all(uv <= 1.0);
    return uv;
}

// YouTube's 360° picture (mode 4), an equi-angular cube: left | front | right
// over down | back | up, the lower row turned on its side, each face spreading
// its 90° evenly and separated from its neighbours by 2 pixels at the frame's
// edges. With two eyes they stand side by side, each turned 90° to the left.
// Checked against ffmpeg's v360 filter
static float2 cube_uv(float3 w, int stereo, int eye, float2 texSize) {
    float3 v = float3(w.x, -w.y, -w.z); // right, down, forward
    float3 a = fabs(v);
    float2 f, cell;
    if (a.z >= a.x && a.z >= a.y) {
        f = v.z > 0.0 ? v.xy / v.z : float2(v.y, v.x) / v.z;
        cell = v.z > 0.0 ? float2(1.0, 0.0) : float2(1.0, 1.0);
    } else if (a.x >= a.y) {
        f = float2(-v.z, v.x > 0.0 ? v.y : -v.y) / v.x;
        cell = float2(v.x > 0.0 ? 2.0 : 0.0, 0.0);
    } else {
        f = float2(-v.z, v.y > 0.0 ? -v.x : v.x) / v.y;
        cell = float2(v.y > 0.0 ? 0.0 : 2.0, 1.0);
    }
    float2 q = atan(f) * (2.0 / PI) + 0.5;
    float2 pad = 2.0 / (stereo == 1 ? float2(texSize.y, texSize.x * 0.5) : texSize);
    float2 uv = float2((q.x + cell.x) * (1.0 - 2.0 * pad.x) / 3.0 + pad.x,
                       q.y * (0.5 - 2.0 * pad.y) + pad.y + 0.5 * cell.y);
    return stereo == 1 ? float2(0.5 * uv.y + (eye == 1 ? 0.5 : 0.0), 1.0 - uv.x) : uv;
}

// Frames come in native YUV 4:2:0 (a third of the memory of BGRA: critical
// for 8K) and are converted to RGB here. kind: 1 full range, + 2 for 10 bits.
// Those stand in the upper bits of 16, where colourless is not at 128/255: with
// the numbers for 8 bits, greys were a little green, and in HDR visibly so
static float3 yuv_to_rgb(float y, float2 cbcr, float kind, bool bt2020) {
    bool ten = kind > 1.5;
    bool fullRange = kind - (ten ? 2.0 : 0.0) > 0.5;
    float one = ten ? 4.0 : 1.0;
    float top = ten ? 65535.0 / 64.0 : 255.0;
    y *= top;
    cbcr = cbcr * top - 128.0 * one;
    if (!fullRange) {
        y = (y - 16.0 * one) / (219.0 * one);
        cbcr /= 224.0 * one;
    } else {
        float most = ten ? 1023.0 : 255.0;
        y /= most;
        cbcr /= most;
    }
    float3 rgb;
    if (bt2020) {
        rgb = float3(y + 1.4746 * cbcr.y,
                     y - 0.16455 * cbcr.x - 0.57135 * cbcr.y,
                     y + 1.8814 * cbcr.x);
    } else { // BT.709
        rgb = float3(y + 1.5748 * cbcr.y,
                     y - 0.1873 * cbcr.x - 0.4681 * cbcr.y,
                     y + 1.8556 * cbcr.x);
    }
    return saturate(rgb);
}

// Catmull-Rom reconstruction of mip level 0 in 5 bilinear taps (the corner
// taps of the full 4x4 kernel have negligible weight). Bilinear magnification
// is visibly soft: a 4K 180° source is stretched ~2x on the panel
static float4 sample_catmull_rom(texture2d<float> tex, sampler s, float2 uv) {
    float2 size = float2(tex.get_width(), tex.get_height());
    float2 pos = uv * size;
    float2 c = floor(pos - 0.5) + 0.5;
    float2 f = pos - c;
    float2 w0 = f * (-0.5 + f * (1.0 - 0.5 * f));
    float2 w1 = 1.0 + f * f * (-2.5 + 1.5 * f);
    float2 w2 = f * (0.5 + f * (2.0 - 1.5 * f));
    float2 w3 = f * f * (-0.5 + 0.5 * f);
    float2 w12 = w1 + w2;
    float2 t0 = (c - 1.0) / size;
    float2 t3 = (c + 2.0) / size;
    float2 t12 = (c + w2 / w12) / size;
    float4 r = tex.sample(s, float2(t12.x, t0.y), level(0)) * (w12.x * w0.y)
             + tex.sample(s, float2(t0.x, t12.y), level(0)) * (w0.x * w12.y)
             + tex.sample(s, float2(t12.x, t12.y), level(0)) * (w12.x * w12.y)
             + tex.sample(s, float2(t3.x, t12.y), level(0)) * (w3.x * w12.y)
             + tex.sample(s, float2(t12.x, t3.y), level(0)) * (w12.x * w3.y);
    float wsum = w12.x * w0.y + w0.x * w12.y + w12.x * w12.y + w3.x * w12.y + w12.x * w3.y;
    return r / wsum;
}

// What is around the picture. ang is the angle one output pixel covers; eye is
// -1 for a photograph, the same for both eyes. Our own places have two pictures,
// the left eye's above the right eye's
static float3 surroundings(texture2d<float> env, float3 w, float forward, float ang, int eye) {
    constexpr sampler s(mag_filter::linear, min_filter::linear, mip_filter::linear,
                        s_address::repeat, t_address::clamp_to_edge);
    float2 uv = float2(atan2(w.x, -w.z) / (2.0 * PI) + forward, 0.5 - asin(clamp(w.y, -1.0, 1.0)) / PI);
    float cosLat = max(sqrt(max(1.0 - w.y * w.y, 0.0)), 0.05);
    float rows = float(env.get_height()) * (eye < 0 ? 1.0 : 0.5);
    float2 texels = float2(ang / cosLat * float(env.get_width()) / (2.0 * PI), ang * rows / PI);
    float lod = max(log2(max(texels.x, texels.y)) - 0.25, 0.0);
    if (eye >= 0) {
        // not into the other eye's picture, however blurred
        float edge = exp2(lod) / rows;
        uv.y = clamp(uv.y, edge, 1.0 - edge) * 0.5 + (eye == 1 ? 0.5 : 0.0);
    }
    float t = saturate(lod * 2.0); // as in sample_video: sharp where it is seen 1:1
    float3 lin = t > 0.0 ? env.sample(s, uv, level(lod)).rgb : float3(0.0);
    float3 cub = t < 1.0 ? saturate(sample_catmull_rom(env, s, uv).rgb) : float3(0.0);
    return mix(cub, lin, t);
}

// Sharpening that adapts to what is there: c is the brightness here, n that of
// its four neighbours. It never goes beyond black or white next to an edge, and
// leaves alone what is almost even: that is noise and blocks, not detail
static float crisper(float c, float4 n, float amount) {
    float low = min(min(n.x, n.y), min(n.z, n.w)), high = max(max(n.x, n.y), max(n.z, n.w));
    float room = min(min(low, c) / (4.0 * high + 1e-4), (1.0 - max(high, c)) / (4.0 - 4.0 * low + 1e-4));
    float range = max(high, c) - min(low, c);
    float sum = n.x + n.y + n.z + n.w;
    // A single odd pixel is noise too
    float lone = saturate(fabs(0.25 * sum - c) / max(range, 1e-4));
    float k = clamp(room, 0.0, 0.1875) * amount * saturate((range - 0.008) * 30.0) * (1.0 - 0.5 * lone);
    return saturate((c - k * sum) / (1.0 - 4.0 * k));
}

// lod is the mip level of the luma plane; the 4:2:0 chroma plane is half
// the size, so the same footprint is one level lower there. Where the frame
// is magnified or ~1:1 (lod ~ 0) the luma is reconstructed with Catmull-Rom
// instead of bilinear (cubic: p6.w); chroma stays bilinear, it is half-res anyway.
// sharp: how much sharper (p15.z), measured against neighbours `reach` texels away
static float3 sample_video(texture2d<float> texY, texture2d<float> texCbCr, sampler s,
                           float2 uv, float lod, float4 p4, bool cubic, float sharp, float reach) {
    float t = saturate(lod * 2.0); // 0: pure cubic .. 1: pure (tri)linear
    bool useCubic = cubic && t < 1.0;
    if (p4.w > 0.5) {
        float3 lin = t > 0.0 || !useCubic ? texY.sample(s, uv, level(lod)).rgb : float3(0.0);
        float3 cub = useCubic ? saturate(sample_catmull_rom(texY, s, uv).rgb) : float3(0.0);
        float3 all = !useCubic ? lin : (t > 0.0 ? mix(cub, lin, t) : cub);
        if (sharp > 0.0) {
            float2 d = reach / float2(texY.get_width(), texY.get_height());
            float3 weigh = float3(0.2126, 0.7152, 0.0722);
            float4 n = float4(dot(texY.sample(s, uv + float2(d.x, 0.0), level(lod)).rgb, weigh),
                              dot(texY.sample(s, uv - float2(d.x, 0.0), level(lod)).rgb, weigh),
                              dot(texY.sample(s, uv + float2(0.0, d.y), level(lod)).rgb, weigh),
                              dot(texY.sample(s, uv - float2(0.0, d.y), level(lod)).rgb, weigh));
            float y = dot(all, weigh);
            all = saturate(all + (crisper(y, n, sharp) - y));
        }
        return all;
    }
    float yl = t > 0.0 || !useCubic ? texY.sample(s, uv, level(lod)).r : 0.0;
    float yc = useCubic ? sample_catmull_rom(texY, s, uv).r : 0.0;
    float yv = !useCubic ? yl : (t > 0.0 ? mix(yc, yl, t) : yc);
    if (sharp > 0.0) {
        float2 d = reach / float2(texY.get_width(), texY.get_height());
        float4 n = float4(texY.sample(s, uv + float2(d.x, 0.0), level(lod)).r,
                          texY.sample(s, uv - float2(d.x, 0.0), level(lod)).r,
                          texY.sample(s, uv + float2(0.0, d.y), level(lod)).r,
                          texY.sample(s, uv - float2(0.0, d.y), level(lod)).r);
        yv = crisper(saturate(yv), n, sharp);
    }
    float2 cc = texCbCr.sample(s, uv, level(max(lod - 1.0, 0.0))).rg;
    return yuv_to_rgb(saturate(yv), cc, p4.y, p4.z > 0.5);
}

// The Mac's screens: a piece of an upright cylinder one unit ahead, bent by
// `bend` (0 flat … 1 around the head). from: where this eye is. Returns the uv;
// foot is what one output pixel covers there, across and up, ang wide as seen
static float2 desk_uv(float3 w, float3 from, float2 halfSize, float bend, float ang,
                      thread float2 &foot, thread bool &valid) {
    float flat_ = length(w.xz);
    float reach, along, slant;
    if (bend < 0.02) {
        reach = -(1.0 + from.z) / min(w.z, -1e-4);
        along = from.x + reach * w.x;
        slant = -w.z;
    } else {
        float radius = 1.0 / bend;
        float2 o = float2(from.x, from.z - (radius - 1.0)); // from the cylinder's axis
        float a = flat_ * flat_, b = dot(o, w.xz), c = dot(o, o) - radius * radius;
        reach = (-b + sqrt(max(b * b - a * c, 0.0))) / max(a, 1e-6);
        float2 hit = o + reach * w.xz;
        along = atan2(hit.x, -hit.y) * radius;
        slant = dot(w.xz, hit) / radius;
    }
    valid = slant > 1e-3 && reach > 0.0;
    foot = ang * reach * float2(flat_ / max(slant, 0.15), 1.0 / max(flat_, 0.15));
    return float2(along, -(from.y + reach * w.y)) / (2.0 * halfSize) + 0.5;
}

// Text has to stay sharp: four samples across the output pixel from a finer
// level than one would need, or Catmull-Rom where it is magnified. Premultiplied:
// between screens of different heights there is nothing
static float4 sample_desk(texture2d<float> tex, sampler s, float2 uv, float2 step) {
    float2 texels = step * float2(tex.get_width(), tex.get_height());
    float most = max(texels.x, texels.y);
    float fine = saturate((most - 0.9) * 4.0);
    float4 all = float4(0.0);
    if (fine > 0.0) {
        float lod = max(log2(most) - 1.0, 0.0);
        all = 0.25 * (tex.sample(s, uv + step * float2(0.125, 0.375), level(lod))
                    + tex.sample(s, uv + step * float2(-0.375, 0.125), level(lod))
                    + tex.sample(s, uv + step * float2(0.375, -0.125), level(lod))
                    + tex.sample(s, uv + step * float2(-0.125, -0.375), level(lod)));
    }
    if (fine < 1.0) {
        all = mix(saturate(sample_catmull_rom(tex, s, uv)), all, fine);
    }
    return all;
}

// HDR and wide colours: what an ordinary video would have instead (hdr.swift)
static float3 ordinary_colours(texture3d<float> table, float3 rgb) {
    constexpr sampler s(filter::linear, address::clamp_to_edge);
    float size = float(table.get_width());
    return table.sample(s, (rgb * (size - 1.0) + 0.5) / size).rgb;
}

fragment float4 fs_main(VSOut in [[stage_in]],
                        constant Uniforms &uni [[buffer(0)]],
                        device const packed_float3 *lut [[buffer(1)]],
                        texture2d<float> videoY [[texture(0)]],
                        texture2d<float> ui [[texture(1)]],
                        texture2d<float> videoCbCr [[texture(2)]],
                        texture2d<float> camL [[texture(3)]],
                        texture2d<float> camR [[texture(4)]],
                        texture2d<float> env [[texture(5)]],
                        texture2d<float> sub [[texture(6)]],
                        texture2d<float> clock [[texture(7)]],
                        texture3d<float> colours [[texture(8)]]) {
    constexpr sampler smp(mag_filter::linear, min_filter::linear, address::clamp_to_edge);
    // Flat screen: the video comes as a mipmapped copy (see Renderer.mipmappedVideo)
    constexpr sampler smpMip(mag_filter::linear, min_filter::linear, mip_filter::linear,
                             address::clamp_to_edge);

    bool hasVideo = uni.p4.x > 0.5;

    int mode = int(uni.p0.x);
    int stereo = int(uni.p0.y);
    float fovRad = uni.p0.z;
    float flipV = uni.p0.w;

    int eye = in.uv.x < 0.5 ? 0 : 1;
    float fU = eye == 0 ? in.uv.x * 2.0 : (in.uv.x - 0.5) * 2.0;
    float fV = in.uv.y;

    float4 c = eye == 0 ? uni.calibL : uni.calibR;
    float k1 = c.x, k2 = c.y, k3 = c.z, k4 = c.w;

    float local_x = k1 + (fU * 2.0 - 1.0) * 0.9803922 * 0.9394987;
    float local_y = k2 + (fV * 2.0 - 1.0) * 0.9394987;

    float Rs = (local_x * local_x + local_y * local_y) * 1023.0;
    int idx = int(Rs);
    float3 scale;
    if (idx > -1 && idx + 1 < 1024) {
        float frac = Rs - float(idx);
        float3 t1 = float3(lut[idx + 1]);
        float3 t0 = float3(lut[idx]);
        scale = frac * t1 + (1.0 - frac) * t0;
    } else {
        float v = Rs - 1023.0;
        scale = float3(v * 0.003648639 + 1.592586,
                       v * 0.004862547 + 1.692979,
                       v * 0.007425308 + 1.841771);
    }

    float cxTan = eye == 0 ? 0.6603788 : 0.3396213;
    float3 rgb = float3(0.0);

    // Scanout correction: the panel scans top to bottom, so row uv.y sees
    // the pose time-shifted relative to the middle of the frame
    float3 gyroW = uni.p1.xyz;
    float rowTime = (in.uv.y - 0.5) * uni.p1.w;

    // The panel: fixed in space where one looked when it came up, ~1.5 m away.
    // It is looked up first, because what lies behind its glass is blurred. The
    // green channel's ray, without the video's flip, into the panel's space
    float4 uiC = float4(0.0);
    float frost = 0.0;
    if (uni.p2.y > 0.0) {
        float aG = local_x * scale[1];
        float bG = (local_y - 0.0002302693) * scale[1];
        float panelTanX = k3 * aG - k4 * bG;
        float panelTanUp = -(k4 * aG + k3 * bG);

        float3 wDir = (uni.rot * float4(panelTanX, panelTanUp, -1.0, 0.0)).xyz;
        float3 pDir = (uni.panelInv * float4(wDir, 0.0)).xyz;
        if (pDir.z < -1e-3) {
            float disp = eye == 0 ? 0.021 : -0.021;
            float2 size = 2.0 * uni.p3.zw;
            float2 at = on_plane(pDir, uni.p16.xyz);
            float2 tuv = float2(at.x - disp - uni.p3.x, uni.p3.y - at.y) / size + 0.5;
            float footPanel = 0.000921 * scale[1] * length(float2(k3, k4));
            if (all(tuv >= 0.0) && all(tuv <= 1.0)) {
                uiC = sample_desk(ui, smpMip, tuv, footPanel / size);
                frost = smoothstep(0.5, 0.68, uiC.a) * uni.p2.y;
                uiC *= uni.p2.y;
            }
            // The cursor, a white dot with a dark edge; it can go a little way
            // beyond the panel (UIOverlay.marginU/V): a click there puts it away
            if (uni.p2.z > -1.0) {
                float d = length((tuv - uni.p2.zw) * size);
                uiC = mix(uiC, float4(0.0, 0.0, 0.0, 1.0), 0.55 * (1.0 - smoothstep(0.0075, 0.0135, d)));
                uiC = mix(uiC, float4(1.0), 1.0 - smoothstep(0.0068, 0.0068 + 1.5 * footPanel, d));
            }
        }
    }

    bool chromatic = uni.p2.x > 0.5 && frost < 0.99;
    float3 leant = to_screen(uni.p14.xyz, uni.p10) * uni.p15.x;
    int chFrom = chromatic ? 0 : 1;
    int chTo = chromatic ? 2 : 1;

    for (int ch = chFrom; ch <= chTo; ch++) {
        float ny = local_y + (ch == 1 ? -0.0002302693 : 0.0);
        float a = local_x * scale[ch];
        float b = ny * scale[ch];

        float tanx = k3 * a - k4 * b;
        float tanyDown = k4 * a + k3 * b;

        // Outside the render area (per-eye uv outside [0,1]) — black
        float uvx = tanx * FX + cxTan;
        float uvy = tanyDown * FY + 0.5;
        if (uvx < 0.0 || uvx > 1.0 || uvy < 0.0 || uvy > 1.0) {
            continue;
        }

        float3 dir = normalize(float3(tanx, -tanyDown * flipV, -1.0));
        float3 w = (uni.rot * float4(dir, 0.0)).xyz;
        w = normalize(w + cross(gyroW, w) * rowTime);

        bool valid;
        float3 sampled;
        // The angle one output pixel covers: ~0.000921 of local lens
        // coordinates (1.84 over 2000 px), turned into tan units by the LUT
        // scale and the calibration matrix
        float pixTan = 0.000921 * scale[ch] * length(float2(k3, k4));
        // Behind the panel's glass: as if the pixels were that much larger
        pixTan *= 1.0 + 39.0 * frost;
        float pixAng = pixTan * rsqrt(1.0 + tanx * tanx + tanyDown * tanyDown);
        if (mode == 3) {
            float3 ws = to_screen(w, uni.p10);
            pixTan *= 1.0 + leant.z;
            float2 suv = float2(0.0);
            float cover = 0.0; // how much of this pixel is the screen: its edges are smooth
            float2 beside = float2(4.0); // tan units from the nearest edge
            bool desk = uni.p9.w > 0.5;
            float2 foot = float2(pixTan);
            if (desk) {
                // So near and wide that the eyes' places have to follow the head
                float3 side = (uni.rot * float4(eye == 0 ? -1.0 : 1.0, 0.0, 0.0, 0.0)).xyz;
                suv = desk_uv(ws, leant + to_screen(side, uni.p10) * uni.p7.z, uni.p7.xy, uni.p9.w - 1.0, pixAng, foot, valid);
                if (valid) {
                    beside = max(fabs(suv - 0.5) - 0.5, 0.0) * 2.0 * uni.p7.xy;
                    float2 inside = (0.5 - fabs(suv - 0.5)) * 2.0 * uni.p7.xy / foot;
                    cover = saturate(min(inside.x, inside.y) + 0.5);
                }
            } else if (uni.p7.x > 0.0) {
                suv = flat_uv(ws, eye, uni.p7, leant, valid);
                if (ws.z < -1e-3) {
                    beside = max(fabs(suv - 0.5) - 0.5, 0.0) * 2.0 * uni.p7.xy;
                    float2 inside = (0.5 - fabs(suv - 0.5)) * 2.0 * uni.p7.xy / pixTan;
                    cover = saturate(min(inside.x, inside.y) + 0.5);
                }
                // A 3D film: its pictures shifted instead of turned
                suv.x += stereo == 0 ? 0.0 : (eye == 0 ? uni.p6.y : -uni.p6.y);
            }
            float2 eyeTex = float2(videoY.get_width(), videoY.get_height());
            if (stereo == 1) {
                eyeTex.x *= 0.5;
            } else if (stereo == 2) {
                eyeTex.y *= 0.5;
            }
            float4 screens = float4(0.0);
            if (desk && cover > 0.0) {
                screens = sample_desk(videoY, smpMip, saturate(suv), foot / (2.0 * uni.p7.xy));
                cover *= screens.a;
            }
            float3 around = float3(0.0);
            if (cover < 1.0 && (uni.p7.w > 0.0 || uni.p11.y > 0.0)) {
                // The nearer something in the picture, the more it moves against the
                // head. Nobody knows how near it is, but the floor is a good guess
                float nearness = max(-w.y / max(uni.p15.y + uni.p14.y, 0.4), uni.p14.w);
                float3 there = normalize(w + uni.p14.xyz * nearness);
                float3 photo = surroundings(env, there, uni.p11.x, pixAng, uni.p11.z > 0.5 ? eye : -1);
                around = photo * uni.p7.w;
                if (hasVideo && uni.p11.y > 0.0) {
                    // The film lights the room: the blurred picture at the
                    // nearest edge, fading with the distance from the screen
                    float2 near = mix(float2(0.5), saturate(suv), 0.75);
                    if (ws.z > -1e-3) {
                        near = float2(0.5);
                    }
                    float blur = log2(max(max(eyeTex.x, eyeTex.y) / 14.0, 1.0));
                    float3 shine = sample_video(videoY, videoCbCr, smpMip, layout_uv(near, stereo, eye), blur,
                                                uni.p4, false, 0.0, 1.0);
                    if (uni.p15.w > 0.5) {
                        shine = ordinary_colours(colours, shine);
                    }
                    float far = length(beside);
                    // In our own places only what is near and low catches it: no
                    // screen lights up a planet or a mountain
                    float reach = uni.p11.z > 0.5 ? 1.0 - smoothstep(-0.22, -0.04, w.y) : 1.0;
                    around += photo * shine * uni.p11.y * reach / (1.0 + 2.2 * far * far);
                }
            }
            if (desk) {
                sampled = mix(around, screens.rgb / max(screens.a, 1e-3), cover);
            } else if (cover > 0.0 && hasVideo && suv.x >= 0.0 && suv.x <= 1.0) {
                float2 texels = pixTan / (2.0 * uni.p7.xy) * eyeTex;
                float lod = max(log2(max(texels.x, texels.y)), 0.0);
                sampled = sample_video(videoY, videoCbCr, smpMip, layout_uv(saturate(suv), stereo, eye), lod, uni.p4,
                                       uni.p6.w > 0.5, uni.p15.z * (1.0 - frost), max(min(texels.x, texels.y), 0.85));
                if (uni.p15.w > 0.5) {
                    sampled = ordinary_colours(colours, sampled);
                }
                if (uni.p9.x > 0.5) {
                    // Mouse cursor on a web page: white dot with a dark outline
                    float d = length((suv - uni.p9.yz) * 2.0 * uni.p7.xy) / uni.p7.x;
                    sampled = mix(sampled, float3(0.0), 1.0 - smoothstep(0.0121, 0.0143, d));
                    sampled = mix(sampled, float3(1.0), 1.0 - smoothstep(0.0079, 0.0100, d));
                }
                sampled = mix(around, sampled, cover);
            } else {
                sampled = mix(around, float3(0.0), cover);
            }
        } else {
            float2 frameSize = float2(videoY.get_width(), videoY.get_height());
            float2 uv;
            float3 world = w;
            float worldAng = pixAng;
            if (uni.p6.y != 0.0) {
                // 3D depth: each eye's picture turned outwards (farther) or
                // inwards about the head's own upright axis, so that it helps
                // just as much for something seen when looking down
                float s = eye == 0 ? uni.p6.y : -uni.p6.y;
                float k = sqrt(1.0 - s * s);
                w = (uni.rot * float4(dir.x * k - dir.z * s, dir.y, dir.x * s + dir.z * k, 0.0)).xyz;
                w = normalize(w + cross(gyroW, w) * rowTime);
            }
            bool seen = true;
            if (any(uni.p13.xyz != 0.0)) {
                // Zoom: the eye leaves the middle of the sphere the video is on.
                // Where the ray from there meets the far side of it
                float3 from = uni.p13.xyz;
                float b = dot(from, w);
                float inside = b * b + 1.0 - dot(from, from);
                float reach = -b + sqrt(max(inside, 0.0));
                seen = inside >= 0.0 && reach > 0.0;
                float3 hit = from + reach * w;
                // Seen at a slant, the picture is packed closer
                pixAng *= max(reach, 0.0) / max(sqrt(fabs(dot(hit, w))), 0.35);
                w = normalize(hit + float3(0.0, 0.0, -1e-6));
            }
            float rim = 1.0;
            if (mode == 4) {
                uv = cube_uv(w, stereo, eye, frameSize);
            } else {
                uv = project_dir(w, mode, stereo, eye, fovRad, rim);
            }
            rim = seen ? rim : 0.0;
            float3 behind = float3(0.0);
            if (rim < 1.0 && uni.p11.w > 0.0) {
                behind = surroundings(env, world, uni.p11.x, worldAng, uni.p11.z > 0.5 ? eye : -1) * uni.p11.w;
            }
            if (rim <= 0.0) {
                if (chromatic) {
                    rgb[ch] = behind[ch];
                } else {
                    rgb = behind;
                }
                continue;
            }
            // Sources denser than the panel (8K) come as a mipmapped copy
            // (p6.z, see Renderer.sphereNeedsMip): the level follows the
            // angular size of one output pixel
            float lod = 0.0;
            float reachT = 1.0;
            if (hasVideo && (uni.p6.z > 0.5 || uni.p15.z > 0.0)) {
                float ang = pixAng;
                float2 eyeTex = frameSize;
                if (stereo == 1) {
                    eyeTex.x *= 0.5;
                } else if (stereo == 2) {
                    eyeTex.y *= 0.5;
                }
                float2 texels;
                if (mode == 4) {
                    // a face, a quarter turn, is a third by a half of the picture
                    texels = ang / (0.5 * PI) * (stereo == 1 ? eyeTex.yx : eyeTex) * float2(1.0 / 3.0, 0.5);
                } else if (mode == 2) {
                    // equidistant fisheye: tangential stretch theta/sin(theta)
                    float theta = acos(clamp(-w.z, -1.0, 1.0));
                    float stretch = theta > 1e-3 ? theta / sin(theta) : 1.0;
                    texels = ang * stretch * eyeTex / fovRad;
                } else {
                    // equirect: columns bunch up toward the poles by 1/cos(lat)
                    float cosLat = max(sqrt(max(1.0 - w.y * w.y, 0.0)), 0.05);
                    float lonScale = mode == 1 ? (1.0 / PI) : (0.5 / PI);
                    texels = float2(ang / cosLat * eyeTex.x * lonScale, ang * eyeTex.y / PI);
                }
                lod = uni.p6.z > 0.5 ? max(log2(max(texels.x, texels.y)) - 0.25, 0.0) : 0.0;
                reachT = max(min(texels.x, texels.y), 0.85);
            }
            sampled = hasVideo
                ? sample_video(videoY, videoCbCr, uni.p6.z > 0.5 ? smpMip : smp, uv, lod, uni.p4,
                               uni.p6.w > 0.5, uni.p15.z * (1.0 - frost), reachT)
                : float3(0.16); // background when no file is open
            if (hasVideo && uni.p15.w > 0.5) {
                sampled = ordinary_colours(colours, sampled);
            }
            sampled = mix(behind, sampled, rim);
        }

        if (chromatic) {
            rgb[ch] = sampled[ch];
        } else {
            rgb = sampled;
        }
    }

    // Passthrough: view from the headset's front cameras. The cameras are
    // rigidly attached to the body, so head pose is not applied — the image
    // stays fixed in the field of view. Lens model is equidistant (fisheye),
    // FOV is adjustable.
    if (uni.p5.x > 0.5) {
        float aG = local_x * scale[1];
        float bG = (local_y - 0.0002302693) * scale[1];
        float ptx = k3 * aG - k4 * bG;
        float ptyDown = k4 * aG + k3 * bG;

        float3 dir = normalize(float3(ptx, -ptyDown, -1.0));
        float theta = acos(clamp(-dir.z, -1.0, 1.0));
        float r = theta / uni.p5.y;
        if (r <= 0.5) {
            float2 xy = dir.xy;
            float len = length(xy);
            float2 d = len > 1e-6 ? xy / len : float2(0.0);
            // p5.w: 0 — left camera to both eyes, 1 — right, 2 — stereo.
            // p6.x — convergence: shifts the images toward each other,
            // compensating the camera baseline (wider than the IPD)
            int camMode = int(uni.p5.w);
            bool stereoMode = camMode == 2;
            bool useR = camMode == 1 || (stereoMode && eye == 1);
            float shift = stereoMode ? (eye == 0 ? uni.p6.x : -uni.p6.x) : 0.0;

            // The 1016x1016 frame sits in a 1024-wide texture
            float u = (0.5 + r * d.x + shift) * (1016.0 / 1024.0);
            float v = 0.5 - r * d.y;
            float g = useR ? camR.sample(smp, float2(u, v)).r
                           : camL.sample(smp, float2(u, v)).r;
            rgb = float3(saturate(g * uni.p5.z));
        } else {
            rgb = float3(0.0);
        }
    }

    // Subtitles: a quad fixed in the world (forward direction, under the
    // middle of the screen), slightly nearer than the flat screen. Same
    // eye disparity convention as flat_uv; the plate is premultiplied alpha
    if (uni.p8.x > 0.5) {
        float aS = local_x * scale[1];
        float bS = (local_y - 0.0002302693) * scale[1];
        float subTanX = k3 * aS - k4 * bS;
        float subTanUp = -(k4 * aS + k3 * bS);
        float3 sDir = (uni.rot * float4(subTanX, subTanUp, -1.0, 0.0)).xyz;
        if (mode == 3) {
            sDir = to_screen(sDir, uni.p10);
        }
        if (sDir.z < -1e-3) {
            // 0.0115 is half the distance between the eyes over 2.74 m
            float2 at = on_plane(sDir, mode == 3 ? to_screen(uni.p14.xyz, uni.p10) / 2.74 : float3(0.0));
            float sx = at.x + (eye == 0 ? -0.0115 : 0.0115);
            float sy = at.y;
            float2 suv = float2(sx / (2.0 * uni.p8.z) + 0.5, 0.5 - (sy - uni.p8.y) / (2.0 * uni.p8.w));
            if (all(suv >= 0.0) && all(suv <= 1.0)) {
                float4 sc = sub.sample(smp, suv) * (1.0 - frost);
                rgb = rgb * (1.0 - sc.a) + sc.rgb;
            }
        }
    }

    // Clock: a small plate above the screen (or high up in a 180°/360° video),
    // or fixed in the corner of the view
    if (uni.p12.x > 0.5) {
        float aC = local_x * scale[1];
        float bC = (local_y - 0.0002302693) * scale[1];
        float3 cDir = float3(k3 * aC - k4 * bC, -(k4 * aC + k3 * bC), -1.0);
        float shift = 0.0115;
        if (uni.p12.x < 1.5) {
            cDir = (uni.rot * float4(cDir, 0.0)).xyz;
            if (mode == 3) {
                cDir = to_screen(cDir, uni.p10);
                shift = uni.p7.z;
            }
        }
        if (cDir.z < -1e-3) {
            float2 at = on_plane(cDir, uni.p12.x < 1.5 && mode == 3 ? leant : float3(0.0));
            at += float2(eye == 0 ? -shift : shift, 0.0) - uni.p12.yz;
            float halfH = uni.p12.w * float(clock.get_height()) / float(clock.get_width());
            float2 cuv = float2(at.x / (2.0 * uni.p12.w) + 0.5, 0.5 - at.y / (2.0 * halfH));
            if (all(cuv >= 0.0) && all(cuv <= 1.0)) {
                float4 cc = clock.sample(smp, cuv) * (1.0 - frost);
                rgb = rgb * (1.0 - cc.a) + cc.rgb;
            }
        }
    }

    rgb = rgb * (1.0 - uiC.a) + uiC.rgb; // premultiplied
    return float4(rgb, 1.0);
}
"""#

// MARK: - Playback settings

enum Projection: Int32, CaseIterable {
    case equirect360 = 0
    case equirect180 = 1
    case fisheye = 2
    case flat = 3 // ordinary 2D/3D movie on a virtual screen
    case cube = 4 // how YouTube sends 360° videos

    // All the way round, so there is no outside to look at it from
    var isWhole: Bool { self == .equirect360 || self == .cube }

    var label: String {
        switch self {
        case .equirect360: return "equirect 360°"
        case .equirect180: return "half-equirect 180°"
        case .fisheye: return "fisheye"
        case .flat: return "flat screen"
        case .cube: return "360° cube (YouTube)"
        }
    }

    var shortLabel: String {
        switch self {
        case .equirect360: return "360°"
        case .equirect180: return "180°"
        case .fisheye: return "fisheye"
        case .flat: return "Flat"
        case .cube: return "YouTube"
        }
    }
}

enum StereoLayout: Int32, CaseIterable {
    case mono = 0
    case sbs = 1
    case tb = 2

    var label: String {
        switch self {
        case .mono: return "mono"
        case .sbs: return "stereo SBS"
        case .tb: return "stereo top/bottom"
        }
    }

    var shortLabel: String {
        switch self {
        case .mono: return "mono"
        case .sbs: return "SBS"
        case .tb: return "TB"
        }
    }
}

struct PlaybackConfig: Equatable {
    var projection = Projection.equirect180
    var stereo = StereoLayout.sbs
    // Clamped: the shader divides by the FOV
    var fisheyeFovDeg: Float = 190 {
        didSet { fisheyeFovDeg = max(60, min(240, fisheyeFovDeg)) }
    }
    var flipV: Float = 1
    // 180°/360° videos. How far apart the eyes' pictures are turned, in half
    // turns per eye: positive pushes the scene away, for videos filmed too
    // close. Separate from the passthrough convergence. And the zoom, towards
    // or away from what was looked at when it began (radians up and to the
    // left). Remembered per file like the rest (FormatStore)
    var depth: Float = 0 {
        didSet { depth = max(SphereView.nearest, min(SphereView.farthest, depth)) }
    }
    var zoom: Float = 1
    var zoomUp: Float = 0
    var zoomLeft: Float = 0

    // Result of the automatic guess. The flags tell which parts the file name
    // actually named: the rest are defaults that container metadata may
    // override once the track is loaded
    struct Detection {
        var config = PlaybackConfig()
        var projectionFromName = false
        var stereoFromName = false

        // Container metadata (ProjectionKind / ViewPackingKind format
        // description extensions, MV-HEVC eye views) and the frame size fill
        // in what the file name left open. Returns true if the config changed
        mutating func apply(projectionKind: String?, viewPacking: String?, multiview: Bool,
                            width: Int, height: Int) -> Bool {
            let before = config
            let aspect = height > 0 ? Double(width) / Double(height) : 2
            if !projectionFromName {
                switch projectionKind {
                case "Equirectangular": config.projection = .equirect360
                case "HalfEquirectangular": config.projection = .equirect180
                case "Rectilinear": config.projection = .flat // iPhone / Vision Pro spatial video
                case nil:
                    // VR frames are 2:1 (180° SBS, 360° mono), 1:1 (360° TB,
                    // 180° mono) or rarely 1:2 / 4:1; anything else (16:9,
                    // scope, 4:3, full-SBS 32:9) is an ordinary movie
                    let vr = [0.5, 1, 2, 4].contains { abs(aspect / $0 - 1) < 0.03 }
                    if !vr {
                        config.projection = .flat
                    }
                default: break // unknown kind: keep the guess
                }
            }
            if !stereoFromName {
                switch viewPacking {
                case "SideBySide": config.stereo = .sbs
                case "OverUnder": config.stereo = .tb
                default:
                    // MV-HEVC keeps the eyes in separate layers and the
                    // decoder delivers only the base one: a single-eye frame.
                    // An unpacked full sphere is mono as well
                    if multiview || projectionKind == "Equirectangular" {
                        config.stereo = .mono
                    } else if config.projection == .flat {
                        // Untagged movie: mono, unless the frame holds two
                        // full-size 16:9…scope pictures side by side or stacked
                        config.stereo = aspect > 3.2 ? .sbs : (aspect > 0.8 && aspect < 0.95 ? .tb : .mono)
                    }
                }
            }
            return config != before
        }
    }

    // Picture aspect of one eye on the flat screen. Half-SBS / half-TB
    // squeeze each eye into half the frame and are shown stretched back:
    // an eye narrower than 1.25:1 (half-SBS of 16:9 is 0.89, of scope 1.2)
    // or wider than 3:1 (half-TB of 16:9 is 3.56) is taken as squeezed
    static func flatAspect(width: Int, height: Int, stereo: StereoLayout) -> Float {
        guard width > 0, height > 0 else { return 16.0 / 9.0 }
        let frame = Float(width) / Float(height)
        switch stereo {
        case .mono: return frame
        case .sbs: return frame / 2 < 1.25 ? frame : frame / 2
        case .tb: return frame * 2 > 3 ? frame : frame * 2
        }
    }

    // Fisheye lens names used by DeoVR-style file names → FOV in degrees
    private static let fisheyeLenses: [String: Float] = [
        "MKX200": 200, "MKX220": 220, "VRCA220": 220, "RF52": 190,
    ]

    // Guess the format from the file name. Short tags (_LR, _TB, _3DH…) are
    // matched as whole tokens between separators, and 180/360 must not be
    // part of a longer number (3600x1800, 1360…)
    static func detect(from name: String) -> Detection {
        var d = Detection()
        let n = (name as NSString).deletingPathExtension.uppercased()
        let tokens = Set(n.components(separatedBy: CharacterSet.alphanumerics.inverted))
        func standalone(_ number: String) -> Bool {
            n.range(of: "(?<![0-9])\(number)(?![0-9P])", options: .regularExpression) != nil
        }

        if let lens = fisheyeLenses.first(where: { tokens.contains($0.key) }) {
            d.config.projection = .fisheye
            d.config.fisheyeFovDeg = lens.value
            d.projectionFromName = true
        } else if n.contains("FISHEYE") || n.contains("VR180FISH") {
            d.config.projection = .fisheye
            if let range = n.range(of: #"FISHEYE\d{3}(?![0-9])"#, options: .regularExpression),
               let fov = Float(n[range].dropFirst("FISHEYE".count)) {
                d.config.fisheyeFovDeg = fov
            }
            d.projectionFromName = true
        } else if tokens.contains("FLATSCREEN") { // SiteFormat.formatName
            d.config.projection = .flat
            d.projectionFromName = true
        } else if tokens.contains("EAC") { // WebFormat.formatName
            d.config.projection = .cube
            d.projectionFromName = true
        } else if standalone("360") {
            d.config.projection = .equirect360
            d.projectionFromName = true
        } else if standalone("180") {
            d.config.projection = .equirect180
            d.projectionFromName = true
        }

        let hasToken = { (list: [String]) in list.contains(where: tokens.contains) }
        if hasToken(["TB", "OU", "3DV", "HTB", "HOU", "FTB", "FOU"]) || n.contains("OVERUNDER") || n.contains("TOPBOTTOM") {
            d.config.stereo = .tb
            d.stereoFromName = true
        } else if hasToken(["LR", "3DH"]) || n.contains("SBS") || n.contains("SIDEBYSIDE") {
            d.config.stereo = .sbs
            d.stereoFromName = true
        } else if hasToken(["MONO"]) {
            d.config.stereo = .mono
            d.stereoFromName = true
        } else if d.config.projection == .equirect360 || d.config.projection == .cube {
            // An untagged full sphere is almost always mono; untagged 180 and
            // fisheye are almost always SBS (the default)
            d.config.stereo = .mono
        } else if d.config.projection == .flat {
            d.config.stereo = .mono
        }
        return d
    }
}

// Headset panel brightness (0.1…1), remembered between launches. The command
// is a USB control transfer, so it goes through the control queue
enum HeadsetBrightness {
    private static let key = "brightness"

    static var value: Float {
        let saved = UserDefaults.standard.object(forKey: key) as? Float ?? 1
        return max(0.1, min(1, saved))
    }

    static func change(by delta: Float) -> Float {
        let v = max(0.1, min(1, ((value + delta) * 10).rounded() / 10))
        UserDefaults.standard.set(v, forKey: key)
        psvr2ControlQueue.async { _ = psvr2_set_brightness(v) }
        return v
    }
}

// MARK: - Head tracking

final class HeadTracker {
    private var recenter = simd_quatf(ix: 0, iy: 0, iz: 0, r: 1)
    private var didAutoRecenter = false
    private let correction = simd_quatf(ix: 0, iy: 0, iz: sqrt(0.5), r: sqrt(0.5))
    var connected = false
    var predictionEnabled = true
    // Pose lookahead = time from the pose sample to the photons. Normally the
    // renderer measures it per frame from display feedback (frameLookaheadS,
    // see Renderer.poseLookahead) and [ / ] only add a bias on top. The T key
    // switches to the old fixed value (extraLookaheadS, then tuned by [ / ]);
    // its default follows the panel rate — see Renderer.setPanelRate
    var displayTimedLookahead = true
    var lookaheadBiasS: Float = 0
    var extraLookaheadS: Float = 0.010
    var frameLookaheadS: Float = 0.010

    // Where the eyes have moved to since the picture was centred: metres, in the
    // axes of the view (x right, y up, z back). Zero while it is not known
    private(set) var head = SIMD3<Float>.zero
    // The screen and the room stay in place when one leans
    var leaning = UserDefaults.standard.object(forKey: "leaning") as? Bool ?? true {
        didSet {
            UserDefaults.standard.set(leaning, forKey: "leaning")
            position.recentre()
        }
    }
    var leanLimit: Float = 0.5
    var worn = true { didSet { if worn, !oldValue { position.recentre() } } }
    // `--lean <right> <up> <back>` in centimetres (automated checks, no headset)
    static var pretended = SIMD3<Float>.zero
    // It has just been found out how the headset's position is to be read
    var onPositionFound: (() -> Void)?
    private var position = HeadPosition(axes: HeadAxes(saved: UserDefaults.standard.string(forKey: "headAxes")))
    private var slamStamp: UInt32?
    private var slamTime = 0.0, lastFollow = 0.0, lastSummary = 0.0

    var positionSummary: String {
        String(format: "%+.0f,%+.0f,%+.0fcm/%@", head.x * 100, head.y * 100, head.z * 100, position.axes.saved ?? "?")
    }

    // q: the head's orientation when the frame will be seen
    private func followHead(_ q: simd_quatf) {
        let now = CACurrentMediaTime()
        defer { lastFollow = now }
        var raw = [Float](repeating: 0, count: 4), place = [Float](repeating: 0, count: 3)
        var stamp: UInt32 = 0
        var age = 0.0
        guard psvr2_get_slam(&raw, &place, &stamp, &age) == 1 else { return }
        if stamp != slamStamp {
            if let last = slamStamp { slamTime += Double(Int32(bitPattern: stamp &- last)) * 1e-6 }
            slamStamp = stamp
            let known = position.axes.saved
            let turn = correction * simd_quatf(ix: -raw[2], iy: -raw[1], iz: raw[3], r: raw[0])
            position.report(raw: SIMD3(place[0], place[1], place[2]), orientation: turn.normalized.vector,
                            time: slamTime, worn: worn)
            let found = position.axes.saved
            if found != known {
                UserDefaults.standard.set(found, forKey: "headAxes")
                print("[head] axes of the position: \(known ?? "unknown") → \(found ?? "unknown"); \(position.axes.summary)")
                if known == nil, leaning { onPositionFound?() }
            } else if now - lastSummary > 30, worn {
                lastSummary = now
                print("[head] axes \(found ?? "unknown"); \(position.axes.summary)")
            }
        }
        // A pose is 23 ms old when it arrives
        let eyes = position.eyes(orientation: q.vector, ahead: age + 0.023 + Double(frameLookaheadS),
                                 dt: now - lastFollow, limit: leanLimit)
        head = leaning && worn ? recenter.act(eyes) : .zero
    }

    // Orientation in x-right, y-up, -z-forward space (Monado axes)
    private func currentOrientation() -> simd_quatf? {
        // SLAM updates at ~60 Hz, render at the panel rate (90/120 Hz): the C core integrates the
        // pose forward with IMU samples (2000 Hz) and extrapolates by the
        // output latency
        if predictionEnabled {
            var q = [Float](repeating: 0, count: 4)
            guard psvr2_get_predicted_quat(frameLookaheadS, &q) == 1 else { return nil }
            let mapped = simd_quatf(ix: q[1], iy: q[2], iz: q[3], r: q[0])
            return (correction * mapped).normalized
        }

        var q = [Float](repeating: 0, count: 4)
        var p = [Float](repeating: 0, count: 3)
        guard psvr2_get_pose(&q, &p) == 1 else { return nil }
        let mapped = simd_quatf(ix: -q[2], iy: -q[1], iz: q[3], r: q[0])
        return (correction * mapped).normalized
    }

    // Manual view adjustment (dragging the scene with the right button):
    // pitch only. Horizontal alignment is handled by recenter, and manual yaw
    // combined with pitch geometrically produces roll and "flying over the
    // pole" — so there is none.
    // The mouse sets the target; frames catch up smoothly via a slerp follower
    private var offsetTarget = simd_quatf(ix: 0, iy: 0, iz: 0, r: 1)
    private var offsetCurrent = simd_quatf(ix: 0, iy: 0, iz: 0, r: 1)
    private var manualPitch: Float = 0
    // How far above the horizon the view was at the last full recenter
    private(set) var gazePitch: Float = 0
    // The middle of the view, in the video's own space
    var sceneGaze: SIMD3<Float> { viewQuat.act(SIMD3<Float>(0, 0, -1)) }
    private var lastSmoothTime = CACurrentMediaTime()

    func requestRecenter() {
        didAutoRecenter = false
        manualPitch = 0
        offsetTarget = simd_quatf(ix: 0, iy: 0, iz: 0, r: 1)
        offsetCurrent = offsetTarget
    }

    // Full recenter (long Fn press): the video center goes exactly where the
    // gaze points right now, including head pitch. For watching while lying down
    func requestFullRecenter() {
        guard let q = currentOrientation() else {
            requestRecenter()
            return
        }
        let f = q.act(SIMD3<Float>(0, 0, -1))
        let yaw = atan2(-f.x, -f.z)
        recenter = simd_quatf(angle: -yaw, axis: SIMD3<Float>(0, 1, 0))
        didAutoRecenter = true
        // Compensate head pitch with a manual scene pitch
        position.recentre()
        gazePitch = asin(max(-1, min(1, f.y)))
        manualPitch = max(-1.4, min(1.4, -gazePitch))
        offsetTarget = simd_quatf(angle: manualPitch, axis: SIMD3<Float>(1, 0, 0))
        offsetCurrent = offsetTarget
    }

    func addManualRotation(dxPx: Double, dyPx: Double) {
        _ = dxPx // horizontal is intentionally ignored
        let sens: Float = 0.002 // rad per pixel (~0.11°)
        // Pitch limited to ~±80°
        manualPitch = max(-1.4, min(1.4, manualPitch + Float(dyPx) * sens))
        offsetTarget = simd_quatf(angle: manualPitch, axis: SIMD3<Float>(1, 0, 0))
    }

    private func smoothManual() {
        let now = CACurrentMediaTime()
        let dt = Float(min(0.1, now - lastSmoothTime))
        lastSmoothTime = now
        // Exponential follower, ~90 ms to target
        let alpha = 1 - expf(-dt * 12)
        offsetCurrent = simd_slerp(offsetCurrent, offsetTarget, alpha)
    }

    // Angular velocity in world (already recentered) space — for per-row
    // scanout correction in the shader
    private(set) var worldAngularVelocity = SIMD3<Float>(repeating: 0)

    // Last view pose — used to anchor the UI panel
    private(set) var viewQuat = simd_quatf(ix: 0, iy: 0, iz: 0, r: 1)

    // tilted: with the manual scene pitch. Around the flat screen the horizon
    // stays level; there the screen itself is moved (Renderer.moveScreen)
    func viewRotation(tilted: Bool = true) -> float4x4 {
        guard let q = currentOrientation() else {
            // No pose (not started yet, or the stream went stale): keep the
            // last view instead of jumping to identity
            connected = false
            if Self.pretended != .zero { head = Self.pretended }
            worldAngularVelocity = .zero
            return float4x4(viewQuat)
        }
        connected = true

        if !didAutoRecenter {
            // Remove yaw only, keeping the horizon
            let f = q.act(SIMD3<Float>(0, 0, -1))
            let yaw = atan2(-f.x, -f.z)
            recenter = simd_quatf(angle: -yaw, axis: SIMD3<Float>(0, 1, 0))
            didAutoRecenter = true
            position.recentre()
        }
        followHead(q)

        smoothManual()
        let view = tilted ? offsetCurrent * recenter * q : recenter * q
        viewQuat = view

        var gyro = [Float](repeating: 0, count: 3)
        var age: Double = 0
        if psvr2_get_motion(&gyro, &age) == 1 {
            // Gyro in body axes -> world axes of the current view
            worldAngularVelocity = view.act(SIMD3<Float>(gyro[0], gyro[1], gyro[2]))
        } else {
            worldAngularVelocity = .zero
        }

        return float4x4(view)
    }
}

// MARK: - Uniforms

struct Uniforms {
    var rot: float4x4
    var panelInv: float4x4 // world -> panel space (anchor at the moment it was shown)
    var calibL: SIMD4<Float>
    var calibR: SIMD4<Float>
    var p0: SIMD4<Float>
    var p1: SIMD4<Float> // gyro in world axes (xyz) + scanout duration, seconds
    var p2: SIMD4<Float> // chromatic, panel 0…1, cursor uv
    var p3: SIMD4<Float> // panel: center and half-sizes in tan space
    var p4: SIMD4<Float> // has video, full-range YUV (+ 2: 10 bits), BT.2020
    var p5: SIMD4<Float> // passthrough on, camera FOV (rad), brightness, camera mode
    var p6: SIMD4<Float> // camera convergence, eyes' outward turn (sine), mipmapped sphere video, cubic luma
    var p7: SIMD4<Float> // flat screen: half-sizes in tan units, eye disparity, background brightness
    var p8: SIMD4<Float> // subtitles: on, center (tan up), half-sizes in tan units
    var p9: SIMD4<Float> // web page cursor: on, uv; the Mac's screens: 1 flat … 2 bent
    var p10: SIMD4<Float> // flat screen's direction: cos/sin yaw, cos/sin pitch
    var p11: SIMD4<Float> // surroundings: forward, light from the screen, two eyes, brightness behind 180°
    var p12: SIMD4<Float> // clock: where, center, half width
    var p13: SIMD4<Float> // zoom: where the eye stands in the video's sphere
    var p14: SIMD4<Float> // where the head has moved to (metres), nearness of what stands around
    var p15: SIMD4<Float> // nearness of the flat screen, depth of the floor, sharpening, HDR
    var p16: SIMD4<Float> // where the head has moved to, from the panel
}

// MARK: - Video

final class VideoSource {
    let player: AVPlayer
    private var output: AVPlayerItemVideoOutput
    private var textureCache: CVMetalTextureCache?
    private(set) var textureY: MTLTexture?
    private(set) var textureCbCr: MTLTexture?
    // The CVMetalTexture wrappers (and the pixel buffer) behind the current
    // textures. They must stay alive until the GPU is done with the frame,
    // otherwise the buffer returns to the decoder's pool and may be rewritten
    // while still being sampled — the renderer holds them in its command
    // buffer completion handler
    private(set) var frameRefs: [AnyObject] = []
    private(set) var fullRange = false
    private(set) var tenBit = false
    private(set) var bt2020 = false
    private(set) var colours = VideoColours()
    private(set) var isBGRA = false
    private var endObserver: NSObjectProtocol?
    let source: MediaSource
    let subtitles: SubtitleController
    var onUnsupported: ((String) -> Void)?
    // The track is tagged hev1 (called on main); AppDelegate offers the retag
    var onHEV1: (() -> Void)?
    // Format hints found in the track: ProjectionKind, ViewPackingKind,
    // MV-HEVC stereo pair, frame width and height (called on main)
    var onFormatMetadata: ((String?, String?, Bool, Int, Int) -> Void)?
    private var loggedFormat = false
    private var noFrameSince = CACurrentMediaTime()
    private var gotAnyFrame = false
    // Not every file delivers frames in the requested format: if no frames
    // arrive, try the other variants in turn
    private var formatAttempt = 0

    private enum OutputRecipe {
        case attributes([String: Any]?)
        case settings([String: Any])
    }

    private static let yuvFormats: [OSType] = [
        kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange,
        kCVPixelFormatType_420YpCbCr10BiPlanarFullRange,
        kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
        kCVPixelFormatType_420YpCbCr8BiPlanarFullRange,
    ]

    private static let formatAttempts: [OutputRecipe] = [
        // Native YUV: a third of the memory, important for 8K
        .attributes([
            kCVPixelBufferPixelFormatTypeKey as String: yuvFormats,
            kCVPixelBufferMetalCompatibilityKey as String: true,
        ]),
        // MV-HEVC (Apple/DeoVR stereo video): without an explicit layer
        // request the decoder may not deliver frames at all
        .settings([
            kCVPixelBufferPixelFormatTypeKey as String: yuvFormats,
            kCVPixelBufferMetalCompatibilityKey as String: true,
            AVVideoDecompressionPropertiesKey: [
                kVTDecompressionPropertyKey_RequestedMVHEVCVideoLayerIDs as String: [0],
            ],
        ]),
        // 8-bit YUV only
        .attributes([
            kCVPixelBufferPixelFormatTypeKey as String:
                kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
            kCVPixelBufferMetalCompatibilityKey as String: true,
        ]),
        // Let the system decide
        .attributes([kCVPixelBufferMetalCompatibilityKey as String: true]),
        .attributes(nil),
    ]

    // asset: a prepared one when the bytes don't come straight from source.url
    // The item could not be opened (server error, unsupported file)
    var onFailed: (() -> Void)?
    private var statusObservation: NSKeyValueObservation?

    // Streams: shown while waiting for data
    var onBuffering: ((Bool) -> Void)?
    private var bufferingNotice = BufferingNotice()

    private var bufferingTimer: Timer?

    private func noteBuffering(waiting: Bool) {
        if let show = bufferingNotice.sample(waiting: waiting, now: CACurrentMediaTime()) {
            print("[stream] \(show ? "buffering…" : "playing again")")
            onBuffering?(show)
        }
    }

    // Continue from a saved position
    func resume(at seconds: Double) {
        seek(to: CMTime(seconds: seconds, preferredTimescale: 600))
    }

    // Held while a video is open: no App Nap or timer coalescing (both cost
    // frames), and the displays, the headset among them, don't go to sleep in
    // the middle of a film just because nobody touches the mouse
    private var wakeActivity: NSObjectProtocol?

    // Serves the asset's bytes when they need correcting (hev1)
    private var loader: RetagLoader?

    init(source: MediaSource, device: MTLDevice, asset: AVURLAsset? = nil, loader: RetagLoader? = nil) {
        self.loader = loader
        self.source = source
        let item = AVPlayerItem(asset: asset ?? AVURLAsset(url: source.url))
        // Without pitch correction, audio at rates ≠ 1× turns into a squeak
        item.audioTimePitchAlgorithm = .timeDomain
        output = Self.makeOutput(attempt: 0)
        item.add(output)
        subtitles = SubtitleController(item: item, sidecarsFor: source.isLocal ? source.url : nil)
        player = AVPlayer(playerItem: item)
        player.actionAtItemEnd = .pause
        CVMetalTextureCacheCreate(nil, nil, device, nil, &textureCache)

        // At end of file — stop and rewind to the start (no looping); "Play"
        // will start from the beginning
        describeTracks(item.asset)
        statusObservation = item.observe(\.status) { [weak self] item, _ in
            guard item.status == .failed else { return }
            let why = item.error?.localizedDescription ?? "unknown error"
            DispatchQueue.main.async {
                print("[video] cannot open: \(why)")
                self?.onFailed?()
            }
        }

        endObserver = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemDidPlayToEndTime, object: item, queue: .main
        ) { [weak self] _ in
            self?.player.seek(to: .zero, toleranceBefore: .zero, toleranceAfter: .zero)
            print("[player] end of file")
            if let self {
                ResumeStore.set(nil, for: self.source.persistenceKey) // watched to the end — restart
            }
        }

        // Save the position periodically so playback can resume there next time
        saveTimer = Timer.scheduledTimer(withTimeInterval: 10, repeats: true) { [weak self] _ in
            self?.savePosition()
        }

        if !source.isLocal {
            bufferingTimer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
                guard let self else { return }
                self.noteBuffering(waiting: self.player.timeControlStatus == .waitingToPlayAtSpecifiedRate)
            }
        }
        wakeActivity = ProcessInfo.processInfo.beginActivity(
            options: [.userInitiated, .latencyCritical, .idleDisplaySleepDisabled],
            reason: "Playing a video in the headset")
    }

    private var saveTimer: Timer?

    // Target of the seek still in flight: currentTime() doesn't move until a
    // seek lands (slow on 8K), so relative seeks add up from here
    private(set) var pendingSeek: CMTime?
    private var seekGeneration = 0

    func seek(to target: CMTime) {
        pendingSeek = target
        seekGeneration += 1
        let generation = seekGeneration
        player.seek(to: target, toleranceBefore: .zero, toleranceAfter: .positiveInfinity) { [weak self] _ in
            DispatchQueue.main.async {
                // A newer seek cancels this one — its target stays in charge
                guard let self, self.seekGeneration == generation else { return }
                self.pendingSeek = nil
            }
        }
    }

    func savePosition() {
        guard let item = player.currentItem, item.duration.isNumeric else { return }
        let t = player.currentTime().seconds
        let d = item.duration.seconds
        guard t.isFinite, d > 60 else { return } // don't remember short clips
        if t > 15 && t < d - 30 {
            ResumeStore.set(t, for: source.persistenceKey)
        } else if t >= d - 30 {
            ResumeStore.set(nil, for: source.persistenceKey)
        }
    }

    private func describeTracks(_ asset: AVAsset) {
        Task {
            guard let tracks = try? await asset.loadTracks(withMediaType: .video),
                  let track = tracks.first else {
                print("[video] No video track found")
                return
            }
            let size = (try? await track.load(.naturalSize)) ?? .zero
            let fps = (try? await track.load(.nominalFrameRate)) ?? 0
            let decodable = (try? await track.load(.isDecodable)) ?? false
            let playable = (try? await track.load(.isPlayable)) ?? false
            let formats = (try? await track.load(.formatDescriptions)) ?? []

            var codec = "?"
            var extra = ""
            var projectionKind: String?
            var viewPacking: String?
            var multiview = false
            if let desc = formats.first {
                let sub = CMFormatDescriptionGetMediaSubType(desc)
                codec = String(bytes: [
                    UInt8((sub >> 24) & 0xff), UInt8((sub >> 16) & 0xff),
                    UInt8((sub >> 8) & 0xff), UInt8(sub & 0xff),
                ], encoding: .ascii) ?? "?"

                if let exts = CMFormatDescriptionGetExtensions(desc) as? [String: Any] {
                    // Marker of multi-layer (stereo) HEVC
                    if exts.keys.contains(where: { $0.contains("Heroes") || $0.contains("MVHEVC") }) {
                        extra += ", MV-HEVC"
                    }
                    // Literal keys: the constants need macOS 14/15
                    projectionKind = exts["ProjectionKind"] as? String
                    viewPacking = exts["ViewPackingKind"] as? String
                    multiview = exts["HasLeftStereoEyeView"] as? Bool == true
                        && exts["HasRightStereoEyeView"] as? Bool == true
                    if let projectionKind {
                        extra += ", projection \(projectionKind)"
                    }
                    if let viewPacking {
                        extra += ", packing \(viewPacking)"
                    }
                }
                extra += ", layers: \(formats.count)"
            }
            await MainActor.run { [projectionKind, viewPacking, multiview] in
                self.onFormatMetadata?(projectionKind, viewPacking, multiview,
                                       Int(size.width), Int(size.height))
            }

            print("[video] Track: \(codec), \(Int(size.width))x\(Int(size.height)), "
                + "\(String(format: "%.0f", fps)) fps, "
                + "decodable: \(decodable ? "yes" : "NO"), "
                + "playable: \(playable ? "yes" : "NO")\(extra)")

            // hev1 keeps codec parameters inside the stream — AVFoundation
            // cannot decode that; remuxing to hvc1 (lossless) is needed
            let isHEV1 = codec == "hev1" // a let: the closure below must not capture the var
            if isHEV1 || !decodable {
                let hint = isHEV1
                    ? "hev1 format is not supported by macOS. Remux losslessly:"
                    : "Video track cannot be decoded. Remuxing may help:"
                print("[video] \(hint)")
                if self.source.isLocal {
                    print("[video]   ffmpeg -i \"\(self.source.url.path)\" -c copy -tag:v hvc1 fixed.mp4")
                }
                await MainActor.run {
                    if isHEV1, let onHEV1 = self.onHEV1 {
                        onHEV1()
                    } else {
                        self.onUnsupported?(isHEV1
                            ? "hev1 format not supported — remux needed (see log)"
                            : "Video cannot be decoded (see log)")
                    }
                }
            }
        }
    }

    // Explicit stop when replacing the file
    func stop() {
        statusObservation = nil
        savePosition()
        noteBuffering(waiting: false)
        bufferingTimer?.invalidate()
        bufferingTimer = nil
        if let wakeActivity {
            ProcessInfo.processInfo.endActivity(wakeActivity)
            self.wakeActivity = nil
        }
        saveTimer?.invalidate()
        saveTimer = nil
        player.pause()
        player.replaceCurrentItem(with: nil)
        loader?.invalidate()
        loader = nil
        if let endObserver {
            NotificationCenter.default.removeObserver(endObserver)
            self.endObserver = nil
        }
    }

    deinit {
        stop()
        // Diagnostics: if this line doesn't appear when switching files,
        // something is holding on to the old source
        print("[video] source released: \(source.displayName)")
    }

    func routeAudioToHeadset() {
        guard let device = HeadsetAudio.find() else { return }
        player.audioOutputDeviceUniqueID = device.uid
        print("[audio] Audio routed to headset: \(device.name)")
    }

    // The sound goes to the headset (routeAudioToHeadset)
    var playsInHeadset: Bool { player.audioOutputDeviceUniqueID != nil }

    private static func makeOutput(attempt: Int) -> AVPlayerItemVideoOutput {
        switch formatAttempts[attempt] {
        case .attributes(let attrs):
            if let attrs {
                return AVPlayerItemVideoOutput(pixelBufferAttributes: attrs)
            }
            return AVPlayerItemVideoOutput(outputSettings: nil)
        case .settings(let settings):
            return AVPlayerItemVideoOutput(outputSettings: settings)
        }
    }

    func updateTexture() {
        let t = output.itemTime(forHostTime: CACurrentMediaTime())
        // No hasNewPixelBuffer check: some files deliver frames without
        // reporting them via that flag
        guard let pb = output.copyPixelBuffer(forItemTime: t, itemTimeForDisplay: nil),
              let cache = textureCache else {
            retryOtherFormatIfNeeded()
            return
        }
        noFrameSince = CACurrentMediaTime()
        gotAnyFrame = true

        let format = CVPixelBufferGetPixelFormatType(pb)
        tenBit = format == kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange
            || format == kCVPixelFormatType_420YpCbCr10BiPlanarFullRange
        fullRange = format == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange
            || format == kCVPixelFormatType_420YpCbCr10BiPlanarFullRange

        if let matrix = CVBufferGetAttachment(pb, kCVImageBufferYCbCrMatrixKey, nil)?
            .takeUnretainedValue() as? NSString {
            bt2020 = matrix == (kCVImageBufferYCbCrMatrix_ITU_R_2020 as NSString)
        }
        colours = Self.colours(of: pb, bt2020: bt2020)

        if !loggedFormat {
            loggedFormat = true
            let fourCC = String(bytes: [
                UInt8((format >> 24) & 0xff), UInt8((format >> 16) & 0xff),
                UInt8((format >> 8) & 0xff), UInt8(format & 0xff),
            ], encoding: .ascii) ?? "?"
            print("[video] \(CVPixelBufferGetWidth(pb))x\(CVPixelBufferGetHeight(pb)) "
                + "\(fourCC), \(tenBit ? "10-bit" : "8-bit"), "
                + "\(fullRange ? "full" : "video") range, \(bt2020 ? "BT.2020" : "BT.709"), \(colours.label)")
        }

        // Non-planar frame (BGRA) — read as RGB, no YUV conversion needed
        isBGRA = CVPixelBufferGetPlaneCount(pb) == 0
        if isBGRA {
            if let (tex, ref) = makeTexture(pb, cache: cache, plane: 0, format: .bgra8Unorm) {
                textureY = tex
                textureCbCr = tex
                frameRefs = [pb, ref]
            }
            return
        }

        let yFormat: MTLPixelFormat = tenBit ? .r16Unorm : .r8Unorm
        let cbcrFormat: MTLPixelFormat = tenBit ? .rg16Unorm : .rg8Unorm

        // Both planes or neither: never mix planes of different frames
        if let (y, yRef) = makeTexture(pb, cache: cache, plane: 0, format: yFormat),
           let (cbcr, cbcrRef) = makeTexture(pb, cache: cache, plane: 1, format: cbcrFormat) {
            textureY = y
            textureCbCr = cbcr
            frameRefs = [pb, yRef, cbcrRef]
        }
    }

    private static func colours(of pb: CVPixelBuffer, bt2020: Bool) -> VideoColours {
        func tag(_ key: CFString) -> NSString? {
            CVBufferGetAttachment(pb, key, nil)?.takeUnretainedValue() as? NSString
        }
        var found = VideoColours()
        if let transfer = tag(kCVImageBufferTransferFunctionKey) {
            if transfer == (kCVImageBufferTransferFunction_ITU_R_2100_HLG as NSString) {
                found.light = .hlg
            } else if transfer == (kCVImageBufferTransferFunction_SMPTE_ST_2084_PQ as NSString) {
                found.light = .pq
            }
        }
        if let primaries = tag(kCVImageBufferColorPrimariesKey) {
            found.wide = primaries == (kCVImageBufferColorPrimaries_ITU_R_2020 as NSString)
        } else {
            found.wide = bt2020
        }
        return found
    }

    private func makeTexture(_ pb: CVPixelBuffer, cache: CVMetalTextureCache,
                             plane: Int, format: MTLPixelFormat) -> (MTLTexture, CVMetalTexture)? {
        let w = CVPixelBufferGetWidthOfPlane(pb, plane)
        let h = CVPixelBufferGetHeightOfPlane(pb, plane)
        var cvTex: CVMetalTexture?
        let res = CVMetalTextureCacheCreateTextureFromImage(
            nil, cache, pb, nil, format, w, h, plane, &cvTex)
        guard res == kCVReturnSuccess, let cvTex else {
            print("[video] failed to create texture for plane \(plane): code \(res)")
            return nil
        }
        guard let tex = CVMetalTextureGetTexture(cvTex) else { return nil }
        return (tex, cvTex)
    }

    // No frames — try the next pixel format
    private func retryOtherFormatIfNeeded() {
        if FrameWatchdog.waitingForData(isStream: !source.isLocal,
                                        isPlaying: player.timeControlStatus == .playing) {
            noFrameSince = CACurrentMediaTime()
            return
        }
        guard !gotAnyFrame, player.rate != 0,
              CACurrentMediaTime() - noFrameSince > 2,
              let item = player.currentItem else { return }
        noFrameSince = CACurrentMediaTime()

        guard formatAttempt + 1 < Self.formatAttempts.count else {
            print("[video] No frames arrive in any format. Status: "
                + "\(item.status.rawValue)"
                + (item.error.map { ", error: \($0.localizedDescription)" } ?? ""))
            gotAnyFrame = true // stop trying
            return
        }

        formatAttempt += 1
        item.remove(output)
        output = Self.makeOutput(attempt: formatAttempt)
        item.add(output)
        loggedFormat = false
        print("[video] No frames — switching to format #\(formatAttempt + 1)")
    }
}

// MARK: - Frame pacing

// Shared between the CVDisplayLink thread and the main thread
final class FramePacer {
    private let lock = NSLock()
    private var pending = false
    private var outputHostTime: UInt64 = 0
    private var firedAt = 0.0
    static let timebase: Double = {
        var info = mach_timebase_info_data_t()
        mach_timebase_info(&info)
        return Double(info.numer) / Double(info.denom) * 1e-9
    }()

    // Display link thread. true — no draw is queued yet, queue one
    func vsync(outputHostTime: UInt64) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        self.outputHostTime = outputHostTime
        if pending { return false }
        pending = true
        firedAt = CACurrentMediaTime()
        return true
    }

    // Main thread, right before drawing: the time (CACurrentMediaTime scale)
    // at which the display link expects the frame on screen, and how long the
    // main thread kept it waiting
    func takeOutputTime() -> (time: Double, waited: Double) {
        lock.lock()
        defer { lock.unlock() }
        pending = false
        return (Double(outputHostTime) * Self.timebase, CACurrentMediaTime() - firedAt)
    }
}

// MARK: - Renderer

final class Renderer: NSObject, MTKViewDelegate {
    let device: MTLDevice
    let queue: MTLCommandQueue
    let pipeline: MTLRenderPipelineState
    let lutBuffer: MTLBuffer
    let placeholderY: MTLTexture
    private(set) lazy var subtitleBitmap = SubtitleBitmap(device: device)
    let placeholderCbCr: MTLTexture
    let placeholderColours: MTLTexture
    // The surroundings and the clock
    let room: Room
    let tracker = HeadTracker()
    var video: VideoSource?
    // The web browser, while it is open. Never together with a video of our own
    var web: WebBrowser?
    // The Mac's own screens, while they are shown. Never together with either
    var desktop: DesktopMirror?
    // What the panel and the keys control; nil — nothing is playing
    var playing: PlaybackControls? {
        if let video { return video }
        return web?.state == .watching ? web : nil
    }
    var nowPlaying: String {
        if let video {
            return video.source.isLocal ? VideoName.plain(video.source.displayName) : video.source.displayName
        }
        return web?.title ?? ""
    }
    private var formatKey: String? { video?.source.persistenceKey ?? (web?.state == .watching ? web?.videoKey : nil) }
    // H key: retag the open file from hev1 to hvc1 (AppDelegate.fixHEV1)
    var onFixHEV1: (() -> Void)?
    // Every change made while a file is open (keys, Format menu) is a manual
    // choice: remembered per file unless it matches the automatic guess
    var config: PlaybackConfig {
        didSet {
            guard !loadingFormat, config != oldValue, let key = formatKey else { return }
            FormatStore.set(config == detection.config ? nil : config, for: key)
        }
    }
    private var loadingFormat = false
    // For the load path (remembered choice, track metadata): sets the format
    // without saving or forgetting anything in FormatStore
    func loadConfig(_ cfg: PlaybackConfig) {
        loadingFormat = true
        config = cfg
        loadingFormat = false
    }
    // What the file name and container metadata suggest for the open file
    var detection = PlaybackConfig.Detection()
    // Flat screen width as a view angle. A viewing preference rather than a
    // property of the file, so it is global, not part of PlaybackConfig
    // The default is a good cinema seat; 80° (the original's) fills the lenses
    // and reads as "zoomed in"
    static let defaultScreenWidthDeg: Float = 55
    var screenWidthDeg = UserDefaults.standard.object(forKey: "screenWidth") as? Float ?? defaultScreenWidthDeg {
        didSet {
            screenWidthDeg = max(20, min(140, screenWidthDeg))
            UserDefaults.standard.set(screenWidthDeg, forKey: "screenWidth")
        }
    }

    // Videos are sharpened as they are shown (0…1), files and web videos alike
    var sharpness = UserDefaults.standard.object(forKey: "sharpness") as? Float ?? 0.5 {
        didSet {
            sharpness = max(0, min(1, sharpness))
            UserDefaults.standard.set(sharpness, forKey: "sharpness")
        }
    }

    // How far away it stands. With its size this is all there is to a screen
    // in the open: see ScreenGeometry
    var screenDistance = UserDefaults.standard.object(forKey: "screenDistance") as? Float ?? ScreenGeometry.usual {
        didSet {
            screenDistance = max(ScreenGeometry.nearest, min(ScreenGeometry.farthest, screenDistance))
            UserDefaults.standard.set(screenDistance, forKey: "screenDistance")
        }
    }
    // Where it stands: radians, left and up from straight ahead. Up is
    // remembered, the side is for the moment (recentering brings it back)
    var screenYaw: Float = 0 {
        didSet { screenYaw = max(-.pi, min(.pi, screenYaw)) }
    }
    var screenPitch = UserDefaults.standard.object(forKey: "screenPitch") as? Float ?? 0 {
        didSet {
            screenPitch = max(-1.2, min(1.4, screenPitch))
            UserDefaults.standard.set(screenPitch, forKey: "screenPitch")
        }
    }
    // The picture follows those smoothly
    private var shownYaw: Float = 0
    private var shownPitch: Float?
    private var shownDistance: Float?
    private var shownEye = SIMD3<Float>.zero
    private var shownApart: Float = 0

    // A flat picture is up: a film or a web page (or nothing at all)
    var showsScreen: Bool { desktop != nil || showsPage || (playing != nil && config.projection == .flat) }

    func moveScreen(dx: Double, dy: Double) {
        screenYaw -= Float(dx) * 0.002
        if desktop == nil { screenPitch -= Float(dy) * 0.002 } else { deskPitch -= Float(dy) * 0.002 }
    }

    // MARK: The Mac's screens
    //
    // A monitor to work on wants another spot than a film: nearer, a little
    // below the eyes, and bent around the head

    // How wide, in degrees; until it is changed, what suits the screens
    var deskDegrees: Float {
        get { deskDegreesSet ?? desktop?.layout.usualDegrees ?? 90 }
        set {
            deskDegreesSet = max(DeskLayout.degrees.lowerBound, min(DeskLayout.degrees.upperBound, newValue))
            UserDefaults.standard.set(deskDegreesSet, forKey: "deskDegrees")
        }
    }
    private var deskDegreesSet = UserDefaults.standard.object(forKey: "deskDegrees") as? Float
    static let usualDeskDistance: Float = 1.5, usualDeskPitch: Float = -0.05
    var deskDistance = UserDefaults.standard.object(forKey: "deskDistance") as? Float ?? usualDeskDistance {
        didSet {
            deskDistance = max(ScreenGeometry.nearest, min(6, deskDistance))
            UserDefaults.standard.set(deskDistance, forKey: "deskDistance")
        }
    }
    var deskPitch = UserDefaults.standard.object(forKey: "deskPitch") as? Float ?? usualDeskPitch {
        didSet {
            deskPitch = max(-0.8, min(0.8, deskPitch))
            UserDefaults.standard.set(deskPitch, forKey: "deskPitch")
        }
    }
    // 0 flat … 1 around the head
    var deskBend = UserDefaults.standard.object(forKey: "deskBend") as? Float ?? 1 {
        didSet {
            deskBend = max(0, min(1, deskBend))
            UserDefaults.standard.set(deskBend, forKey: "deskBend")
        }
    }

    private func resetDesk() {
        deskDegreesSet = nil
        UserDefaults.standard.removeObject(forKey: "deskDegrees")
        (deskDistance, deskPitch, deskBend, screenYaw) = (Self.usualDeskDistance, Self.usualDeskPitch, 1, 0)
    }

    // Glides like the rest
    private var shownDesk: SIMD2<Float>? // degrees, bend

    // Steps of the wheel, + is nearer
    func changeDistance(steps: Int) {
        if desktop != nil {
            deskDistance *= powf(0.88, Float(steps))
            overlay?.showOSD(String(format: "Distance %.1f m", deskDistance))
        } else if showsScreen {
            screenDistance *= powf(0.88, Float(steps))
            overlay?.showOSD(String(format: "Distance %.1f m", screenDistance))
        } else if playing != nil {
            changeDepth(steps: -steps)
        }
    }

    // MARK: 180°/360° videos: zoom and 3D depth
    //
    // Something filmed too close makes the eyes cross. Zooming out makes it
    // smaller and eases the eyes in proportion; the depth turns the two pictures
    // apart, which helps more but turns the eyes outwards for the far background

    var zoom: Float {
        get { config.zoom }
        set {
            var wanted = SphereView.zoom(newValue, whole: config.projection.isWhole)
            // Easy to find again, and from there it can be aimed anew
            if abs(wanted - 1) < 0.03 { wanted = 1 }
            guard wanted != config.zoom else { return }
            var next = config
            if next.zoom == 1 {
                let gaze = tracker.sceneGaze
                next.zoomUp = asinf(max(-1, min(1, gaze.y)))
                next.zoomLeft = atan2f(-gaze.x, -gaze.z)
            }
            next.zoom = wanted
            if wanted == 1 { (next.zoomUp, next.zoomLeft) = (0, 0) }
            config = next
        }
    }

    func changeZoom(steps: Int) {
        guard playing != nil, !showsScreen else { return }
        // The wheel always stops at 100% on its way past
        let wanted = zoom * powf(1.07, Float(steps))
        zoom = (zoom - 1) * (wanted - 1) < 0 ? 1 : wanted
        overlay?.showOSD("Zoom \(Int((zoom * 100).rounded()))%")
        print("[player] zoom: \(Int((zoom * 100).rounded()))%")
    }

    // + is farther
    func changeDepth(steps: Int) {
        guard playing != nil, !showsPage else { return }
        guard config.stereo != .mono else {
            overlay?.showOSD("This video is 2D: no 3D depth")
            return
        }
        config.depth = SphereView.depth(steps: SphereView.steps(config.depth) + steps)
        let now = SphereView.steps(config.depth)
        overlay?.showOSD(now == 0 ? "3D depth as filmed" : now > 0 ? "3D farther +\(now)" : "3D closer \(now)")
        print("[player] 3D depth: \(now)")
    }

    // The wheel alone: the size of the screen; in a 180°/360° video the zoom
    func turnWheel(steps: Int) {
        if desktop != nil {
            deskDegrees += Float(steps) * 3
            overlay?.showOSD("Screen \(Int(deskDegrees))°")
        } else if showsPage {
            changePageSize(by: Float(steps) * 3)
        } else if showsScreen {
            changeScreenSize(by: Float(steps) * 3)
        } else {
            changeZoom(steps: steps)
        }
    }

    func recenter() {
        tracker.requestRecenter()
        screenYaw = 0
        print("[player] recenter")
    }

    func recenterFully() {
        tracker.requestFullRecenter()
        screenYaw = 0
        screenPitch = tracker.gazePitch
    }

    // A place comes with its own spot for the screen
    func settle(in place: Place) {
        screenYaw = 0
        screenPitch = place.screenHeight * .pi / 180
        if let width = place.screenWidth {
            screenWidthDeg = width
            screenDistance = ScreenGeometry.usual
        }
    }

    // MARK: Volume
    //
    // One volume for everything: the headset's own, as long as the sound goes
    // there; otherwise the video's

    private var headsetHasSound: Bool { video?.playsInHeadset ?? HeadsetAudio.isDefaultOutput }

    var volume: Float {
        if headsetHasSound, let volume = HeadsetAudio.volume { return volume }
        return video?.player.volume ?? Float(web?.pageVolume ?? 1)
    }

    func setVolume(_ wanted: Float) {
        let value = max(0, min(1, wanted))
        if headsetHasSound, HeadsetAudio.setVolume(value) {
            // Only one of the two should ever turn it down
            video?.player.volume = 1
            if value > 0 { web?.makeAudible() }
        } else if let player = video?.player {
            player.volume = value
            UserDefaults.standard.set(value, forKey: "volume")
        } else {
            web?.setPageVolume(Double(value))
        }
        overlay?.redrawSoon()
    }

    // The same for web pages: text wants a larger screen than a film
    static let defaultPageWidthDeg: Float = 70
    private(set) var pageWidthDeg = UserDefaults.standard.object(forKey: "pageWidth") as? Float ?? defaultPageWidthDeg

    func changePageSize(by delta: Float) {
        pageWidthDeg = max(30, min(130, pageWidthDeg + delta))
        UserDefaults.standard.set(pageWidthDeg, forKey: "pageWidth")
        overlay?.showOSD("Page \(Int(pageWidthDeg))°")
        print("[web] page size: \(Int(pageWidthDeg))°")
    }

    // The browser's video is up in VR, or another one started in it
    func webVideoShown() {
        guard let web, let shown = web.video else { return }
        detection = PlaybackConfig.detect(from: web.formatName)
        _ = detection.apply(projectionKind: nil, viewPacking: nil, multiview: false,
                            width: shown.width, height: shown.height)
        let remembered = FormatStore.config(for: web.videoKey)
        loadConfig(remembered ?? detection.config)
        playbackRate = 1
        HeadsetAudio.makeAudible()
        web.makeAudible()
        let coarse = WebFormat.isCoarse(shown, wrapped: config.projection != .flat)
        overlay?.showOSD(coarse ? "Only \(shown.width)×\(shown.height) — pick a higher quality on the page (Esc)"
                                : "\(formatSummary) — F shape, G 3D, Esc back", duration: coarse ? 6 : 4)
        print("[web] watching in VR: \(shown.width)×\(shown.height), \(config.projection.label), \(config.stereo.label)"
            + (remembered != nil ? " (remembered manual choice)" : ""))
    }

    // Undo everything done to the picture by hand: the format goes back to what
    // was detected (config.didSet forgets the saved one), the screen to its
    // usual size
    func resetPicture() {
        config = detection.config
        screenWidthDeg = room.place.screenWidth ?? Self.defaultScreenWidthDeg
        screenDistance = ScreenGeometry.usual
        screenYaw = 0
        screenPitch = room.place.screenHeight * .pi / 180
        overlay?.showOSD("Picture reset: \(formatSummary)")
        print("[player] picture reset: \(config.projection.label), \(config.stereo.label)")
    }

    // "Reset" on the Screen page: the screen alone, not the format
    func resetScreen() {
        if desktop != nil {
            resetDesk()
            return
        }
        if !showsScreen {
            zoom = 1
            config.depth = 0
            return
        }
        resetFlatScreen()
    }

    func resetFlatScreen() {
        screenDistance = ScreenGeometry.usual
        screenYaw = 0
        screenPitch = room.place.screenHeight * .pi / 180
        if showsPage {
            changePageSize(by: Self.defaultPageWidthDeg - pageWidthDeg)
        } else {
            screenWidthDeg = room.place.screenWidth ?? Self.defaultScreenWidthDeg
        }
    }

    var formatSummary: String { "\(config.projection.shortLabel) · \(config.stereo.shortLabel)" }

    func changeScreenSize(by delta: Float) {
        screenWidthDeg += delta
        overlay?.showOSD("Screen \(Int(screenWidthDeg))°")
        print("[player] screen size: \(Int(screenWidthDeg))°")
    }
    // Mipmapped copy of the current frame for the flat screen (see mipmappedVideo)
    private var mipY: MTLTexture?
    private var mipCbCr: MTLTexture?
    private weak var mipSource: MTLTexture?
    var calibration: [Float]
    var chromaticEnabled = true
    var scanlineEnabled = true
    // Catmull-Rom luma where the video is magnified (Y key to compare with bilinear)
    var cubicLuma = true
    // HDR and wide-colour videos (hdr.swift; U key to compare)
    var convertsColours = true
    private var madeTable: (colours: VideoColours, texture: MTLTexture?)?
    var overlay: UIOverlay!
    // Playback rate; reset to 1× when a new file is opened
    var playbackRate: Float = 1.0
    // View from the headset cameras (double Fn press or the B key)
    var passthrough: PassthroughSource?
    private var pausedByPassthrough = false
    // UI panel in tan space: center and half-sizes (2:1 aspect like the texture)
    // In tangents of the view angle; the size is UIOverlay's: a point is 1/1000
    let panelCenter = SIMD2<Float>(0, -0.03)
    let panelHalf = SIMD2(Float(Canvas.size.width), Float(Canvas.size.height)) / 2000
    // Panel anchor in world space: gaze direction (yaw+pitch, no roll)
    // at the moment it was shown
    private var panelAnchor = simd_quatf(ix: 0, iy: 0, iz: 0, r: 1)
    private var panelHead = SIMD3<Float>.zero // where the head was then
    // Panel scanout: 2040/2200 of the frame's rows per refresh period (from
    // the Monado driver). The headset runs at 120 or 90 Hz — the duration
    // follows the active display mode (see setPanelRate)
    private(set) var panelHz: Float = 120
    private(set) var scanoutDuration: Float = (1.0 / 120.0) * (2040.0 / 2200.0)

    func setPanelRate(hz: Double) {
        guard hz > 30, abs(Float(hz) - panelHz) > 0.5 else { return }
        panelHz = Float(hz)
        scanoutDuration = (1.0 / panelHz) * (2040.0 / 2200.0)
        // Default lookahead ≈ 1.2 frames: 10 ms at 120 Hz, 13.3 ms at 90 Hz
        tracker.extraLookaheadS = 1.2 / panelHz
        frames.period = 1 / Double(panelHz)
        print(String(format: "[display] panel mode %.0f Hz: scanout %.1f ms, lookahead %.1f ms",
            hz, scanoutDuration * 1000, tracker.extraLookaheadS * 1000))
    }

    // Diagnostics
    private var statFrames = 0
    private var statGpuTime = 0.0
    private var statLastReport = CACurrentMediaTime()
    // Main-thread cost of a frame, the longest gap between frames (hitches)
    // and the measured pose-to-scanout latency
    private var statCpuTime = 0.0
    private var statCpuMax = 0.0
    private var statGapMax = 0.0
    private var statLastDraw = 0.0
    private var statLatSum = 0.0
    private var statLatMin = 1e9
    private var statLatMax = 0.0
    private var statLatCount = 0
    private var statOutErrSum = 0.0
    private var statLookaheadSum = 0.0
    private var statMissed = 0
    // When the display link expects the frame being drawn to hit the screen
    var displayOutputTime = 0.0
    // How many refreshes after that time frames really appear, and what keeps it
    // at one: see pacing.swift. (Tried and rejected: maximumDrawableCount = 2 —
    // fps falls to ~100; refusing a second frame within one refresh — no gain.
    // Leaving out a frame at most every 10 s, as it was at first, is not enough
    // on a Mac mini: 32 ms from pose to display instead of 20, for 40 minutes)
    private lazy var frames = FrameQueue(period: 1 / Double(panelHz))
    private var lastPoseTime = 0.0
    private var lastPresentedTime = 0.0

    private var statWait = 0.0, statWaitMax = 0.0, statHeld = 0.0
    private var statLeftOut = 0, statWrong = 0

    func noteWait(_ seconds: Double) {
        statWait += seconds
        statWaitMax = max(statWaitMax, seconds)
    }

    var lookaheadDescription: String {
        if tracker.displayTimedLookahead {
            return String(format: "measured %.1f ms (bias %+.0f ms)",
                          poseLookahead(now: lastPoseTime) * 1000, tracker.lookaheadBiasS * 1000)
        }
        return String(format: "fixed %.0f ms", tracker.extraLookaheadS * 1000)
    }

    // Seconds from now to the middle of the scanout of the frame about to be
    // rendered (the shader's per-row correction is relative to mid-frame)
    private func poseLookahead(now: Double) -> Float {
        guard tracker.displayTimedLookahead, displayOutputTime > 0 else {
            return tracker.extraLookaheadS
        }
        let lookahead = frames.expected(named: displayOutputTime, now: now) - now + Double(scanoutDuration) / 2 + Double(tracker.lookaheadBiasS)
        return Float(max(0, min(0.08, lookahead)))
    }

    init(device: MTLDevice, config: PlaybackConfig, calibration: [Float]) throws {
        self.device = device
        self.config = config
        self.calibration = calibration
        queue = device.makeCommandQueue()!

        let lib = try device.makeLibrary(source: shaderSource, options: nil)
        let desc = MTLRenderPipelineDescriptor()
        desc.vertexFunction = lib.makeFunction(name: "vs_main")
        desc.fragmentFunction = lib.makeFunction(name: "fs_main")
        desc.colorAttachments[0].pixelFormat = .bgra8Unorm
        pipeline = try device.makeRenderPipelineState(descriptor: desc)

        lutBuffer = device.makeBuffer(
            bytes: psvr2_distortion_lut(), length: 1024 * 3 * 4, options: .storageModeShared)!

        let yDesc = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .r8Unorm, width: 2, height: 2, mipmapped: false)
        yDesc.usage = [.shaderRead]
        placeholderY = device.makeTexture(descriptor: yDesc)!
        var luma = [UInt8](repeating: 40, count: 4)
        placeholderY.replace(
            region: MTLRegionMake2D(0, 0, 2, 2), mipmapLevel: 0, withBytes: &luma, bytesPerRow: 2)

        let cDesc = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .rg8Unorm, width: 2, height: 2, mipmapped: false)
        cDesc.usage = [.shaderRead]
        placeholderCbCr = device.makeTexture(descriptor: cDesc)!
        var chroma = [UInt8](repeating: 128, count: 8)
        placeholderCbCr.replace(
            region: MTLRegionMake2D(0, 0, 2, 2), mipmapLevel: 0, withBytes: &chroma, bytesPerRow: 4)

        let tableDesc = MTLTextureDescriptor()
        tableDesc.textureType = .type3D
        tableDesc.pixelFormat = .rgba16Float
        tableDesc.usage = [.shaderRead]
        placeholderColours = device.makeTexture(descriptor: tableDesc)!

        room = Room(device: device)
        super.init()
    }

    private var lastFollow = 0.0

    // A video that stands still says why: it may have been paused by the page,
    // or before it was put in VR
    private var pausedSince: Double?
    private func notePause(at now: Double) {
        guard let playing, playing.isPaused, wornState, passthrough?.active != true else {
            if pausedSince != nil, playing != nil { overlay?.clearPause() }
            pausedSince = nil
            return
        }
        let since = pausedSince ?? now
        pausedSince = since
        // Not for the blink between two states
        if now - since > 0.3, now - since < 6 { overlay?.showPause() } else { overlay?.clearPause() }
    }

    private var lastButton = false
    private var buttonDownTime = 0.0
    private var buttonLongFired = false
    private var pendingSingleClick = false
    private var lastClickTime = 0.0
    // Auto-pause via the proximity sensor (headset on/off), debounced
    private var wornState = true
    var isWorn: Bool { proximityEnabled && wornState }
    private var lastProxRaw = true
    private var proxRawSince = CACurrentMediaTime()
    private var autoPaused = false
    // At startup the headset usually lies taken off, and the auto-recenter
    // from the first pose points anywhere. Once "off" is detected, repeat the
    // recenter on first wear so the scene and panel end up in front of the eyes
    private var wornRecenterArmed = false
    private var didWornRecenter = false
    private var reanchorPanel = false
    // Proximity logic (auto-pause, mouse capture, picker visibility) needs a
    // live USB session and the headset display. Without them the sensor reads
    // "not worn" forever: the preview would pause the video and hide the UI
    var proximityEnabled = true
    // Tracking-loss notice (USB unplugged mid-run)
    private var trackingWasOK = false
    private var trackingLostShown = false

    func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {}

    func setPlaybackRate(_ v: Float) {
        playbackRate = v
        if let playing, !playing.isPaused {
            playing.play(rate: v)
        }
        overlay?.showOSD(String(format: "Speed %g×", v))
        print(String(format: "[player] speed: %g×", v))
    }

    // Camera view: pause the video so nothing is missed
    func togglePassthrough() {
        guard let pt = passthrough, pt.available else {
            overlay?.showOSD("Cameras unavailable")
            return
        }
        if pt.active {
            pt.stop()
            if pausedByPassthrough {
                pausedByPassthrough = false
                playing?.play(rate: playbackRate)
            }
            return
        }
        guard pt.start() else {
            overlay?.showOSD("Cameras failed to start (see log)")
            return
        }
        if let playing, !playing.isPaused {
            playing.pause()
            pausedByPassthrough = true
        }
        // No OSD or panel over the cameras: a clear view of the room
        overlay?.hide()
        overlay?.clearOSD()
    }

    // Stop: close the file (position is saved) and return to the file list
    // The browser with its page up (not a video of it in VR)
    private var showsPage: Bool { desktop == nil && video == nil && web?.state == .page && web?.texture != nil }
    // The frame being shown: our own video's, or the browser's picture
    private var sourceTexture: MTLTexture? { desktop != nil ? desktop?.texture : video != nil ? video?.textureY : web?.texture }

    // Flat screen geometry for the shader (Uniforms.p7): half-sizes in tan
    // units from the width angle and the eye picture aspect, disparity,
    // surround brightness (0 — black while the panorama is not loaded yet)
    private func flatScreenParams(_ flat: Bool) -> SIMD4<Float> {
        guard flat else { return SIMD4(1, 1, 0, 0) }
        let light = room.light(around: sourceTexture != nil)
        guard sourceTexture != nil else { return SIMD4(0, 0, 0, light) } // surroundings only
        if let desktop {
            let half = desktop.layout.halfSize(degrees: shownDesk?.x ?? deskDegrees)
            return SIMD4(half.x, half.y, ScreenGeometry.eyeShift(distance: shownDistance ?? deskDistance, film3D: false), light)
        }
        let page = showsPage
        let aspect = PlaybackConfig.flatAspect(
            width: sourceTexture?.width ?? 0, height: sourceTexture?.height ?? 0,
            stereo: page ? .mono : config.stereo)
        let distance = shownDistance ?? screenDistance
        let halfW = ScreenGeometry.halfWidth(sizeDeg: page ? pageWidthDeg : screenWidthDeg, distance: distance)
        return SIMD4(halfW, halfW / aspect,
                     ScreenGeometry.eyeShift(distance: distance, film3D: !page && config.stereo != .mono), light)
    }

    // The screen glides to where it was put
    private func followScreen(dt: Float) {
        let step = 1 - expf(-max(0, min(0.1, dt)) * 14)
        shownYaw += (screenYaw - shownYaw) * step
        let pitch = desktop == nil ? screenPitch : deskPitch, distance = desktop == nil ? screenDistance : deskDistance
        shownPitch = (shownPitch ?? pitch) + (pitch - (shownPitch ?? pitch)) * step
        shownDistance = (shownDistance ?? distance) + (distance - (shownDistance ?? distance)) * step
        if desktop?.texture != nil {
            let wanted = SIMD2(deskDegrees, deskBend)
            shownDesk = (shownDesk ?? wanted) + (wanted - (shownDesk ?? wanted)) * step
        } else {
            shownDesk = nil
        }
        let eye = SphereView.eye(zoom: SphereView.zoom(config.zoom, whole: config.projection.isWhole),
                                 up: config.zoomUp, left: config.zoomLeft)
        shownEye = simd_distance(eye, shownEye) < 1e-4 ? eye : shownEye + (eye - shownEye) * step
        let apart = config.stereo == .mono ? 0 : config.depth * .pi
        shownApart = abs(apart - shownApart) < 1e-5 ? apart : shownApart + (apart - shownApart) * step
    }

    // The clock's place (Uniforms.p12): above the right end of the screen, high
    // up in a 180°/360° video, or in the corner of the view
    private func clockParams(flat: SIMD4<Float>) -> SIMD4<Float> {
        guard room.clockTexture != nil, !(passthrough?.active ?? false) else { return .zero }
        let halfW: Float = 0.1, halfH = halfW * Float(ClockBitmap.height) / Float(ClockBitmap.width)
        switch room.clock {
        case .off: return .zero
        case .view: return SIMD4(2, 0.4, 0.42, halfW * 0.85)
        case .screen:
            guard desktop == nil else { return .zero } // the Mac has its own
            guard flat.x > 0 else { return SIMD4(1, 0, 0.72, halfW) }
            return SIMD4(1, max(0, flat.x - halfW), flat.y + halfH + 0.03, halfW)
        }
    }

    // Subtitle plate (Uniforms.p8) and its texture for this frame. The plate
    // sits in the lower part of the flat screen; for 180°/360° video — about
    // 23° below the horizon
    private func subtitleParams(flat: Bool) -> (params: SIMD4<Float>, texture: MTLTexture?) {
        let off = (params: SIMD4<Float>(0, 0, 1, 1), texture: MTLTexture?.none)
        var text: String?
        if let v = video, v.subtitles.selected != nil, !(passthrough?.active ?? false) {
            text = v.subtitles.currentText(at: v.player.currentTime().seconds)
        }
        subtitleBitmap.update(text: text)
        guard let tex = subtitleBitmap.texture else { return off }
        var halfW: Float = 0.46
        let flatP7 = flat ? flatScreenParams(true) : nil
        if let p7 = flatP7 { halfW = min(halfW, p7.x * 0.95) }
        let halfH = halfW * Float(SubtitleBitmap.height) / Float(SubtitleBitmap.width)
        let centerY = flatP7.map { -$0.y + halfH + 0.04 } ?? -0.42
        return (SIMD4(1, centerY, halfW, halfH), tex)
    }

    // On the flat screen a 1080p…4K frame is squeezed into a few hundred to
    // ~1500 panel pixels, and bilinear sampling of the decoder's texture
    // shimmers. Each new frame is copied into a mipmapped texture (a blit
    // before the render pass, same command buffer) and the shader picks the
    // level from the pixel footprint. Returns nil until the first frame
    private func mipmappedVideo(_ cmd: MTLCommandBuffer) -> (y: MTLTexture, cbcr: MTLTexture)? {
        guard let v = video, let srcY = v.textureY, let srcCbCr = v.textureCbCr else { return nil }
        func fitted(_ tex: MTLTexture?, like src: MTLTexture) -> MTLTexture? {
            if let tex, tex.width == src.width, tex.height == src.height,
               tex.pixelFormat == src.pixelFormat {
                return tex
            }
            let d = MTLTextureDescriptor.texture2DDescriptor(
                pixelFormat: src.pixelFormat, width: src.width, height: src.height, mipmapped: true)
            d.usage = [.shaderRead]
            d.storageMode = .private
            return device.makeTexture(descriptor: d)
        }
        // BGRA frames are a single texture bound to both slots
        let bgra = srcY === srcCbCr
        guard let dstY = fitted(mipY, like: srcY),
              let dstCbCr = bgra ? dstY : fitted(mipCbCr, like: srcCbCr) else { return nil }
        if dstY !== mipY || dstCbCr !== mipCbCr {
            mipSource = nil // new textures: copy even if the frame is the same
        }
        mipY = dstY
        mipCbCr = dstCbCr
        if mipSource !== srcY, let blit = cmd.makeBlitCommandEncoder() {
            mipSource = srcY
            for (src, dst) in bgra ? [(srcY, dstY)] : [(srcY, dstY), (srcCbCr, dstCbCr)] {
                blit.copy(from: src, sourceSlice: 0, sourceLevel: 0,
                          sourceOrigin: MTLOrigin(x: 0, y: 0, z: 0),
                          sourceSize: MTLSize(width: src.width, height: src.height, depth: 1),
                          to: dst, destinationSlice: 0, destinationLevel: 0,
                          destinationOrigin: MTLOrigin(x: 0, y: 0, z: 0))
                blit.generateMipmaps(for: dst)
            }
            blit.endEncoding()
        }
        return (dstY, dstCbCr)
    }

    // The table for an HDR or wide-colour video, made once for its kind (hdr.swift);
    // nil for an ordinary one
    private func colourTable() -> MTLTexture? {
        guard convertsColours, let colours = video?.colours, !colours.isOrdinary else { return nil }
        if let made = madeTable, made.colours == colours { return made.texture }
        let size = VideoColours.tableSize, texel = 4 * MemoryLayout<Float16>.stride
        let d = MTLTextureDescriptor()
        d.textureType = .type3D
        d.pixelFormat = .rgba16Float
        d.width = size
        d.height = size
        d.depth = size
        d.usage = [.shaderRead]
        let texture = device.makeTexture(descriptor: d)
        colours.table().withUnsafeBytes { bytes in
            texture?.replace(region: MTLRegionMake3D(0, 0, 0, size, size, size), mipmapLevel: 0, slice: 0,
                             withBytes: bytes.baseAddress!, bytesPerRow: size * texel,
                             bytesPerImage: size * size * texel)
        }
        madeTable = (colours, texture)
        print("[video] \(colours.label): converted")
        return texture
    }

    // 180°/360° video denser than the panel (8K) shimmers with plain bilinear
    // sampling, so it goes through the mipmapped copy too. ~17+ source pixels
    // per degree against the panel's ~20 (more toward the lens edge, where
    // each panel pixel covers more of the picture) is the point where it pays
    // for the per-frame blit. Lower-res sources are magnified: no mips there
    private func sphereNeedsMip() -> Bool {
        guard let y = sourceTexture, config.projection != .flat else { return false }
        let enough = 17 * min(1, config.zoom) // zoomed out, the same picture is packed closer
        var eyeW = Float(y.width)
        var eyeH = Float(y.height)
        if config.stereo == .sbs { eyeW *= 0.5 } else if config.stereo == .tb { eyeH *= 0.5 }
        if config.projection == .cube {
            // faces of a quarter turn, on their side when there are two eyes
            let face = config.stereo == .sbs ? min(eyeW / 2, eyeH / 3) : min(eyeW / 3, eyeH / 2)
            return face / 90 >= enough
        }
        let degrees: Float
        let texels: Float
        switch config.projection {
        case .equirect360: degrees = 360; texels = eyeW
        case .equirect180: degrees = 180; texels = eyeW
        default: degrees = max(config.fisheyeFovDeg, 1); texels = min(eyeW, eyeH)
        }
        return texels / degrees >= enough
    }

    func stopVideo() {
        if video == nil, web?.state == .watching {
            web?.showPage()
            return
        }
        guard let v = video else { return }
        v.savePosition()
        v.stop()
        video = nil
        autoPaused = false
        pausedByPassthrough = false
        print("[player] stop — file closed")
        // Back to where the video was picked from
        if v.source.isLocal {
            overlay?.openPicker()
        } else {
            overlay?.openSites()
        }
    }

    // Anchor the panel in front of the current gaze (keeping the horizon)
    func anchorPanel() {
        let f = tracker.viewQuat.act(SIMD3<Float>(0, 0, -1))
        let yaw = atan2(-f.x, -f.z)
        let pitch = asin(max(-1, min(1, f.y)))
        panelAnchor = simd_quatf(angle: yaw, axis: SIMD3<Float>(0, 1, 0))
            * simd_quatf(angle: pitch, axis: SIMD3<Float>(1, 0, 0))
        panelHead = tracker.head
    }

    private func updateProximity() {
        guard proximityEnabled else { return }
        var prox: Int32 = 0
        var ipd: Int32 = 0
        psvr2_get_status(&prox, &ipd)
        let raw = prox == 1

        let now = CACurrentMediaTime()
        if raw != lastProxRaw {
            lastProxRaw = raw
            proxRawSince = now
        }

        // First wear after starting with the headset off — recenter
        if !didWornRecenter {
            if !raw {
                wornRecenterArmed = true
            } else if wornRecenterArmed && now - proxRawSince > 0.4 {
                didWornRecenter = true
                recenter()
                reanchorPanel = true
                print("[player] headset on — scene and panel aligned to gaze")
            }
        }

        // A state is accepted after 0.4 s of stability
        guard raw != wornState, now - proxRawSince > 0.4 else { return }
        wornState = raw
        tracker.worn = raw
        // The player needs the mouse only while the headset is worn: take it
        // off and the cursor is free — no alt-tabbing just for the mouse
        overlay?.setWorn(wornState)
        web?.setInHeadset(wornState)
        desktop?.setWorn(wornState)

        guard let playing else { return }
        if !wornState {
            if !playing.isPaused {
                playing.pause()
                autoPaused = true
                print("[player] headset off — pausing")
            }
        } else if autoPaused {
            playing.play(rate: playbackRate)
            autoPaused = false
            print("[player] headset on — resuming")
        }
    }

    func draw(in view: MTKView) {
        let drawStart = CACurrentMediaTime()
        if frames.shouldSkip(at: drawStart) {
            statLeftOut += 1
            return
        }
        if statLastDraw > 0 {
            statGapMax = max(statGapMax, drawStart - statLastDraw)
        }
        statLastDraw = drawStart

        // Fn button on the headset: single press — recenter (horizon kept),
        // double — camera view and back, long (>0.8 s) — video center exactly
        // along the gaze direction
        let button = psvr2_get_button() == 1
        let nowBtn = CACurrentMediaTime()
        if button && !lastButton {
            buttonDownTime = nowBtn
            buttonLongFired = false
        }
        if button && !buttonLongFired && nowBtn - buttonDownTime > 0.8 {
            buttonLongFired = true
            pendingSingleClick = false
            recenterFully()
            overlay?.showOSD("Centered on gaze direction")
            print("[player] full recenter (long headset button press)")
        }
        if !button && lastButton && !buttonLongFired {
            if pendingSingleClick && nowBtn - lastClickTime < 0.45 {
                pendingSingleClick = false // second click — double press
                togglePassthrough()
                print("[player] camera view (double headset button press)")
            } else {
                pendingSingleClick = true
                lastClickTime = nowBtn
            }
        }
        // A single press fires once a pair can no longer happen. Over the Mac's
        // screens the mouse is the Mac's, so there it is the way to the panel
        if pendingSingleClick && nowBtn - lastClickTime > 0.45 {
            pendingSingleClick = false
            if desktop != nil { overlay?.togglePanel() } else { recenter() }
        }
        lastButton = button

        updateProximity()

        followScreen(dt: Float(drawStart - lastFollow))
        lastFollow = drawStart
        notePause(at: drawStart)
        room.update()
        overlay?.tick()
        video?.updateTexture()
        web?.update()
        passthrough?.update()

        // currentDrawable blocks while all drawables are in flight — the pose
        // is sampled only after it
        let asked = CACurrentMediaTime()
        guard let drawable = view.currentDrawable,
              let rpd = view.currentRenderPassDescriptor,
              let cmd = queue.makeCommandBuffer() else { return }
        statHeld += CACurrentMediaTime() - asked
        // The browser's picture has room for its own smaller copies
        let webTexture = video == nil && desktop == nil ? web?.texture : nil
        desktop?.update(cmd)
        let deskTexture = desktop?.texture
        // With nothing open the flat mode shows just the surroundings
        let desk = desktop != nil, page = showsPage || desk
        let open = video?.textureY != nil || webTexture != nil || deskTexture != nil
        let flat = page || !open || config.projection == .flat
        let panelShown = (overlay?.displayVisible ?? false) && NSEvent.pressedMouseButtons & 0x2 == 0
        // (the smaller copies also make what is behind the panel's glass blurred)
        let sphereMip = !flat && (panelShown || sphereNeedsMip())
        if webTexture != nil, flat || sphereMip {
            web?.makeMipmaps(cmd)
        }
        let flatFrame = (deskTexture ?? webTexture).map { (y: $0, cbcr: $0) } ?? (flat || sphereMip ? mipmappedVideo(cmd) : nil)
        if !flat && !sphereMip {
            mipY = nil
            mipCbCr = nil
            mipSource = nil
        }
        guard let enc = cmd.makeRenderCommandEncoder(descriptor: rpd) else { return }

        let poseTime = CACurrentMediaTime()
        lastPoseTime = poseTime
        tracker.frameLookaheadS = poseLookahead(now: poseTime)
        tracker.leanLimit = min(0.6, 0.45 * (shownDistance ?? screenDistance))
        statLookaheadSum += Double(tracker.frameLookaheadS)
        let rot = tracker.viewRotation(tilted: !flat)
        // Anchor the panel after recenter is applied (viewQuat is already fresh)
        if reanchorPanel {
            reanchorPanel = false
            anchorPanel()
        }
        let gyroW = scanlineEnabled ? tracker.worldAngularVelocity : .zero

        if tracker.connected != trackingWasOK {
            trackingWasOK = tracker.connected
            if tracker.connected {
                if trackingLostShown {
                    trackingLostShown = false
                    overlay?.showOSD("Head tracking restored")
                }
                print("[usb] tracking: poses are coming in")
            } else {
                // Stays until tracking recovers (AppDelegate.checkUSBLink
                // reconnects once the cable is back) or something else
                // replaces it: the view is frozen and the user needs to know why
                trackingLostShown = true
                overlay?.showOSD("Head tracking lost — check the headset USB cable",
                                 duration: 3600)
                print("[usb] !!! tracking lost: no SLAM poses (USB unplugged?)")
            }
        }

        // The panel is fixed in the world; a lone OSD toast is glued to the
        // gaze (panelInv * rot = I). If the panel drifts more than ~70° out
        // of view, move it to the current gaze
        let panelInv: float4x4
        if overlay?.active == true {
            let gaze = tracker.viewQuat.act(SIMD3<Float>(0, 0, -1))
            if simd_dot(gaze, panelAnchor.act(SIMD3<Float>(0, 0, -1))) < 0.35 {
                anchorPanel()
            }
            panelInv = float4x4(panelAnchor.inverse)
        } else {
            panelInv = rot.transpose
        }

        let arrival = overlay?.arrival ?? 1
        let screen = flatScreenParams(flat)
        let subtitle = subtitleParams(flat: flat && open)
        let colours = colourTable()
        var yuvKind: Float = 0
        if let video {
            if video.fullRange { yuvKind += 1 }
            if video.tenBit { yuvKind += 2 }
        }
        var uni = Uniforms(
            rot: rot,
            panelInv: panelInv,
            calibL: SIMD4(calibration[0], calibration[1], calibration[4], calibration[5]),
            calibR: SIMD4(calibration[2], calibration[3], calibration[6], calibration[7]),
            p0: SIMD4(
                Float((flat ? .flat : config.projection).rawValue),
                Float((page || !open ? .mono : config.stereo).rawValue),
                config.fisheyeFovDeg * .pi / 180,
                page || !open ? 1 : config.flipV),
            p1: SIMD4(gyroW.x, gyroW.y, gyroW.z, scanoutDuration),
            p2: SIMD4(
                chromaticEnabled ? 1 : 0,
                // While RMB is held (scene rotation), hide the panel and cursor
                panelShown ? arrival : 0,
                // Show the cursor only with the panel (not with a lone OSD toast)
                Float((overlay?.active ?? false) ? overlay!.cursorU : -10),
                Float((overlay?.active ?? false) ? overlay!.cursorV : -10)),
            // It comes up a little as well as fading in
            p3: SIMD4(panelCenter.x, panelCenter.y, panelHalf.x * (0.94 + 0.06 * arrival), panelHalf.y * (0.94 + 0.06 * arrival)),
            p4: SIMD4(
                open ? 1 : 0,
                yuvKind,
                (video?.bt2020 ?? false) ? 1 : 0,
                video?.isBGRA ?? false || webTexture != nil || desk ? 1 : 0),
            p5: SIMD4(
                (passthrough?.gotFrame ?? false) ? 1 : 0,
                (passthrough?.fovDeg ?? 150) * .pi / 180,
                passthrough?.brightness ?? 1.6,
                Float(passthrough?.source.rawValue ?? 0)),
            p6: SIMD4(passthrough?.convergence ?? 0, page || !open ? 0 : flat ? config.depth : sinf(shownApart),
                      sphereMip ? 1 : 0, cubicLuma ? 1 : 0),
            p7: screen,
            p8: subtitle.params,
            p9: desk ? SIMD4(0, 0, 0, deskTexture == nil ? 0 : 1 + (shownDesk?.y ?? deskBend))
                : page && overlay?.pageWithMouse != nil ? SIMD4(1, web!.cursorUV.x, web!.cursorUV.y, 0) : .zero,
            p10: SIMD4(cosf(shownYaw), sinf(shownYaw), cosf(shownPitch ?? 0), sinf(shownPitch ?? 0)),
            p11: SIMD4(room.forward, open && !desk ? room.shine : 0, room.place.isOurs ? 1 : 0, flat ? 0 : room.lightBehindVideo),
            p12: clockParams(flat: flat ? screen : .zero),
            p13: SIMD4(flat || !open ? .zero : shownEye, 0),
            // A 180°/360° video has no distances to move against
            p14: SIMD4(flat ? tracker.head : .zero, room.place.reach > 0 ? 1 / room.place.reach : 0),
            p15: SIMD4(1 / (shownDistance ?? screenDistance), room.place.floor, page ? 0 : sharpness, colours == nil ? 0 : 1),
            p16: SIMD4(overlay?.active == true ? panelAnchor.inverse.act(tracker.head - panelHead) / 1.5 : .zero, 0))

        enc.setRenderPipelineState(pipeline)
        enc.setFragmentBytes(&uni, length: MemoryLayout<Uniforms>.stride, index: 0)
        enc.setFragmentBuffer(lutBuffer, offset: 0, index: 1)
        enc.setFragmentTexture(flatFrame?.y ?? video?.textureY ?? placeholderY, index: 0)
        enc.setFragmentTexture(overlay?.texture ?? placeholderY, index: 1)
        enc.setFragmentTexture(flatFrame?.cbcr ?? video?.textureCbCr ?? placeholderCbCr, index: 2)
        enc.setFragmentTexture(passthrough?.textureL ?? placeholderY, index: 3)
        enc.setFragmentTexture(passthrough?.textureR ?? placeholderY, index: 4)
        enc.setFragmentTexture(room.texture ?? placeholderY, index: 5)
        enc.setFragmentTexture(subtitle.texture ?? placeholderY, index: 6)
        enc.setFragmentTexture(room.clockTexture ?? placeholderY, index: 7)
        enc.setFragmentTexture(colours ?? placeholderColours, index: 8)
        enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
        enc.endEncoding()
        // Ground truth for the pose lookahead: when the frame really hit the
        // screen, relative to the pose sample and to the display link's estimate
        let expectedOutput = displayOutputTime
        let expectedTime = frames.expected(named: expectedOutput, now: poseTime)
        let frame = expectedOutput > 0 ? frames.drew(named: expectedOutput, now: poseTime) : -1
        drawable.addPresentedHandler { [weak self] d in
            let presented = d.presentedTime
            guard presented > 0 else { return } // dropped
            DispatchQueue.main.async {
                guard let self else { return }
                let latency = presented - poseTime
                self.statLatSum += latency
                self.statLatMin = min(self.statLatMin, latency)
                self.statLatMax = max(self.statLatMax, latency)
                self.statOutErrSum += presented - expectedOutput
                self.statLatCount += 1
                // Vsyncs that showed no new frame (what the eye sees as judder)
                if self.lastPresentedTime > 0 {
                    let intervals = ((presented - self.lastPresentedTime) * Double(self.panelHz)).rounded()
                    self.statMissed += max(0, Int(intervals) - 1)
                }
                self.lastPresentedTime = presented
                if expectedOutput > 0 {
                    if abs(presented - expectedTime) * Double(self.panelHz) > 0.5 { self.statWrong += 1 }
                    self.frames.seen(frame, at: presented, now: CACurrentMediaTime())
                }
            }
        }
        cmd.present(drawable)
        // Video frame buffers must outlive the GPU work that samples them
        let frameRefs = video?.frameRefs ?? []
        cmd.addCompletedHandler { [weak self] buf in
            withExtendedLifetime(frameRefs) {}
            guard let self else { return }
            DispatchQueue.main.async {
                self.statGpuTime += buf.gpuEndTime - buf.gpuStartTime
            }
        }
        cmd.commit()

        statFrames += 1
        let now = CACurrentMediaTime()
        statCpuTime += now - drawStart
        statCpuMax = max(statCpuMax, now - drawStart)
        if now - statLastReport >= 2.0 {
            let fps = Double(statFrames) / (now - statLastReport)
            let n = Double(max(statFrames, 1))
            let lat = Double(max(statLatCount, 1))
            // cpu: main-thread time per frame avg/max; gap: longest interval
            // between frames; lat: pose sample -> scanout start avg (min..max);
            // out: presented time minus the display link's output time;
            // look: pose lookahead used (to mid-scanout, so ≈ lat + scanout/2);
            // miss: vsyncs without a new frame (visible judder); held: waiting
            // for the display to hand out a picture to draw into; main: how long
            // the main thread kept a frame waiting avg/max; stall: how often that
            // cost a frame; left: frames left out to shorten the queue; wrong:
            // frames seen at another moment than the one they were drawn for;
            // head: where it has moved to, and the axes it was read with
            print(String(format: "[stat] fps=%.1f gpu=%.2fms cpu=%.2f/%.1fms gap=%.1fms "
                + "lat=%.1f(%.1f..%.1f)ms out=%+.1fms look=%.1fms miss=%d mem=%.0fMB "
                + "held=%.1fms main=%.1f/%.1fms stall=%d left=%d wrong=%d head=%@%@",
                fps, statGpuTime / n * 1000, statCpuTime / n * 1000, statCpuMax * 1000,
                statGapMax * 1000, statLatSum / lat * 1000,
                (statLatCount > 0 ? statLatMin : 0) * 1000, statLatMax * 1000,
                statOutErrSum / lat * 1000, statLookaheadSum / n * 1000,
                statMissed, Self.memoryFootprintMB(),
                statHeld / n * 1000, statWait / n * 1000, statWaitMax * 1000,
                frames.takeStallCount(), statLeftOut, statWrong, tracker.positionSummary,
                desktop?.summary(seconds: now - statLastReport) ?? ""))
            statHeld = 0
            statWait = 0
            statWaitMax = 0
            statLeftOut = 0
            statWrong = 0
            statLookaheadSum = 0
            statMissed = 0
            statFrames = 0
            statGpuTime = 0
            statCpuTime = 0
            statCpuMax = 0
            statGapMax = 0
            statLatSum = 0
            statLatMin = 1e9
            statLatMax = 0
            statLatCount = 0
            statOutErrSum = 0
            statLastReport = now
        }
    }

    // Physical memory of the process — for spotting leaks in the log
    private static func memoryFootprintMB() -> Double {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(
            MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<Int32>.size)
        let kr = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        return kr == KERN_SUCCESS ? Double(info.phys_footprint) / 1048576 : 0
    }
}

// MARK: - Window and keyboard

final class PlayerView: MTKView {
    var renderer: Renderer?

    override var acceptsFirstResponder: Bool { true }
    // Clicks on the non-key headset window (the key window is the remote on the monitor)
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func keyDown(with event: NSEvent) {
        guard let r = renderer else { return }
        // Out of a web page's video first; quitting is another press
        if event.keyCode == 53, r.video == nil, r.web?.state == .watching {
            r.stopVideo()
            return
        }
        // Over the Mac's screens the keys are for the Mac; the panel has but these
        if r.desktop != nil {
            switch event.keyCode {
            case 53: _ = r.overlay?.escape()
            case 15: r.recenter()
            case 25, 29: break
            default: return
            }
            if event.keyCode != 25 && event.keyCode != 29 { return }
        }
        switch event.keyCode {
        case 53 where r.overlay?.escape() == true: break
        case 12, 53: // Q, Esc
            print("[player] quit")
            NSApp.terminate(nil) // cleanup lives in applicationWillTerminate
        case 49: // Space
            togglePause()
        case 15: // R
            r.recenter()
        case 3: // F
            cycleProjection()
        case 5: // G
            cycleStereo()
        case 0: // A — back to the automatic picture settings
            if r.playing != nil {
                r.resetPicture()
            }
        case 9: // V
            r.config.flipV *= -1
            print("[player] vertical flip: \(r.config.flipV < 0 ? "on" : "off")")
        case 38: // J — subtitles: off → each track in turn
            guard let v = r.video else { break }
            let label = v.subtitles.cycle()
            r.overlay?.showOSD("Subtitles: \(label)")
            print("[subs] \(label)")
        case 4: // H — retag an hev1 file after the prompt
            r.onFixHEV1?()
        case 11: // B — headset camera view
            r.togglePassthrough()
        case 46: // M — camera mode: stereo / mono left / mono right
            guard let pt = r.passthrough, pt.active else { break }
            let all = PassthroughSource.Source.allCases
            pt.source = all[(all.firstIndex(of: pt.source)! + 1) % all.count]
            r.overlay?.showOSD(pt.source.label)
            print("[passthrough] mode: \(pt.source.label)")
        case 43, 47: // "," and "." — in camera view: convergence; in video: stereo depth
            let delta: Float = event.keyCode == 47 ? 0.005 : -0.005
            if let pt = r.passthrough, pt.active {
                pt.convergence = max(-0.15, min(0.15, pt.convergence + delta))
                r.overlay?.showOSD(String(format: "Convergence: %+.3f", pt.convergence))
                print(String(format: "[passthrough] convergence: %+.3f", pt.convergence))
            } else {
                r.changeDepth(steps: event.keyCode == 47 ? 1 : -1)
            }
        case 123: // ←
            seek(by: -15)
        case 124: // →
            seek(by: 15)
        case 126: // ↑
            changeVolume(by: 0.05)
        case 125: // ↓
            changeVolume(by: -0.05)
        case 35: // P
            r.tracker.predictionEnabled.toggle()
            print("[player] pose prediction: \(r.tracker.predictionEnabled ? "on" : "off")")
        case 1: // S
            r.scanlineEnabled.toggle()
            print("[player] scanout correction: \(r.scanlineEnabled ? "on" : "off")")
        case 8: // C
            r.chromaticEnabled.toggle()
            print("[player] chromatic correction: \(r.chromaticEnabled ? "on" : "off")")
        case 16: // Y — luma resampling: Catmull-Rom / bilinear
            r.cubicLuma.toggle()
            print("[player] luma resampling: \(r.cubicLuma ? "Catmull-Rom" : "bilinear")")
        case 32: // U — HDR colours: converted / as they are in the file
            guard let colours = r.video?.colours else { break }
            guard !colours.isOrdinary else {
                r.overlay?.showOSD("Not an HDR video")
                break
            }
            r.convertsColours.toggle()
            r.overlay?.showOSD("HDR colours: \(r.convertsColours ? "on" : "off")")
            print("[player] HDR colours: \(r.convertsColours ? "on" : "off")")
        case 2: // D
            if let layer = self.layer as? CAMetalLayer {
                layer.displaySyncEnabled.toggle()
                print("[player] presentation vsync: \(layer.displaySyncEnabled ? "on" : "off")")
            }
        case 30, 33: // ] and [ — lookahead: bias over the measured value, or the fixed value
            let step: Float = event.keyCode == 30 ? 0.002 : -0.002
            if r.tracker.displayTimedLookahead {
                r.tracker.lookaheadBiasS = max(-0.03, min(0.03, r.tracker.lookaheadBiasS + step))
            } else {
                r.tracker.extraLookaheadS = max(0, min(0.08, r.tracker.extraLookaheadS + step))
            }
            r.overlay?.showOSD("Lookahead: \(r.lookaheadDescription)")
            print("[player] pose lookahead: \(r.lookaheadDescription)")
        case 17: // T — lookahead timing: measured from display feedback / fixed
            r.tracker.displayTimedLookahead.toggle()
            r.overlay?.showOSD("Lookahead: \(r.lookaheadDescription)")
            print("[player] pose lookahead: \(r.lookaheadDescription)")
        case 25, 29: // 9 and 0 — headset display brightness
            let value = HeadsetBrightness.change(by: event.keyCode == 29 ? 0.1 : -0.1)
            r.overlay?.showOSD("Brightness \(Int((value * 100).rounded()))%")
            print("[player] display brightness: \(Int((value * 100).rounded()))%")
        case 24, 69: // + (=)
            changeFov(by: 5)
        case 27, 78: // -
            changeFov(by: -5)
        default:
            break
        }
    }

    private func changeFov(by delta: Float) {
        guard let r = renderer else { return }
        // In camera mode, +/- tune the lens angle to match the sense of scale
        if let pt = r.passthrough, pt.active {
            pt.fovDeg = max(60, min(220, pt.fovDeg + delta))
            r.overlay?.showOSD("Camera FOV: \(Int(pt.fovDeg))°")
            print("[passthrough] camera FOV: \(Int(pt.fovDeg))°")
            return
        }
        if r.playing != nil, r.config.projection == .flat {
            r.changeScreenSize(by: delta)
            return
        }
        if r.config.projection != .fisheye {
            r.changeZoom(steps: delta > 0 ? 1 : -1)
            return
        }
        r.config.fisheyeFovDeg += delta
        r.overlay?.showOSD("Fisheye \(Int(r.config.fisheyeFovDeg))°")
        print("[player] fisheye FOV: \(r.config.fisheyeFovDeg)°")
    }

    private func changeVolume(by delta: Float) {
        guard let r = renderer else { return }
        // Whole steps of 5%
        r.setVolume(((r.volume + delta) * 20).rounded() / 20)
        let percent = Int((r.volume * 100).rounded())
        r.overlay?.showOSD("Volume \(percent)%")
        print("[player] volume: \(percent)%")
    }

    private func seek(by seconds: Double) {
        renderer?.playing?.seek(bySeconds: seconds)
    }

    private func togglePause() {
        guard let r = renderer, let playing = r.playing else { return }
        if playing.isPaused {
            playing.play(rate: r.playbackRate)
        } else {
            playing.pause()
        }
        print("[player] \(playing.isPaused ? "pause" : "play")")
    }

    private func cycleProjection() {
        guard let r = renderer else { return }
        let all = Projection.allCases
        let next = all[(all.firstIndex(of: r.config.projection)! + 1) % all.count]
        r.config.projection = next
        r.overlay?.showOSD("\(r.formatSummary) — A to reset")
        print("[player] projection: \(next.label)")
    }

    private func cycleStereo() {
        guard let r = renderer else { return }
        let all = StereoLayout.allCases
        let next = all[(all.firstIndex(of: r.config.stereo)! + 1) % all.count]
        r.config.stereo = next
        r.overlay?.showOSD("\(r.formatSummary) — A to reset")
        print("[player] stereo: \(next.label)")
    }

    // The right button takes hold of what is seen: the flat screen moves in its
    // surroundings, a 180°/360° scene tilts
    override func rightMouseDragged(with event: NSEvent) {
        guard let r = renderer else { return }
        if r.showsScreen {
            r.moveScreen(dx: event.deltaX, dy: event.deltaY)
        } else {
            r.tracker.addManualRotation(dxPx: event.deltaX, dyPx: event.deltaY)
        }
        r.overlay?.markActivity()
    }

    private var wheelRest = 0.0

    override func scrollWheel(with event: NSEvent) {
        guard let r = renderer, let overlay = r.overlay else { return }
        // With the right button (or Shift) held: nearer and farther
        let moving = NSEvent.pressedMouseButtons & 0x2 != 0 || event.modifierFlags.contains(.shift)
        if !moving, let web = overlay.pageWithMouse {
            web.scroll(event)
            return
        }
        // The touchpad goes on scrolling after the fingers lift: that part would
        // fling a list dozens of rows, or the screen away
        if event.momentumPhase != [] { return }
        // Shift turns the wheel sideways
        let delta = abs(event.scrollingDeltaY) >= abs(event.scrollingDeltaX) ? event.scrollingDeltaY : event.scrollingDeltaX
        let steps = Wheel.steps(delta: delta, precise: event.hasPreciseScrollingDeltas, rest: &wheelRest)
        guard steps != 0 else { return }
        overlay.markWheel()
        if moving {
            r.changeDistance(steps: steps)
        } else if overlay.showsList {
            overlay.scrollList(steps: -steps)
        } else if r.playing != nil || r.desktop != nil {
            r.turnWheel(steps: steps)
        }
    }

    // The wheel pressed: straight ahead again. The side buttons: a page back and
    // forward, or 15 s in a video
    override func otherMouseDown(with event: NSEvent) {
        guard let r = renderer, let overlay = r.overlay else { return }
        overlay.markActivity()
        switch (event.buttonNumber, overlay.pageWithMouse) {
        case (2, _):
            r.recenter()
            overlay.showOSD("Recentered")
        case (3, let web?): web.goBack()
        case (4, let web?): web.goForward()
        case (3, nil): seekShowing(by: -15)
        case (4, nil): seekShowing(by: 15)
        default: break
        }
    }

    private func seekShowing(by seconds: Double) {
        guard renderer?.playing != nil else { return }
        seek(by: seconds)
        renderer?.overlay?.showOSD(seconds < 0 ? "−15 s" : "+15 s")
    }

    override func mouseDown(with event: NSEvent) {
        guard let r = renderer, let overlay = r.overlay else { return }
        if let web = overlay.pageWithMouse {
            web.mouseDown()
            return
        }
        guard overlay.active else {
            // Nothing to click on: the click is for the video
            overlay.markActivity()
            if r.playing != nil, r.passthrough?.active != true { togglePause() }
            return
        }
        overlay.click()
    }

    override func mouseUp(with event: NSEvent) {
        if renderer?.web?.mouseUp() == true { return }
        renderer?.overlay?.mouseUp()
    }

    func perform(uiAction: UIAction) {
        guard let r = renderer else { return }
        switch uiAction {
        case .playPause: togglePause()
        case .seekBack: seek(by: -15)
        case .seekFwd: seek(by: 15)
        case .recenter: r.recenter()
        case .seekFraction(let f):
            guard let playing = r.playing, let length = playing.length else { break }
            playing.seek(toSeconds: length * f)
            print("[player] seek to \(Int(length * f)) s")
        }
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    var window: NSWindow!
    var renderer: Renderer!
    var keyMonitor: Any?
    var cvLink: CVDisplayLink?
    var headsetDisplayID: CGDirectDisplayID = 0
    // No headset display at launch — rendering to a window on the monitor
    var runningInPreview = false

    static func findVRScreen() -> NSScreen? {
        NSScreen.screens.first {
            $0.localizedName.localizedCaseInsensitiveContains("PS VR2")
                || ($0.frame.width * $0.backingScaleFactor) == 4000
        }
    }

    // The headset is plugged in but mirrors another display: it doesn't show
    // up in NSScreen.screens, and mirroring can't carry per-eye stereo anyway
    static func vrDisplayIsMirrored() -> Bool {
        var count: UInt32 = 0
        var ids = [CGDirectDisplayID](repeating: 0, count: 16)
        guard CGGetOnlineDisplayList(UInt32(ids.count), &ids, &count) == .success else { return false }
        for id in ids.prefix(Int(count)) where CGDisplayMirrorsDisplay(id) != 0 {
            if CGDisplayVendorNumber(id) == 0x4DD9 { return true } // EDID "SNY"
            let modes = CGDisplayCopyAllDisplayModes(id, nil) as? [CGDisplayMode] ?? []
            if modes.contains(where: { $0.pixelWidth == 4000 }) { return true }
        }
        return false
    }
    var playerView: PlayerView?
    var accessHelperWindow: NSWindow?
    // Remote-control window on the regular monitor: holds keyboard focus so
    // system dialogs open on a visible screen, not inside the headset
    var controlWindow: NSWindow?
    // Value fields in the remote's table, by row identifier
    var controlValues: [String: NSTextField] = [:]
    var statusTimer: Timer?
    // MKV being remuxed before playback (one at a time)
    var remuxer: Remuxer?
    // File waiting for the user's OK to be retagged hev1 → hvc1 (H key)
    private var hev1Candidate: URL?
    var sweeper: WindowSweeper?
    var usbTimer: Timer?
    private var usbRestarting = false
    // The "needs a USB 3 port" notice is up in the headset
    private var usb2NoticeShown = false
    // File to open at launch: command-line argument, or a Finder/Dock open
    // that started the app
    private var videoURL: URL?
    // `--site <address> [--play-first]`: straight to a site (automated checks)
    private let startSite: URL?
    private let siteClient = SiteClient()
    private let playFirst: Bool
    // Bumped by every choice of something to play: a video still being fetched
    // or prepared for an earlier choice is dropped
    private var openGeneration = 0

    // `--web <address>`, and what to do there (automated checks)
    var startWeb: String?
    var webScript: String?
    var startPlace: String?
    // `--zoom <percent> <depth>` (automated checks), once a video is up
    var checkZoom: (percent: Float, depth: Int)?
    var checkPanel: (page: String, file: URL)?
    var panelScript: String?
    // `--desktop`: straight to the Mac's screens
    var opensDesktop = false
    private var hotKey: HotKey?
    private var screenHelper: NSWindow?

    init(videoURL: URL?, site: URL? = nil, playFirst: Bool = false) {
        self.videoURL = videoURL
        startSite = site
        self.playFirst = playFirst
    }

    // "Open With", a drop on the Dock icon, `open -a "VR Player" file`
    func application(_ application: NSApplication, open urls: [URL]) {
        guard let url = urls.first, url.isFileURL else { return }
        guard let renderer else {
            // Still launching: applicationDidFinishLaunching picks it up
            videoURL = url
            return
        }
        // AppKit also reports the command-line argument this way
        guard url.standardizedFileURL != renderer.video?.source.url.standardizedFileURL else { return }
        print("[player] open request: \(url.path)")
        loadVideo(url)
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        // Builds up to 0.1.3 had no way back from F and G and remembered
        // whatever they were left at
        if !UserDefaults.standard.bool(forKey: "formatsCleared") {
            UserDefaults.standard.removeObject(forKey: "fileFormats")
            UserDefaults.standard.set(true, forKey: "formatsCleared")
        }

        HeadsetAudio.giveBackOutput()

        // USB tracking
        var calibration = [Float](repeating: 0, count: 8)
        let usbOK = psvr2_start() == 0
        if usbOK {
            print("[usb] PSVR2 connected, SLAM tracking started")
            psvr2_get_distortion_calibration(&calibration)
            print("[usb] Distortion calibration: \(calibration)")
            psvr2_set_brightness(HeadsetBrightness.value)
        } else {
            // A full-speed link gets its own message from checkUSBLink
            print("[usb] !!! Headset not available on USB — rendering without tracking")
            calibration = [-0.09919293, 0, 0.09919293, 0, 1, 0, 1, 0]
        }
        Self.fixUpCalibration(&calibration)

        // Headset screen
        let vrScreen = Self.findVRScreen()
        let screen = vrScreen ?? NSScreen.main!
        if vrScreen == nil {
            print("[display] !!! PS VR2 display not found — output to a window on the main screen")
        } else {
            print("[display] PS VR2 display: \(screen.frame)")
        }

        let device = MTLCreateSystemDefaultDevice()!

        // loadVideo sets the real format
        renderer = try! Renderer(device: device, config: PlaybackConfig(), calibration: calibration)

        renderer.passthrough = PassthroughSource(device: device)
        renderer.proximityEnabled = usbOK && vrScreen != nil

        // Control panel inside the headset (appears on mouse movement)
        let overlay = UIOverlay(device: device)
        overlay.renderer = renderer
        overlay.vrFrameCG = vrScreen.map { Self.cgRect($0.frame) }
        overlay.onOpenFile = { [weak self] url in
            self?.loadVideo(url)
        }
        overlay.onOpenSiteVideo = { [weak self] site, video in
            self?.open(video, from: site)
        }
        overlay.onOpenWeb = { [weak self] in self?.openWeb(nil) }
        overlay.onOpenDesktop = { [weak self] in self?.openDesktop() }
        overlay.onCloseDesktop = { [weak self] in self?.closeDesktop() }
        renderer.room.onMessage = { [weak renderer] text, seconds in renderer?.overlay?.showOSD(text, duration: seconds) }
        renderer.room.onChange = { [weak renderer] in renderer?.overlay?.roomChanged() }
        renderer.room.onArrival = { [weak renderer] place in renderer?.settle(in: place) }
        if let check = checkZoom {
            DispatchQueue.main.asyncAfter(deadline: .now() + 8) { [weak renderer] in
                renderer?.zoom = check.percent / 100
                renderer?.changeZoom(steps: 0)
                renderer?.changeDepth(steps: check.depth)
            }
        }
        if let id = startPlace { renderer.room.choose(Place.named(id)) }
        if let panelScript {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak renderer] in renderer?.overlay?.perform(script: panelScript) }
        }
        if let checkPanel {
            DispatchQueue.main.asyncAfter(deadline: .now() + 5) { [weak renderer] in
                renderer?.overlay?.showForCheck(checkPanel.page, to: checkPanel.file)
            }
        }
        overlay.onAccess = { [weak self] access in
            switch access {
            case .mayAsk: self?.faceMonitor()
            case .asking: self?.showAccessHelper()
            case .none: self?.hideAccessHelper()
            }
        }
        renderer.overlay = overlay
        renderer.tracker.onPositionFound = { [weak overlay] in
            overlay?.showOSD("The screen now stays in place when you lean", duration: 4)
        }
        renderer.onFixHEV1 = { [weak self] in self?.fixHEV1() }

        if vrScreen == nil {
            runningInPreview = true
            // Keep the hint on screen until the headset shows up (any later
            // OSD message simply replaces it)
            overlay.showOSD(
                Self.vrDisplayIsMirrored()
                    ? "PS VR2 mirrors the monitor — set it to \u{201C}Extended display\u{201D} in Displays settings"
                    : "Headset not found — power on PS VR2, then restart the player",
                duration: 3600)
        }

        if let url = videoURL {
            loadVideo(url)
        }
        makeMenu()

        let view = PlayerView(frame: screen.frame, device: device)
        view.renderer = renderer
        view.delegate = renderer
        view.colorPixelFormat = .bgra8Unorm
        // MTKView's internal timer may tick from another (60 Hz) display —
        // we draw ourselves from a CADisplayLink bound to the window's screen
        view.isPaused = true
        view.enableSetNeedsDisplay = false
        playerView = view
        overlay.onAction = { [weak view] in view?.perform(uiAction: $0) }
        if vrScreen != nil { overlay.catcher = MenuCatcher(target: view) }
        hotKey = HotKey(keyCode: kVK_ANSI_V, modifiers: controlKey | optionKey) { [weak self] in
            self?.renderer.overlay?.togglePanel()
        }
        if hotKey == nil { print("[player] the shortcut ⌃⌥V is taken by another app") }

        if vrScreen != nil {
            // The borderless headset window intentionally does NOT become key:
            // keyboard focus lives in the remote window on the monitor, so
            // system dialogs open where they can be seen
            window = NSWindow(
                contentRect: screen.frame, styleMask: [.borderless],
                backing: .buffered, defer: false, screen: screen)
            window.level = .mainMenu + 1
            window.setFrame(screen.frame, display: true)
            window.contentView = view
            window.orderFrontRegardless()
            makeControlWindow()
        } else {
            let rect = NSRect(x: 100, y: 100, width: 1000, height: 510)
            window = NSWindow(
                contentRect: rect, styleMask: [.titled, .closable, .resizable],
                backing: .buffered, defer: false)
            window.title = "VR Player (preview)"
            window.contentView = view
            window.makeKeyAndOrderFront(nil)
            window.makeFirstResponder(view)
            // Normally only with a headset; `--monitor-window` is for automated checks
            if CommandLine.arguments.contains("--monitor-window") {
                makeControlWindow()
            }
        }
        // The preview can be closed, and `window` is still used after that
        window.isReleasedWhenClosed = false
        NSApp.activate(ignoringOtherApps: true)

        // Safety net: catch keys at the application level even if the window
        // on the headset display is not focused
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            // Dialogs on the monitor and menu shortcuts get their keys as usual
            if NSApp.modalWindow != nil || event.modifierFlags.contains(.command) { return event }
            // So does a web page: in the headset always, on the monitor in its own window
            if let web = view.renderer?.web, web.ownsKeys(event) { return web.takeKey(event) ? nil : event }
            if view.renderer?.overlay?.typeKey(event) == true { return nil }
            view.keyDown(with: event)
            return nil
        }
        _ = NSEvent.addLocalMonitorForEvents(matching: .rightMouseDragged) { event in
            view.rightMouseDragged(with: event)
            return nil
        }

        // Pacing from the specific headset display via CVDisplayLink:
        // CADisplayLink/MTKView may tick from another (60 Hz) screen
        let screenNumber = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as! NSNumber
        let displayID = CGDirectDisplayID(truncating: screenNumber)
        headsetDisplayID = displayID
        if let mode = CGDisplayCopyDisplayMode(displayID) {
            print("[display] Headset display refresh rate per CoreGraphics: \(mode.refreshRate) Hz, "
                + "screen maxFPS: \(screen.maximumFramesPerSecond)")
            renderer.setPanelRate(hz: mode.refreshRate > 0 ? mode.refreshRate : Double(screen.maximumFramesPerSecond))
        }
        // The mode can change mid-run (90 ↔ 120 Hz in Displays settings);
        // CVDisplayLink follows the display by itself, scanout/lookahead don't
        NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main
        ) { [weak self] _ in
            guard let self else { return }
            // Headset plugged in while running in preview: the window layout,
            // display link and USB session are built at launch, so ask for a
            // restart instead of migrating on the fly
            if self.runningInPreview {
                if Self.findVRScreen() != nil {
                    self.renderer.overlay?.showOSD(
                        "PS VR2 detected — restart the player to use the headset", duration: 3600)
                } else if Self.vrDisplayIsMirrored() {
                    self.renderer.overlay?.showOSD(
                        "PS VR2 mirrors the monitor — set it to \u{201C}Extended display\u{201D} in Displays settings",
                        duration: 3600)
                }
            }
            guard let mode = CGDisplayCopyDisplayMode(self.headsetDisplayID) else { return }
            self.renderer.setPanelRate(hz: mode.refreshRate)
        }
        if vrScreen != nil {
            startWindowSweeper(vrScreen: screen)
            // USB link watchdog: cable unplugged mid-run, or plugged in only
            // after launch
            usbTimer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
                self?.checkUSBLink()
            }
        }

        var linkOut: CVDisplayLink?
        CVDisplayLinkCreateWithCGDisplay(displayID, &linkOut)
        if let link = linkOut {
            let pacer = FramePacer()
            CVDisplayLinkSetOutputHandler(link) { [weak self] _, _, inOutputTime, _, _ in
                // A stalled main thread must not get a burst of queued draws
                // afterwards: one pending draw at a time, and it uses the
                // newest output time
                let first = pacer.vsync(outputHostTime: inOutputTime.pointee.hostTime)
                guard first else { return kCVReturnSuccess }
                DispatchQueue.main.async {
                    guard let self else { return }
                    let (time, waited) = pacer.takeOutputTime()
                    self.renderer.displayOutputTime = time
                    self.renderer.noteWait(waited)
                    self.playerView?.draw()
                }
                return kCVReturnSuccess
            }
            CVDisplayLinkStart(link)
            cvLink = link
        } else {
            print("[display] !!! CVDisplayLink failed to create — falling back to the MTKView timer")
            view.isPaused = false
        }

        // No file — open the picker in the headset right away
        if opensDesktop || takeNote() {
            openDesktop()
        } else if let web = startWeb {
            openWeb(WebAddress.destination(for: web))
            if let script = webScript { renderer.web?.perform(script: script) }
        } else if let site = startSite {
            overlay.openSites(at: site)
            if playFirst {
                overlay.playFirstWhenListed()
            }
        } else if videoURL == nil {
            overlay.openBrowser()
        }

        print("[player] Controls: Space pause · R or headset Fn button — recenter · F projection · G stereo · V flip")
        print("[player]           ←/→ ±15s · ↑/↓ volume · 9/0 brightness · +/- fisheye FOV / screen size · H fix hev1 · Q quit")
        print("[player]           debug: P prediction · [/] lookahead · T lookahead mode · S scanout · C chromatic · Y sharp resampling")
    }

    private static func fixUpCalibration(_ calibration: inout [Float]) {
        if calibration[4] == 0 && calibration[6] == 0 {
            // Old calibration version: k3/k4 not set — identity rotation
            calibration[4] = 1
            calibration[6] = 1
        }
    }

    // No live USB session (a read thread died on an error, or the headset
    // wasn't on USB at launch): retry until the device is back. The restart
    // blocks on USB calls, so it runs on the control queue, serialized with
    // the camera calls
    // Behind a USB 2 hub or adapter the headset can't deliver tracking at all
    // (see g_full_speed_link in cpsvr2.c) and no retry will change that: say
    // so where the user looks, until the device is replugged elsewhere
    private func updateUSB2Notice(connected: Bool) {
        let usb2 = !connected && psvr2_full_speed_link() == 1
        guard usb2 != usb2NoticeShown else { return }
        usb2NoticeShown = usb2
        if usb2 {
            print("[usb] !!! the headset is behind a USB 2 hub/adapter — tracking needs a USB 3 (5 Gbit/s) port")
            renderer.overlay?.showOSD("No head tracking: the headset is on a USB 2 hub or adapter — use a USB 3 port",
                                      duration: 3600)
        } else if connected {
            renderer.overlay?.showOSD("Head tracking restored")
        } else {
            renderer.overlay?.showOSD("Head tracking lost — check the headset USB cable", duration: 3600)
        }
    }

    private func checkUSBLink() {
        guard !usbRestarting, psvr2_link_lost() == 1, let renderer else { return }
        usbRestarting = true
        // The camera stream died with the link: leave camera view (this also
        // resumes the video it paused)
        if renderer.passthrough?.active == true {
            renderer.togglePassthrough()
        }
        psvr2ControlQueue.async { [weak self] in
            let ok = psvr2_restart() == 0
            var calibration = [Float](repeating: 0, count: 8)
            let haveCalibration = ok && psvr2_get_distortion_calibration(&calibration) == 0
            if ok {
                psvr2_set_brightness(HeadsetBrightness.value)
            }
            DispatchQueue.main.async {
                guard let self else { return }
                self.usbRestarting = false
                self.updateUSB2Notice(connected: ok)
                guard ok else { return }
                print("[usb] PSVR2 reconnected, SLAM tracking restarted")
                if haveCalibration {
                    Self.fixUpCalibration(&calibration)
                    self.renderer.calibration = calibration
                }
                self.renderer.proximityEnabled = true
            }
        }
    }

    // Remote window on the regular monitor: a "setting — value — key" table
    // grouped like typical app preferences. It also holds keyboard focus so
    // system dialogs stay visible
    private func makeControlWindow() {
        let deskScreen = NSScreen.screens.first {
            !$0.localizedName.localizedCaseInsensitiveContains("PS VR2")
        } ?? NSScreen.main!
        let size = NSSize(width: 620, height: 693)
        let frame = NSRect(
            x: deskScreen.visibleFrame.maxX - size.width - 24,
            y: deskScreen.visibleFrame.minY + 24,
            width: size.width, height: size.height)

        let win = NSWindow(
            contentRect: frame, styleMask: [.titled, .closable, .miniaturizable],
            backing: .buffered, defer: false, screen: deskScreen)
        win.title = "VR Player"
        win.isReleasedWhenClosed = false
        // The remote's close button quits the whole player — same as the Q key
        NotificationCenter.default.addObserver(
            forName: NSWindow.willCloseNotification, object: win, queue: .main) { _ in
            NSApp.terminate(nil)
        }
        let content = win.contentView!

        func label(_ s: String, size: CGFloat = 12.5, color: NSColor = .labelColor,
                   weight: NSFont.Weight = .regular, mono: Bool = false) -> NSTextField {
            let l = NSTextField(labelWithString: s)
            l.font = mono
                ? .monospacedDigitSystemFont(ofSize: size, weight: weight)
                : .systemFont(ofSize: size, weight: weight)
            l.textColor = color
            return l
        }

        let grid = NSGridView()
        grid.rowSpacing = 5
        grid.columnSpacing = 16
        controlValues.removeAll()

        func addHeader(_ title: String) {
            // The row must have all 3 cells, otherwise mergeCells crashes
            let row = grid.addRow(with: [
                label(title, size: 12, color: .secondaryLabelColor, weight: .semibold),
                NSGridCell.emptyContentView,
                NSGridCell.emptyContentView,
            ])
            row.mergeCells(in: NSRange(location: 0, length: 3))
            row.topPadding = grid.numberOfRows > 1 ? 14 : 0
        }
        func addRow(_ name: String, id: String, key: String) {
            let value = label("—", mono: true)
            value.lineBreakMode = .byTruncatingMiddle
            grid.addRow(with: [
                label(name, color: .secondaryLabelColor),
                value,
                label(key, size: 11.5, color: .tertiaryLabelColor, mono: true),
            ])
            controlValues[id] = value
        }

        addHeader("Playback")
        addRow("File", id: "file", key: "")
        addRow("Position", id: "pos", key: "Space · ←/→")
        addRow("Volume", id: "vol", key: "↑/↓")
        addRow("Fix hev1 tag", id: "hev1", key: "H")
        addRow("Speed", id: "rate", key: "panel in headset")
        addHeader("Image")
        addRow("Projection", id: "proj", key: "F")
        addRow("Stereo", id: "stereo", key: "G")
        addRow("Vertical flip", id: "flip", key: "V")
        addRow("Zoom (180°/360°)", id: "zoom", key: "wheel")
        addRow("3D depth", id: "depth", key: ", / .")
        addRow("Fisheye FOV", id: "fov", key: "+ / −")
        addRow("Screen (flat)", id: "screen", key: "wheel")
        addRow("Place", id: "place", key: "panel in headset")
        addRow("Undo picture changes", id: "auto", key: "A")
        addHeader("Cameras (passthrough)")
        addRow("Mode", id: "pt", key: "B · double Fn")
        addRow("Stereo/mono", id: "ptmode", key: "M")
        addRow("Convergence", id: "ptconv", key: ", / .")
        addRow("Lens angle", id: "ptfov", key: "+ / −")
        addHeader("Headset and tracking")
        addRow("Brightness", id: "bright", key: "9 / 0")
        addRow("Tracking", id: "track", key: "")
        addRow("Pose prediction", id: "pred", key: "P")
        addRow("Lookahead", id: "look", key: "[ / ] · T")
        addRow("Scanout correction", id: "scan", key: "S")
        addRow("Chromatic", id: "chrom", key: "C")
        addRow("Vsync", id: "vsync", key: "D")

        grid.column(at: 0).width = 150
        grid.column(at: 1).width = 270
        grid.column(at: 2).xPlacement = .trailing

        let footer = NSTextField(wrappingLabelWithString:
            "Fn button: single — recenter · double — camera view · long — center on gaze\n"
            + "Mouse: move — panel · click — select · right-drag — tilt scene · wheel — screen size, lists\n"
            + "Touchpad: same — two fingers scroll the list, a two-finger press "
            + "with a drag tilts the scene")
        footer.font = .systemFont(ofSize: 11.5)
        footer.textColor = .tertiaryLabelColor

        func push(_ title: String, _ action: Selector) -> NSButton {
            NSButton(title: title, target: self, action: action)
        }
        let actions = NSStackView(views: [
            push("Show Mac in headset", #selector(openDesktop)),
            push("Web browser", #selector(openWebOnMonitor)),
            push("Open video…", #selector(openFileOnMonitor)),
            push("Add site…", #selector(addSite)),
            push("Remove site…", #selector(removeSite)),
        ])
        actions.spacing = 10

        for v in [actions, grid, footer] {
            v.translatesAutoresizingMaskIntoConstraints = false
            content.addSubview(v)
        }
        NSLayoutConstraint.activate([
            actions.topAnchor.constraint(equalTo: content.topAnchor, constant: 14),
            actions.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 20),
            grid.topAnchor.constraint(equalTo: actions.bottomAnchor, constant: 14),
            grid.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 20),
            grid.trailingAnchor.constraint(lessThanOrEqualTo: content.trailingAnchor, constant: -20),
            footer.topAnchor.constraint(equalTo: grid.bottomAnchor, constant: 14),
            footer.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 20),
            footer.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -20),
        ])

        win.makeKeyAndOrderFront(nil)
        controlWindow = win

        updateControlStatus()
        statusTimer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            self?.updateControlStatus()
        }
    }

    private static func timeText(_ seconds: Double) -> String {
        guard seconds.isFinite else { return "--:--" }
        let s = Int(seconds.rounded())
        return s >= 3600
            ? String(format: "%d:%02d:%02d", s / 3600, (s / 60) % 60, s % 60)
            : String(format: "%d:%02d", s / 60, s % 60)
    }

    // Current values of all settings — pushed to the remote once a second
    private func updateControlStatus() {
        HeadsetAudio.noteChanges()
        // Nobody sees it with the headset on, and every change there costs the
        // headset's own picture time
        guard let r = renderer, !controlValues.isEmpty, !r.isWorn else { return }
        func set(_ id: String, _ text: String) {
            controlValues[id]?.stringValue = text
        }

        if let v = r.video {
            set("file", v.source.displayName)
            var pos = "--:--", dur = "--:--"
            if let item = v.player.currentItem, item.duration.isNumeric {
                pos = Self.timeText(v.player.currentTime().seconds)
                dur = Self.timeText(item.duration.seconds)
            }
            set("pos", "\(pos) / \(dur) · \(v.player.rate == 0 ? "paused" : "playing")")
        } else if r.desktop != nil {
            set("file", "your Mac’s screens")
            set("pos", "—")
        } else if let web = r.web {
            set("file", web.title.isEmpty ? "web browser" : web.title)
            set("pos", web.video == nil ? "—" : "\(Self.timeText(web.position)) / "
                + "\(web.length.map(Self.timeText) ?? "--:--") · \(web.isPaused ? "paused" : "playing")")
        } else {
            set("file", "not open")
            set("pos", "—")
        }
        set("vol", r.playing == nil && r.web == nil ? "—" : "\(Int((r.volume * 100).rounded()))%")
        set("rate", String(format: "%g×", r.playbackRate))
        set("hev1", hev1Candidate != nil ? "press H to retag the file" : "—")

        let cfg = r.config
        set("proj", cfg.projection.label)
        set("stereo", cfg.stereo.label)
        set("flip", cfg.flipV < 0 ? "on" : "off")
        set("zoom", "\(Int((cfg.zoom * 100).rounded()))%")
        set("depth", cfg.depth == 0 ? "0 (as filmed)" : String(format: "%+d", SphereView.steps(cfg.depth)))
        set("fov", String(format: "%.0f°", cfg.fisheyeFovDeg))
        set("screen", String(format: "%.0f° wide, %.1f m away", r.screenWidthDeg, r.screenDistance))
        set("place", r.room.fetching.map { "fetching \($0.place.name), \(Int($0.progress * 100))%" } ?? r.room.place.name)
        set("auto", r.config == r.detection.config ? "nothing changed" : "changed by hand")

        set("bright", "\(Int((HeadsetBrightness.value * 100).rounded()))%")

        if let pt = r.passthrough {
            set("pt", pt.active ? "on" : (pt.available ? "off" : "unavailable"))
            set("ptmode", pt.source.label)
            set("ptconv", String(format: "%+.3f", pt.convergence))
            set("ptfov", "\(Int(pt.fovDeg))°")
        }

        set("track", r.tracker.connected ? "yes" : "NO")
        set("pred", r.tracker.predictionEnabled ? "on" : "off")
        set("look", r.lookaheadDescription)
        set("scan", r.scanlineEnabled ? "on" : "off")
        set("chrom", r.chromaticEnabled ? "on" : "off")
        set("vsync", ((playerView?.layer as? CAMetalLayer)?.displaySyncEnabled ?? true)
            ? "on" : "off")
    }

    // NSScreen (y up from the bottom of the main screen) -> CG (y down from the top)
    private static func cgRect(_ f: NSRect) -> CGRect {
        let primaryHeight = NSScreen.screens[0].frame.height
        return CGRect(x: f.minX, y: primaryHeight - f.maxY, width: f.width, height: f.height)
    }

    // Watchdog: foreign windows that land on the headset display are moved to the monitor
    private var sweeperWarned = Set<String>()
    private func startWindowSweeper(vrScreen: NSScreen) {
        let deskScreen = NSScreen.screens.first { $0 != vrScreen } ?? vrScreen
        guard deskScreen != vrScreen else { return }
        let sweeper = WindowSweeper(
            vrFrame: Self.cgRect(vrScreen.frame), targetFrame: Self.cgRect(deskScreen.frame))
        sweeper.onStray = { [weak self] name, moved in
            if moved {
                self?.renderer.overlay?.showOSD("Window \"\(name)\" moved to the monitor", duration: 4)
                print("[sweeper] window \"\(name)\" moved from the headset screen to the monitor")
            } else {
                // Without the Accessibility permission nothing can be moved:
                // warn once per app, not every 30 s for every window
                guard let self, self.sweeperWarned.insert(name).inserted else { return }
                self.renderer?.overlay?.showOSD(
                    "Window \"\(name)\" opened on the headset screen (see log)", duration: 4)
                print("[sweeper] Window \"\(name)\" is on the headset screen. For auto-move, grant access:")
                print("[sweeper] Settings → Privacy & Security → Accessibility → \"+\" → VR Player.app")
            }
        }
        sweeper.start()
        self.sweeper = sweeper
    }

    // macOS shows its question about access where the active window is, and the
    // headset's window never is: before a folder is read, the window on the
    // monitor becomes the active one
    private func faceMonitor() {
        guard let control = controlWindow else { return }
        if !NSApp.isActive { NSApp.activate(ignoringOtherApps: true) }
        if !control.isKeyWindow { control.makeKeyAndOrderFront(nil) }
    }

    // It is asking: say on the monitor what to do about it
    private func showAccessHelper() {
        // Should the question be on the headset's display after all, it must not
        // be under our window
        if !runningInPreview { window.level = .normal }
        guard accessHelperWindow == nil else { return }

        accessHelperWindow = helper(
            title: "VR Player — Access to your videos",
            text: "macOS has to let VR Player read the folder with your videos. It asks again after every update.\n\n"
                + "1.  Look for a small window that asks about it and click Allow.\n\n"
                + "2.  If there is none: click “Open access settings” and switch VR Player on. "
                + "If it is on already, that was for the last version: remove it with “–”, add it again with “+”, "
                + "then click “Restart VR Player”.",
            buttons: [("Open access settings", #selector(openFullDiskAccess)), ("Restart VR Player", #selector(restart))])
        print("[player] window about access opened on the monitor")
    }

    // A window on the monitor that says what to do
    private func helper(title: String, text: String, buttons: [(String, Selector)]) -> NSWindow {
        let deskScreen = NSScreen.screens.first { !$0.localizedName.localizedCaseInsensitiveContains("PS VR2") }
            ?? NSScreen.main!
        let size = NSSize(width: 540, height: 262)
        let frame = NSRect(
            x: deskScreen.frame.midX - size.width / 2,
            y: deskScreen.frame.midY - size.height - 40, // below the question, which is in the middle
            width: size.width, height: size.height)

        let helper = NSWindow(
            contentRect: frame, styleMask: [.titled, .closable], backing: .buffered, defer: false,
            screen: deskScreen)
        helper.isReleasedWhenClosed = false
        helper.title = title
        helper.level = .floating

        let label = NSTextField(wrappingLabelWithString: text)
        label.frame = NSRect(x: 20, y: 60, width: size.width - 40, height: size.height - 76)
        label.font = .systemFont(ofSize: 13)
        helper.contentView?.addSubview(label)

        for (i, (title, action)) in buttons.enumerated() {
            let button = NSButton(title: title, target: self, action: action)
            button.frame = NSRect(x: 20 + i * 250, y: 16, width: 240, height: 32)
            button.bezelStyle = .rounded
            helper.contentView?.addSubview(button)
        }
        helper.orderFrontRegardless()
        return helper
    }

    // What was allowed in the settings counts from the next start
    @objc private func restart() {
        let again = Process()
        again.executableURL = URL(fileURLWithPath: "/bin/sh")
        again.arguments = ["-c", "while kill -0 \"$1\" 2>/dev/null; do sleep 0.2; done; exec /usr/bin/open \"$0\"",
                           Bundle.main.bundlePath, "\(ProcessInfo.processInfo.processIdentifier)"]
        try? again.run()
        print("[player] restarting")
        NSApp.terminate(nil)
    }

    @objc private func openFullDiskAccess() {
        if let url = URL(string:
            "x-apple.systempreferences:com.apple.preference.security?Privacy_AllFiles") {
            NSWorkspace.shared.open(url)
        }
        NSWorkspace.shared.activateFileViewerSelecting([Bundle.main.bundleURL])
        print("[player] Full Disk Access → \"+\" → \(Bundle.main.bundleURL.path)")
    }

    private func hideAccessHelper() {
        if let helper = accessHelperWindow {
            helper.orderOut(nil)
            accessHelperWindow = nil
        }
        if runningInPreview { return }
        window.level = .mainMenu + 1
        window.orderFrontRegardless()
        if let control = controlWindow {
            control.makeKeyAndOrderFront(nil)
        } else {
            window.makeKeyAndOrderFront(nil)
            if let view = playerView {
                window.makeFirstResponder(view)
            }
        }
    }

    // A new choice replaces an MKV still being prepared
    private func cancelRemux() {
        guard let r = remuxer else { return }
        r.cancel()
        remuxer = nil
        renderer?.overlay?.setStickyOSD(nil)
        renderer?.overlay?.clearOSD()
    }

    // A local file
    func loadVideo(_ url: URL) {
        guard renderer != nil else { return }
        if renderer.desktop != nil { closeDesktop() }
        openGeneration += 1
        cancelRemux()
        if Remuxer.handles(url) {
            if let mp4 = Remuxer.existingRemux(for: url) {
                print("[remux] \(url.lastPathComponent): playing its MP4 copy")
                loadVideo(mp4)
            } else {
                remux(url)
            }
            return
        }
        play(.local(url), resumeAt: ResumeStore.position(for: url.path))
    }

    // A tile of the Sites page: ask for its files (unless the list had them),
    // pick one, and look at its header if it is HEVC
    func open(_ video: SiteVideo, from site: URL) {
        openGeneration += 1
        let generation = openGeneration
        cancelRemux()
        switch video.details {
        case .ready(let stream):
            start(video, stream, from: site)
        case .link(let url):
            siteClient.stream(url) { [weak self] result in
                guard let self, self.openGeneration == generation else { return }
                switch result {
                case .success(let stream):
                    self.start(video, stream, from: site)
                case .failure(let error):
                    print("[sites] \(video.title): \(error)")
                    self.renderer?.overlay?.showOSD(error.message, duration: 8)
                }
            }
        }
    }

    private func start(_ video: SiteVideo, _ stream: SiteStream, from site: URL) {
        guard let file = stream.best(maxResolution: SiteQuality.current.maxResolution) else { return }
        let generation = openGeneration
        let source = MediaSource.site(site, video: video, stream: stream, file: file)
        print("[sites] \(video.title): \(file.codec) \(file.resolution) of "
            + stream.files.map { "\($0.codec) \($0.resolution)" }.joined(separator: ", "))
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let opening = StreamOpening.prepare(url: file.url, codec: file.codec)
            DispatchQueue.main.async {
                guard let self, self.openGeneration == generation else { return }
                let resume = ResumeStore.position(for: source.persistenceKey)
                switch opening {
                case .direct:
                    self.play(source, resumeAt: resume)
                case .retag(let loader):
                    print("[stream] hev1, correcting the tag in flight")
                    self.play(source, asset: loader.makeAsset(), loader: loader, resumeAt: resume)
                case .unplayable(let why):
                    print("[stream] can't be played: \(why)")
                    self.renderer?.overlay?.showOSD("This video can't be played", duration: 8)
                }
            }
        }
    }

    // MARK: - Web browser

    // nil — its start page (or the page it is on, if it is open already)
    func openWeb(_ url: URL?) {
        guard let renderer else { return }
        openGeneration += 1 // drops a video still being fetched
        cancelRemux()
        if let web = renderer.web {
            url == nil ? web.comeForward() : web.open(url)
            return
        }
        if renderer.desktop != nil { closeDesktop() }
        if let video = renderer.video {
            video.savePosition()
            video.stop()
            renderer.video = nil
        }
        let monitor = NSScreen.screens.first { !$0.localizedName.localizedCaseInsensitiveContains("PS VR2") }
        let web = WebBrowser(device: renderer.device, queue: renderer.queue, screen: monitor)
        web.onMessage = { [weak renderer] text, seconds in renderer?.overlay?.showOSD(text, duration: seconds) }
        web.onScreenSize = { [weak renderer] in renderer?.changePageSize(by: $0) }
        web.onSettings = { [weak renderer] in renderer?.overlay?.openSettings() }
        web.onBusy = { [weak renderer] busy in renderer?.overlay?.setStickyOSD(busy ? "Loading…" : nil) }
        web.onWatch = { [weak renderer] in renderer?.webVideoShown() }
        web.onClosed = { [weak renderer, weak web] in
            guard let renderer, renderer.web === web else { return }
            renderer.web = nil
            renderer.overlay?.webClosed()
        }
        renderer.web = web
        renderer.overlay?.webOpened()
        web.open(url)
        web.setInHeadset(renderer.overlay?.isWorn ?? true)
    }

    @objc private func openWebOnMonitor() { openWeb(nil) }

    // MARK: - The Mac's screens

    @objc private func openDesktop() {
        guard let renderer else { return }
        openGeneration += 1 // drops a video still being fetched
        cancelRemux()
        if renderer.desktop != nil {
            renderer.overlay?.hide()
            return
        }
        if let video = renderer.video {
            video.savePosition()
            video.stop()
            renderer.video = nil
        }
        if let web = renderer.web {
            renderer.web = nil // before it says that it is closed: the file list isn't wanted
            web.close()
        }
        let desktop = DesktopMirror(device: renderer.device, headset: runningInPreview ? 0 : headsetDisplayID)
        desktop.onState = { [weak self, weak desktop] state in
            guard let self, let desktop, self.renderer.desktop === desktop else { return }
            self.desktopChanged(state)
        }
        renderer.desktop = desktop
        renderer.screenYaw = 0
        renderer.overlay?.desktopOpened()
        print("[desktop] opening")
        desktop.setWorn(true)
    }

    private func desktopChanged(_ state: DesktopMirror.State) {
        guard let overlay = renderer?.overlay else { return }
        print("[desktop] \(state)")
        hideScreenHelper()
        switch state {
        case .starting: break
        case .running:
            overlay.setStickyOSD(nil)
            overlay.showOSD(runningInPreview ? "⌃⌥V: menu" : "Headset button or ⌃⌥V: menu", duration: 5)
        case .denied:
            overlay.setStickyOSD("Take the headset off: macOS has to allow this first")
            showScreenHelper()
        case .noScreen:
            overlay.showOSD("No other screen is connected to your Mac", duration: 6)
            closeDesktop()
        case .failed(let why):
            overlay.showOSD(why, duration: 6)
            closeDesktop()
        }
    }

    private func closeDesktop() {
        guard let renderer, let desktop = renderer.desktop else { return }
        renderer.desktop = nil
        desktop.close()
        HeadsetAudio.giveBackOutput()
        hideScreenHelper()
        renderer.overlay?.setStickyOSD(nil)
        renderer.screenYaw = 0
        NSApp.activate(ignoringOtherApps: true)
        renderer.overlay?.desktopClosed()
    }

    // macOS asks with a small window of its own, which leads to the settings.
    // This one says what to do there, and stays
    private func showScreenHelper() {
        guard screenHelper == nil else { return }
        screenHelper = helper(
            title: "VR Player — Your Mac’s screens in the headset",
            text: "To show your screens in the headset, macOS has to let VR Player record them. "
                + "Nothing is saved or sent. It asks again after every update.\n\n"
                + "1.  Click “Open settings” and switch VR Player on. If it is on already, that was for the last "
                + "version: remove it with “–”, then add it again with “+”.\n\n"
                + "2.  Click “Restart VR Player”. Your screens then come up by themselves. If macOS asks about "
                + "“bypassing the window picker”, click Allow.",
            buttons: [("Open settings", #selector(openScreenSettings)), ("Restart VR Player", #selector(restartToDesktop))])
        print("[desktop] window about access opened on the monitor")
    }

    private func hideScreenHelper() {
        screenHelper?.orderOut(nil)
        screenHelper = nil
    }

    @objc private func openScreenSettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture") {
            NSWorkspace.shared.open(url)
        }
    }

    // The next start goes straight back to the screens, if it comes soon
    @objc private func restartToDesktop() {
        UserDefaults.standard.set(Date().timeIntervalSince1970, forKey: "desktopNext")
        restart()
    }

    private func takeNote() -> Bool {
        let noted = UserDefaults.standard.double(forKey: "desktopNext")
        UserDefaults.standard.removeObject(forKey: "desktopNext")
        return Date().timeIntervalSince1970 - noted < 600 && videoURL == nil
    }

    // MARK: - Sites, managed on the monitor

    @objc private func addSite() {
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 340, height: 24))
        field.placeholderString = "example.com"
        let alert = NSAlert()
        alert.messageText = "Add a site"
        alert.informativeText = "The site must offer its videos to other VR players "
            + "(a “DeoVR” list). Home servers work too, for example 192.168.1.5:9999."
        alert.accessoryView = field
        alert.addButton(withTitle: "Add")
        alert.addButton(withTitle: "Cancel")
        alert.window.initialFirstResponder = field
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        guard let url = SiteAddress.listURL(from: field.stringValue) else {
            let wrong = NSAlert()
            wrong.messageText = "That isn’t a web address"
            wrong.runModal()
            return
        }
        SiteStore().add(url)
        print("[sites] added \(url)")
        if renderer?.video == nil, renderer?.web == nil {
            renderer?.overlay?.openSites(at: url)
        }
    }

    @objc private func removeSite() {
        let sites = SiteStore().all
        let alert = NSAlert()
        guard !sites.isEmpty else {
            alert.messageText = "No sites have been added"
            alert.runModal()
            return
        }
        let menu = NSPopUpButton(frame: NSRect(x: 0, y: 0, width: 340, height: 26))
        // Not addItems: it drops entries with equal titles
        for site in sites {
            menu.menu?.addItem(NSMenuItem(title: SiteAddress.name(of: site), action: nil, keyEquivalent: ""))
        }
        alert.messageText = "Remove a site"
        alert.accessoryView = menu
        alert.addButton(withTitle: "Remove")
        alert.addButton(withTitle: "Cancel")
        guard alert.runModal() == .alertFirstButtonReturn, sites.indices.contains(menu.indexOfSelectedItem)
        else { return }
        SiteStore().remove(sites[menu.indexOfSelectedItem])
        renderer?.overlay?.sitesChanged()
    }

    @objc private func openFileOnMonitor() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.movie, .mpeg4Movie, .quickTimeMovie]
            + [UTType(filenameExtension: "mkv")].compactMap { $0 }
        if panel.runModal() == .OK, let url = panel.url {
            loadVideo(url)
        }
    }

    // Quit, and the Edit menu that makes ⌘V work in dialogs
    private func makeMenu() {
        let bar = NSMenu()
        func add(_ title: String, _ items: [NSMenuItem]) {
            let item = NSMenuItem()
            item.submenu = NSMenu(title: title)
            items.forEach { item.submenu?.addItem($0) }
            bar.addItem(item)
        }
        func own(_ title: String, _ action: Selector, _ key: String) -> NSMenuItem {
            let item = NSMenuItem(title: title, action: action, keyEquivalent: key)
            item.target = self
            return item
        }
        add("VR Player", [NSMenuItem(title: "Quit VR Player", action: #selector(NSApplication.terminate(_:)),
                                     keyEquivalent: "q")])
        add("File", [own("Show Mac in Headset", #selector(openDesktop), "d"),
                     own("Web Browser", #selector(openWebOnMonitor), "b"),
                     own("Open Video…", #selector(openFileOnMonitor), "o"),
                     own("Add Site…", #selector(addSite), "n"),
                     own("Remove Site…", #selector(removeSite), "")])
        add("Edit", [NSMenuItem(title: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x"),
                     NSMenuItem(title: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c"),
                     NSMenuItem(title: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v"),
                     NSMenuItem(title: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")])
        NSApp.mainMenu = bar
    }

    func play(_ source: MediaSource, asset: AVURLAsset? = nil, loader: RetagLoader? = nil,
              resumeAt: Double?) {
        guard let renderer else { return }
        hev1Candidate = nil
        cancelRemux()
        if let web = renderer.web {
            renderer.web = nil // before close: the list isn't wanted back
            web.close()
        }
        renderer.video?.stop()
        let vs = VideoSource(source: source, device: renderer.device, asset: asset, loader: loader)
        vs.onUnsupported = { [weak renderer] message in
            renderer?.overlay?.showOSD(message, duration: 8)
        }
        // The H-key retag edits the file: only for files on this Mac
        if source.isLocal {
            vs.onHEV1 = { [weak self, weak vs] in
                guard let self, let vs else { return }
                self.offerHEV1Fix(for: vs)
            }
        }
        if !source.isLocal {
            vs.onBuffering = { [weak renderer] show in
                renderer?.overlay?.setStickyOSD(show ? "Buffering…" : nil)
            }
            vs.onFailed = { [weak renderer, weak vs] in
                guard let renderer, let vs, renderer.video === vs else { return }
                renderer.stopVideo()
                renderer.overlay?.showOSD("This video can't be played", duration: 8)
            }
        }
        vs.routeAudioToHeadset()
        // Restore the saved volume
        if let saved = UserDefaults.standard.object(forKey: "volume") as? Float {
            vs.player.volume = max(0, min(1, saved))
        }
        renderer.video = vs
        renderer.overlay?.setCurrentSource(source)
        // A format picked by hand earlier beats the automatic guess
        renderer.detection = PlaybackConfig.detect(from: source.formatName)
        let remembered = FormatStore.config(for: source.persistenceKey)
        renderer.loadConfig(remembered ?? renderer.detection.config)
        // Track metadata arrives later and fills in what the name left open
        vs.onFormatMetadata = { [weak renderer, weak vs] projectionKind, viewPacking, multiview, w, h in
            guard let renderer, let vs, renderer.video === vs else { return }
            // A remembered choice stays manual even when it equals the
            // name-only guess that metadata is about to change
            let manual = remembered != nil || renderer.config != renderer.detection.config
            guard renderer.detection.apply(
                projectionKind: projectionKind, viewPacking: viewPacking, multiview: multiview,
                width: w, height: h),
                !manual else { return }
            renderer.loadConfig(renderer.detection.config)
            print("[player] Format from track metadata / frame size: "
                + "\(renderer.config.projection.label), \(renderer.config.stereo.label)")
        }
        HeadsetAudio.makeAudible()
        renderer.playbackRate = 1.0 // rate is situational; a new file starts at 1×

        // Resume from the last position if the file was watched before
        if let resume = resumeAt, resume > 15 {
            vs.resume(at: resume)
            let s = Int(resume)
            let ts = s >= 3600
                ? String(format: "%d:%02d:%02d", s / 3600, (s / 60) % 60, s % 60)
                : String(format: "%d:%02d", s / 60, s % 60)
            renderer.overlay?.showOSD("Resuming from \(ts)", duration: 3)
            print("[player] resuming from \(ts)")
        }

        vs.player.rate = renderer.playbackRate
        let config = renderer.config
        print("[player] File: \(source.displayName)")
        print("[player] Projection: \(config.projection.label), \(config.stereo.label)"
            + (config.projection == .fisheye ? ", FOV \(config.fisheyeFovDeg)°" : "")
            + (remembered != nil ? " (remembered manual choice)" : ""))
    }

    // hev1 files: macOS refuses them, but when the header already has the
    // parameter sets only the 4-byte tag is wrong. The file is edited only
    // after the user presses H
    private func offerHEV1Fix(for vs: VideoSource) {
        let url = vs.source.url
        DispatchQueue.global(qos: .userInitiated).async { [weak self, weak vs] in
            let inspection = HEVTag.inspect(url)
            DispatchQueue.main.async {
                guard let self, let vs, self.renderer.video === vs else { return }
                let osd = self.renderer.overlay
                switch inspection {
                case .fixable:
                    self.hev1Candidate = url
                    print("[hev1] \(url.lastPathComponent): header has VPS/SPS/PPS — press H to retag it hvc1")
                    osd?.showOSD("hev1 is not supported by macOS — press H to fix it "
                        + "(changes 4 bytes in the file; undo: tools/tag-hvc1 -r)", duration: 3600)
                case .needsRemux(let why):
                    print("[hev1] cannot retag in place: \(why) — tools/fix-hev1 \"\(url.path)\"")
                    osd?.showOSD("hev1 not supported, header incomplete — remux with tools/fix-hev1 (see log)",
                                 duration: 8)
                case .notHev1:
                    osd?.showOSD("Video cannot be decoded (see log)", duration: 8)
                case .unreadable(let why):
                    print("[hev1] \(why)")
                    osd?.showOSD("hev1 not supported — remux with tools/fix-hev1 (see log)", duration: 8)
                }
            }
        }
    }

    private func fixHEV1() {
        guard let url = hev1Candidate, let renderer, renderer.video?.source.url == url else { return }
        hev1Candidate = nil
        renderer.video?.stop() // let go of the file before editing it
        renderer.overlay?.showOSD("Fixing hev1 tag…", duration: 3600)
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let result = Result { try HEVTag.fix(url) }
            DispatchQueue.main.async {
                guard let self, let renderer = self.renderer else { return }
                switch result {
                case .success:
                    print("[hev1] \(url.lastPathComponent): retagged hev1 → hvc1")
                    renderer.overlay?.clearOSD()
                    self.loadVideo(url)
                case .failure(let error):
                    let message = (error as? HEVTag.Failure)?.message ?? "\(error)"
                    print("[hev1] \(message)")
                    renderer.overlay?.showOSD(message, duration: 10)
                }
            }
        }
    }

    // MKV: remux into an MP4 next to it, then play that. Meanwhile the file
    // list stays up (at the MKV's folder) with a progress toast; picking
    // another file cancels
    private func remux(_ url: URL) {
        guard let renderer, let overlay = renderer.overlay else { return }
        let wasLocal = renderer.video?.source.isLocal
        overlay.setCurrentSource(.local(url))
        if renderer.video != nil {
            renderer.stopVideo() // opens the list it was picked from
        }
        if wasLocal != true {
            overlay.openPicker() // the file list, at the MKV's folder
        }
        let r = Remuxer(source: url)
        var shownPercent = -1
        r.onProgress = { [weak overlay] fraction in
            let percent = Int(fraction * 100)
            guard percent != shownPercent else { return }
            shownPercent = percent
            overlay?.setStickyOSD("Preparing MKV for playback… \(percent)%")
        }
        r.onFinish = { [weak self, weak r] result in
            guard let self, let r, self.remuxer === r else { return }
            self.remuxer = nil
            self.renderer?.overlay?.setStickyOSD(nil)
            self.renderer?.overlay?.clearOSD()
            switch result {
            case .success(let mp4):
                UserDefaults.standard.set(mp4.path, forKey: "lastFile")
                self.loadVideo(mp4)
            case .failure(let failure):
                self.renderer?.overlay?.showOSD(failure.message, duration: 8)
            }
        }
        remuxer = r
        overlay.setStickyOSD("Preparing MKV for playback…")
        print("[remux] \(url.lastPathComponent) → \(Remuxer.remuxURL(for: url).lastPathComponent)")
        r.start()
    }

    func applicationWillTerminate(_ notification: Notification) {
        remuxer?.cancel(wait: true)
        renderer?.desktop?.close()
        HeadsetAudio.giveBackOutput()
        renderer?.web?.close()
        renderer?.video?.savePosition()
        renderer?.overlay?.hide()
        if let link = cvLink {
            CVDisplayLinkStop(link)
        }
        // Camera shutdown runs in the background — let it finish before the
        // device is closed
        renderer?.passthrough?.stopAndWait()
        psvr2_stop()
    }
}

// MARK: - Startup

setbuf(stdout, nil)
setbuf(stderr, nil)

// Launched from Finder/Dock: no terminal, so write the log to a file.
// Watch it: tail -f ~/Library/Logs/VRPlayer.log or the Console app
if isatty(STDOUT_FILENO) == 0 {
    let logPath = ("~/Library/Logs/VRPlayer.log" as NSString).expandingTildeInPath
    // One descriptor shared by both streams: two separate opens keep separate
    // offsets, and stdout would overwrite the C core's stderr lines
    let fd = open(logPath, O_WRONLY | O_CREAT | O_TRUNC | O_APPEND, 0o644)
    if fd >= 0 {
        dup2(fd, STDOUT_FILENO)
        dup2(fd, STDERR_FILENO)
        close(fd)
    }
    print("[player] Started \(Date()); log: \(logPath)")
}

let args = CommandLine.arguments
// With no argument, the file is chosen via the in-headset panel after launch
let url: URL? = args.count > 1 && !args[1].hasPrefix("-") ? URL(fileURLWithPath: args[1]) : nil

func argument(after name: String) -> String? {
    args.firstIndex(of: name).flatMap { args.indices.contains($0 + 1) ? args[$0 + 1] : nil }
}

let app = NSApplication.shared
app.setActivationPolicy(.regular)
let delegate = AppDelegate(videoURL: url, site: argument(after: "--site").flatMap(SiteAddress.listURL),
                           playFirst: args.contains("--play-first"))
delegate.startWeb = argument(after: "--web")
delegate.webScript = argument(after: "--web-do")
delegate.startPlace = argument(after: "--place")
if let percent = argument(after: "--zoom"), let zoom = Float(percent) {
    delegate.checkZoom = (zoom, argument(after: percent).flatMap(Int.init) ?? 0)
}
if let i = CommandLine.arguments.firstIndex(of: "--lean") {
    let cm = CommandLine.arguments.dropFirst(i + 1).prefix(3).compactMap(Float.init)
    if cm.count == 3 { HeadTracker.pretended = SIMD3(cm[0], cm[1], cm[2]) / 100 }
}
delegate.opensDesktop = args.contains("--desktop")
DesktopMirror.standIn = argument(after: "--desk-from").map { URL(fileURLWithPath: $0) }
UIOverlay.slowList = argument(after: "--slow-list").flatMap(Double.init) ?? 0
if let page = argument(after: "--panel"), let file = argument(after: page) {
    delegate.checkPanel = (page, URL(fileURLWithPath: file))
}
delegate.panelScript = argument(after: "--panel-do")
Room.standIn = argument(after: "--places-from").flatMap(URL.init(string:))
app.delegate = delegate
app.run()
