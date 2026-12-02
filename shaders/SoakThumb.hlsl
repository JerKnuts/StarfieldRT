// 0.5.208: soak monitor thumbnails. Once per frame, after the last-frame image capture, a small picture of the frame for
// the soak log (event pictures) and its light watcher. Every source is an R11G11B10 footprint buffer (rows of Pitch bytes):
//   Final  the lit HDR image (the capture copy, NON_PIXEL_SHADER_RESOURCE)
//   Refl   the RT reflection output, Gi the GI output, Lamp the diffuse lighting working copy (all UNORDERED_ACCESS
//          between uses, so they are bound as UAVs and only read)
// Output: 8 B per thumbnail pixel: the final colour averaged over the pixel's footprint (R11G11B10) | reflection luminance
// (half) | GI luminance (half) << 16 ... packed as uint2(final, half refl | half gi << 16) and a second uint2 with the lamp
// luminance: 12 B per pixel in total (x: final, y: refl | gi << 16, z: lamp).

ByteAddressBuffer   Final : register(t0);
RWByteAddressBuffer Thumb : register(u0);
RWByteAddressBuffer Refl  : register(u1);
RWByteAddressBuffer Gi    : register(u2);
RWByteAddressBuffer Lamp  : register(u3);

cbuffer Params : register(b0)
{
    uint W, H, Pitch;               // final image
    uint TW, TH;                    // thumbnail size
    uint Flags;                     // bit 0 reflections, bit 1 GI, bit 2 lamps bound and valid
    uint RW_, RH, RPitch;           // reflection output
    uint GW, GH, GPitch;            // GI output
    uint LW, LH, LPitch;            // lamp lighting
    uint Pad;
};

float3 Unpack(uint v)
{
    return float3(f16tof32((v & 0x7FFu) << 4), f16tof32(((v >> 11) & 0x7FFu) << 4), f16tof32(((v >> 22) & 0x3FFu) << 5));
}

uint Pack(float3 c)
{
    c = clamp(c, 0.0f, 65000.0f);
    const uint r = (f32tof16(c.r) >> 4) & 0x7FFu, g = (f32tof16(c.g) >> 4) & 0x7FFu, b = (f32tof16(c.b) >> 5) & 0x3FFu;
    return r | (g << 11) | (b << 22);
}

float Lum(float3 c) { return dot(c, float3(0.2126f, 0.7152f, 0.0722f)); }

// the average of 3 x 3 samples over the thumbnail pixel's footprint in a w x h source
float3 AverageFinal(uint2 t)
{
    float3 s = 0;
    [unroll] for (uint j = 0; j < 3; ++j)
        [unroll] for (uint i = 0; i < 3; ++i)
        {
            const uint x = min(uint((t.x + (i + 0.5f) / 3.0f) * W / TW), W - 1);
            const uint y = min(uint((t.y + (j + 0.5f) / 3.0f) * H / TH), H - 1);
            s += Unpack(Final.Load(y * Pitch + x * 4));
        }
    return s / 9.0f;
}

float AverageLum(RWByteAddressBuffer b, uint2 t, uint w, uint h, uint pitch)
{
    float s = 0;
    [unroll] for (uint j = 0; j < 3; ++j)
        [unroll] for (uint i = 0; i < 3; ++i)
        {
            const uint x = min(uint((t.x + (i + 0.5f) / 3.0f) * w / TW), w - 1);
            const uint y = min(uint((t.y + (j + 0.5f) / 3.0f) * h / TH), h - 1);
            s += Lum(Unpack(b.Load(y * pitch + x * 4)));
        }
    return s / 9.0f;
}

[numthreads(8, 8, 1)]
void main(uint3 tid : SV_DispatchThreadID)
{
    if (tid.x >= TW || tid.y >= TH)
        return;
    const uint2 t = tid.xy;
    const float3 f = AverageFinal(t);
    const float r = (Flags & 1u) ? AverageLum(Refl, t, RW_, RH, RPitch) : 0.0f;
    const float g = (Flags & 2u) ? AverageLum(Gi, t, GW, GH, GPitch) : 0.0f;
    const float l = (Flags & 4u) ? AverageLum(Lamp, t, LW, LH, LPitch) : 0.0f;
    const uint o = (t.y * TW + t.x) * 12;
    Thumb.Store3(o, uint3(Pack(f), f32tof16(r) | (f32tof16(g) << 16), f32tof16(l)));
}
