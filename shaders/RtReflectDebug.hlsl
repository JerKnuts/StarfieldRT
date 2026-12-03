// 0.2.25 (R2): RT reflection debug views, written over the game's probe specular (Indirect#0 SV_Target1).
// 0.2.27 (R4): mode 5 is the real thing: RT reflections composited through the game's own split-sum weighting.
// 0.2.29 (R5): mode 5 is two passes. `main` traces one GGX-sampled (glossy) ray per pixel into Rad; `Resolve`
// filters Rad with an edge-aware kernel sized by roughness and composites into Out.
// Runs right after GatherIndirect's full-screen draw. Output goes to a plugin buffer laid out as an R11G11B10
// texture footprint; the C++ side copies it into the game's specular target (RT1).
//
// Inputs (RT_FINDINGS "R1 survey"): GatherIndirect root table 4 = space4 G-buffer table, offset = register.
//   t1 normal (R10G10B10A2, .xy encoded view-space normal), t2 (.x AO, .y roughness), t6 depth (reversed Z, sky 0).
// PerSceneConstants (same CBV as the shadow pass): row 0 camera position, rows 13..16 inverse view-projection
// (camera-relative), rows 17..19 view -> world rotation (Indirect#0 rotates its normal with these).

RaytracingAccelerationStructure Scene   : register(t0, space1);
static const uint kSolidMask = 0x01u;  // 0.2.44: instance mask of solid geometry (glass is 0x02)
// 0.5.121: reflection, GI and glass reflection rays also see family 7 screens (0x08); shadow and camera rays don't.
static const uint kReflectMask = 0x09u;
Texture2D<float4>               GAlbedo : register(t0, space4);  // 0.2.27: albedo (sRGB view: reads linear)
Texture2D<float4>               GNormal : register(t1, space4);
Texture2D<float4>               GMat    : register(t2, space4);
Texture2D<uint>                 GType   : register(t4, space4);  // 0.2.27: material type (& 15)
Texture2D<float4>               GMatIdx : register(t5, space4);  // 0.2.65: .z x 255 = material table index (types 1/8), F8 dump only
Texture2D<float>                GDepth  : register(t6, space4);
Texture2D<float4>               BrdfLut : register(t13, space4); // 0.2.27: split-sum (A, B) at (N.V, roughness)
ByteAddressBuffer               GameSpec : register(t8, space1); // 0.2.27: copy of the game's probe specular (R11G11B10 footprint)
RWByteAddressBuffer             Out     : register(u0);
RWByteAddressBuffer             Rad     : register(u1);  // 0.2.29: 16 B/pixel: half rgb, half rough, f32 view dist, packed normal
// 0.2.26 (R3): scene records (global scene table) for hit shading. Bindless streams/textures via ResourceDescriptorHeap.
ByteAddressBuffer               Instances   : register(t1, space1);  // table +2, 96 B: +12 low 16 bits = tint index
ByteAddressBuffer               Lods        : register(t2, space1);  // table +4, 20 B, 4 per instance
ByteAddressBuffer               Meshes      : register(t3, space1);  // table +5, 52 B
ByteAddressBuffer               Tints       : register(t4, space1);  // table +6, 32 B: dword 0 = tint RGB (bytes 2,1,0)
ByteAddressBuffer               IndexPool   : register(t5, space1);  // table +7, uint16 indices
ByteAddressBuffer               Materials   : register(t6, space1);  // table +11, CommonMaterialEntry 288 B
ByteAddressBuffer               TextureSets : register(t7, space1);  // table +27, 40 B: +0 albedo texture heap index
ByteAddressBuffer               VegMaterials : register(t9, space1);  // 0.2.49: table +13, vegetation entries 368 B (alpha test)
ByteAddressBuffer               AlphaParams  : register(t10, space1); // 0.2.49: table +28, alpha params 32 B
SamplerState                    LinearWrap  : register(s0);
SamplerState                    LinearClamp : register(s1);

cbuffer ContactData : register(b2)
{
    float4 ContactRows[6];   // row 5 = direction toward the sun, camera space
};

// 0.2.58: the game's local lights (TiledDeferredLight cb2 space4, 64 KB = 512 lights x 8 rows, positions in camera space:
// x right, y up, z forward). LightCounts = its t0 space4 (48 B): [+0,+4) point, [+8,+12) box-bounded directional,
// [+16,+20) spot light index ranges. Layout decoded from PSO 11809 (see RT_FINDINGS.md "Local lights").
cbuffer LocalLightData : register(b3)
{
    float4 LightRows[4096];
};
ByteAddressBuffer LightCounts : register(t11, space1);
// 0.3.3: last frame's final lit image, 8 B per pixel: R11G11B10 colour (radiance x exposure), f32 view distance (1e9 = sky).
// Captured after the OIT composite (glass included); GI rays that hit something visible last frame take its real colour:
// neon signs, screens and lit walls light their surroundings (and it is a free extra bounce).
ByteAddressBuffer PrevFrame : register(t12, space1);

cbuffer PerScene : register(b0)
{
    float4 PerSceneRows[313];  // 0.2.27: rows 311..312 = exposure (Indirect#0 multiplies its specular by it)
};

cbuffer Params : register(b1)
{
    uint2 Size;          // output (RT1) size in pixels
    uint  Mode;          // 1 world normal, 2 mirror hit (instance colour, darker with distance), 3 roughness,
                         // 4 (0.2.26) RT reflection colour: albedo x tint x (sun x shadow + ambient) at the hit
    uint  PitchBytes;    // row pitch of the output footprint (256-aligned)
    float MaxDistance;   // mirror ray length, world units
    float Scale;         // output brightness
    uint  MaterialCount; // entries readable in Materials (0 = no records: grey hits)
    uint  Flags;         // bit 0 = sun direction valid; bit 1 (0.2.31) = replace the game's reflections everywhere;
                         // bit 2 (0.2.34) = no sun shadow rays at reflection hits (low quality)
    float SunIntensity;  // 0.2.26: placeholder lighting until R4 calibrates against the game's units
    float Ambient;
    float FadeStart;     // 0.2.27: roughness where RT starts fading back to the game's probe reflection
    float FadeEnd;       //         roughness where only the probe reflection is left
    float ProbeAmbient;  //         hit lighting: share of the probe radiance used as ambient
    float MinWeight;     // 0.2.28: skip the ray where the game's reflection weight W x k is below this (too faint to see)
    uint  Frame;         // 0.2.29: changes the glossy ray pattern every frame
    float BlurPx;        // 0.2.29: filter radius in pixels at roughness 1 (scaled by sqrt(roughness))
    uint  TraceScale;    // 0.2.34: 1 = a ray per pixel, 2 = a ray per 2x2 block (position rotates every frame)
    uint  SmoothTypes;   // 0.2.46: bit n set = G-buffer material type n is glass: its roughness is scaled by GlassRoughScale
    float GlassRoughScale;
    uint  VegMaterialCount;  // 0.2.49: entries readable in VegMaterials (alpha test)
    uint  AlphaParamsCount;  // 0.2.49: entries readable in AlphaParams
    uint  GlassDepthIndex;   // 0.2.51 (G3): heap index of the full-res depth SRV (OIT composite table 3 +0)
    uint  GlassMomentIndex;  // 0.2.51: heap index of the half-res b0 moment SRV (R32_FLOAT, table 3 +2)
    float GlassStrength;     // 0.2.51: scales the glass reflection (1 = physical Fresnel)
    float GlassMinCoverage;  // 0.2.51: b0 (optical depth) below this = no see-through surface at the pixel
    float LocalLightScale;   // 0.2.58: brightness of the game's local lights at reflection hits (Flags bit 4 = lights bound)
    uint  LocalShadowMax;    // 0.2.58: shadow rays per hit for local lights (the first few that contribute get one)
                             // 0.3.6: bits 0..7 = that count (0.4.5: the RT lamp pass), bit 8 = emission model (0 adaptive,
                             //        1 luminous emittance), bits 9..12 (0.4.5) = shadow rays per hit for lamps at
                             //        reflection / GI hits,
                             //        bits 16..31 = emission scale (half float; 0 = material emission off)
};

// 0.5.71: view distance stored in PrevFrame for a reflection lookup. Pixels covered by smoke or glass are stored as
// -(dist + 10): with Flags bit 12 (smoke in reflections) they are used, smoke included; otherwise they never match.
float PrevDistance(uint bits)
{
    const float d = asfloat(bits);
    return ((Flags & 4096u) && d < -5.0f) ? -d - 10.0f : d;
}

// 0.5.104: fade-in after a load. Flags bits 24..31 = how far RT has faded in (0 = the game's image, 255 = full RT).
// Reflections, GI and thin glass blend from the game's result to RT over about 0.75 s instead of popping on.
float RtFade()
{
    return float(Flags >> 24) / 255.0f;
}

static const uint kBindlessBase = 32768;
// 0.3.7: material records can be half-written right after a load; a texture index past the descriptor heap (98304
// entries in this game) is undefined behaviour on the GPU, so such indices are treated as "no texture".
static const uint kMaxHeapIndex = 98304;

uint LoadU16(ByteAddressBuffer b, uint byteAddr)
{
    const uint w = b.Load(byteAddr & ~3u);
    return (byteAddr & 2u) ? (w >> 16) : (w & 0xFFFFu);
}

// 0.2.49: reflection rays run the shadow pass's alpha test. Without it, leaf cards (palms, plants, fences) were
// reflected as solid slabs: the smeared yellow-green streaks on the plaza doors.
#define RT_ALPHA_SHARED_DEFS
#define AlphaSampler LinearWrap
#define RT_RIGID_LOD1 ((Flags >> 21) & 1u)  // 0.5.184
#include "AlphaTest.hlsli"
// Traverses `q`, committing alpha-tested candidates only where they are solid (at most 32 per ray: past that the
// candidate counts as solid, as in the shadow pass, so a ray through dense foliage cannot run for long).
// 0.2.67: candidates on the player's own body (hit group 1) are skipped within 0.45 m of the camera (the head the game
// hides in first person) and otherwise count as solid.
// 0.5.12: characters (hit group 2) don't block rays within kCharSelfGap of the ray start (their own skinned copy).
static const float kCharSelfGap = 0.2f;
#define PROCEED_ALPHA(q) { uint cand_ = 0; while (q.Proceed()) { if (q.CandidateType() == CANDIDATE_NON_OPAQUE_TRIANGLE) { \
    if (++cand_ > 32) q.CommitNonOpaqueTriangleHit(); /* 0.3.2: player candidates count toward the cap too */ \
    else if (q.CandidateInstanceContributionToHitGroupIndex() == 2u) { \
        if (q.CandidateTriangleRayT() > kCharSelfGap && AlphaPasses(q.CandidateInstanceID(), q.CandidatePrimitiveIndex(), q.CandidateTriangleBarycentrics())) \
            q.CommitNonOpaqueTriangleHit(); \
    } else if (q.CandidateInstanceContributionToHitGroupIndex() == 1u) { \
        /* 0.5.49: the first-person player casts no shadow (our copy isn't animated in first person: a T-pose shadow) */ \
    } else if (AlphaPasses(q.CandidateInstanceID(), q.CandidatePrimitiveIndex(), q.CandidateTriangleBarycentrics())) \
        q.CommitNonOpaqueTriangleHit(); } } }
// 0.4.4: reflection, GI and glass rays skip the first-person player body (hit group 1) entirely: the game doesn't
// animate it in first person, so our copy stood in a T-pose and showed up in windows and floors. Shadow rays keep it.
#define PROCEED_ALPHA_NOPLAYER(q) { uint cand_ = 0; while (q.Proceed()) { if (q.CandidateType() == CANDIDATE_NON_OPAQUE_TRIANGLE) { \
    if (++cand_ > 64) q.Abort(); /* safety cap, counts every candidate (0.3.2 hang) */ \
    else if (q.CandidateInstanceContributionToHitGroupIndex() == 1u) { /* the player: never */ } \
    else if (q.CandidateInstanceContributionToHitGroupIndex() == 2u && q.CandidateTriangleRayT() <= kCharSelfGap) { /* 0.5.12 */ } \
    else if (cand_ > 32 || AlphaPasses(q.CandidateInstanceID(), q.CandidatePrimitiveIndex(), q.CandidateTriangleBarycentrics())) \
        q.CommitNonOpaqueTriangleHit(); } } }

// 0.5.137: a GI ray that hits the BACK face of a solid (not alpha-tested) object, not a character, passes through it. The
// game culls back faces, so from that side the object is drawn nowhere: what the ray "sees" is whatever lies behind it.
// Probe on a New Atlantis walkway at night: all 15 GI rays from the floor hit the underside (back faces) of a 16 m object
// above it (instance 8819, material 6) that the game never draws, and shaded it with its yellow material: a yellow band on
// the floor. Alpha-tested cards (leaves) keep their back faces: they are drawn two-sided.
bool GiPassesBackFace(uint inst, uint hitGroup)
{
    if (hitGroup == 2u)
        return false;
    AlphaMaterial m;
    return !LoadAlphaMaterial(inst, m);
}

// 0.5.44: RT lamp shadow ray. A layer lying right on the shaded surface (the cover sheet over posters, instance 1445 in
// the Jemison probe, hit at 0.00-0.01 m by every lamp) blocked all lamps, so posters went dark. A hit within
// kLampCoverGap of the start is looked past once; anything behind it still blocks. Returns the blocking distance, or -1.
// 0.5.45: also passes a back-face hit within 0.1 m + 2% of the view distance (as reflections do since 0.5.33): past the
// game's level-of-detail switch the drawn wall is a simpler mesh than our RT copy, the ray started inside our copy and
// hit its inner face, so lamps lit posters only inside a circle around the camera.
// 0.5.243: 0.03 m (was 0.1): objects standing on a floor (a chair's foot, 0.5.242 probe) were skipped within 10 cm of the
// floor point, so their lamp shadow started a couple of inches away from them. The cover sheet sat within 0.01 m.
static const float kLampCoverGap = 0.03f;
float3 GeometricNormal(uint instance, uint prim, float3x4 o2w, float3 dir);  // defined with the glass pass

// 0.5.78: surfN = the shaded surface's normal. A FRONT-face hit within the self-gap that lies parallel to it is the
// surface's own full-detail copy (past the game's LOD switch): passed, as reflections do since 0.5.76. Ryujin lobby probe:
// a wall 14.8 m away had two lamps blocked at 0.14-0.16 m, so the wall went dark beyond a circle around the camera.
// 0.5.80: the object drawn at a pixel (camera ray to posRel, camera-relative), for self-hit tests. 0xFFFFFFFF = none.
uint PixelInstance(float3 posRel)
{
    const float d = length(posRel);
    RayDesc cr;
    cr.Origin = PerSceneRows[0].xyz;
    cr.Direction = posRel / max(d, 1e-4f);
    cr.TMin = 0.0f;
    cr.TMax = d * 1.05f + 0.5f;
    RayQuery<RAY_FLAG_SKIP_PROCEDURAL_PRIMITIVES> cq;
    cq.TraceRayInline(Scene, RAY_FLAG_NONE, kSolidMask, cr);
    uint c = 0;
    while (cq.Proceed())
    {
        if (cq.CandidateType() == CANDIDATE_NON_OPAQUE_TRIANGLE)
        {
            if (++c > 64) cq.Abort();
            else if (cq.CandidateInstanceContributionToHitGroupIndex() != 1u) cq.CommitNonOpaqueTriangleHit();
        }
    }
    return cq.CommittedStatus() == COMMITTED_TRIANGLE_HIT ? cq.CommittedInstanceID() : 0xFFFFFFFFu;
}

// 0.5.179: the object the lamp shadow ray starts inside: a camera ray searched only around the depth distance (no plain
// glass) that hits an object clearly in front of the depth point. A coarse distance shell the game doesn't draw up
// close (RT08: a 16 m shell 9-20 cm in front of a wall panel, swapping detail levels) blocked a spotlight from the
// panel 0.55 m out, just past the self-gap, in one of its versions: the panel flashed lit. 0xFFFFFFFF = none.
uint PixelShell(float3 posRel)
{
    const float d = length(posRel);
    const float tol = max(0.15f, d * 0.05f);
    RayDesc cr;
    cr.Origin = PerSceneRows[0].xyz;
    cr.Direction = posRel / max(d, 1e-4f);
    cr.TMin = max(d - tol, 0.0f);
    cr.TMax = d;
    RayQuery<RAY_FLAG_SKIP_PROCEDURAL_PRIMITIVES> cq;
    cq.TraceRayInline(Scene, RAY_FLAG_NONE, 0x01u, cr);
    uint c = 0;
    while (cq.Proceed())
    {
        if (cq.CandidateType() == CANDIDATE_NON_OPAQUE_TRIANGLE)
        {
            if (++c > 64) cq.Abort();
            else if (cq.CandidateInstanceContributionToHitGroupIndex() != 1u) cq.CommitNonOpaqueTriangleHit();
        }
    }
    return cq.CommittedStatus() == COMMITTED_TRIANGLE_HIT && cq.CommittedRayT() < d - (0.02f + d * 0.002f)
               ? cq.CommittedInstanceID() : 0xFFFFFFFFu;
}

// 0.5.80: selfInst = the object drawn at the pixel (0xFFFFFFFE = not looked up yet; found lazily with a camera ray, only
// when a hit lands inside the self-gap). A hit inside the gap on that same object is passed too, whatever way it faces:
// a poster 10 m away had its lamps blocked at 0.13 m by its own frame (Ryujin lobby probe), which isn't parallel to it.
// 0.5.232: RAY_FLAG_CULL_NON_OPAQUE while the on-screen lamp pass traces (alpha-tested surfaces and characters are covered
// by LampAlphaBlocked there, aimed at the lamp centre: hard shadows for grates and fences along the whole way).
static uint g_lampRayFlags = RAY_FLAG_NONE;
float LampShadowHit(float3 origin, float3 dir, float range, float viewDist, float3 surfN, float3 posRel, inout uint selfInst,
                    out uint hitInst)
{
    hitInst = 0xFFFFFFFFu;
    uint shellInst = 0xFFFFFFFEu;  // 0.5.179: found lazily, on the first back-face hit
    const float selfGap = 0.1f + viewDist * 0.02f;
    RayDesc sray;
    sray.Origin = origin;
    sray.Direction = dir;
    sray.TMin = 0.0f;
    sray.TMax = range;
    RayQuery<RAY_FLAG_ACCEPT_FIRST_HIT_AND_END_SEARCH | RAY_FLAG_SKIP_PROCEDURAL_PRIMITIVES> sq;
    // 0.5.82: up to 8 tries (was 3): a poster is several layers of one object (cover, frame, backing), and after two
    // skips the third self-hit still counted as a shadow (probe: blocked at 0.20 m by the poster itself, 13 m away).
    // 0.5.173: the first trace accepts any hit, not the nearest; after the first self-hit to pass, the ray is traced again
    // from the start for the nearest hit (as the sun's TraceSun), so nothing between the start and that hit is skipped.
    RayQuery<RAY_FLAG_SKIP_PROCEDURAL_PRIMITIVES> nq;
    bool nearest = false;
    [loop] for (uint tries = 0; tries < 8; ++tries)
    {
        bool hit, front;
        float t;
        uint prim, group;  // 0.5.186: + hit group
        float3x4 o2w;
        if (nearest)
        {
            nq.TraceRayInline(Scene, g_lampRayFlags, kSolidMask, sray);
            PROCEED_ALPHA(nq)
            hit = nq.CommittedStatus() == COMMITTED_TRIANGLE_HIT;
            t = nq.CommittedRayT();
            hitInst = nq.CommittedInstanceID();
            front = nq.CommittedTriangleFrontFace();
            group = nq.CommittedInstanceContributionToHitGroupIndex();
            prim = nq.CommittedPrimitiveIndex();
            o2w = nq.CommittedObjectToWorld3x4();
        }
        else
        {
            sq.TraceRayInline(Scene, g_lampRayFlags, kSolidMask, sray);
            PROCEED_ALPHA(sq)
            hit = sq.CommittedStatus() == COMMITTED_TRIANGLE_HIT;
            t = sq.CommittedRayT();
            hitInst = sq.CommittedInstanceID();
            front = sq.CommittedTriangleFrontFace();
            group = sq.CommittedInstanceContributionToHitGroupIndex();
            prim = sq.CommittedPrimitiveIndex();
            o2w = sq.CommittedObjectToWorld3x4();
        }
        if (!hit)
            return -1.0f;
        // 0.5.186: a back face of a giant block or a ground tile (hit group 3) never blocks lamp light, as for the sun.
        // 0.5.188: nor does its front face. Lamps are local, and these coarse stand-ins sit up to a metre off what the game
        // draws. Cydonia probes: a >150 m stand-in (instance 142625, family 6) ran 0.17-0.40 m above a floor and blocked a
        // spotlight there: a long curved shadow line.
        bool skip = t <= kLampCoverGap || group == 3u || (!front && t < selfGap);
        // 0.5.243: and only if the hit lies (nearly) in the shaded surface's own plane: a duplicate of the surface is within a
        // few cm of it, while a chair's foot plate, parallel to the floor but standing on it, is not the floor.
        if (!skip && t < selfGap && abs(t * dot(dir, surfN)) < 0.01f + viewDist * 0.006f)
            skip = abs(dot(GeometricNormal(hitInst, prim, o2w, dir), surfN)) > 0.8f;
        if (!skip && t < selfGap)
        {
            if (selfInst == 0xFFFFFFFEu)
                selfInst = PixelInstance(posRel);
            skip = hitInst == selfInst;
        }
        if (!skip && !front)
        {
            if (shellInst == 0xFFFFFFFEu)
                shellInst = PixelShell(posRel);  // 0.5.179
            skip = hitInst == shellInst;
        }
        if (!skip || tries == 7)
            return t;
        if (!nearest)
        {
            nearest = true;  // same ray again, nearest hit first
            continue;
        }
        sray.TMin = t + 0.02f;
        if (sray.TMin >= range)
            return -1.0f;
    }
    return -1.0f;
}

// 0.5.47: GI probe (Numpad .): 15 GI rays from the centre surface, traced as GiTrace does. At dl: 'GIRY', raw N.V (the
// G-buffer normal against the direction to the camera; < 0 = facing away), view distance, flipped (1/0); then per ray
// (16 B): hit t (-1 = miss), front face | hit group << 1 | skipped self-hits << 4, instance, dot(direction, normal).
void DumpGiRays(uint dl, float3 posRel, float3 nRaw, float viewDist)
{
    const float3 toCam = -posRel / max(viewDist, 1e-4f);
    const float nv = dot(nRaw, toCam);
    const bool flip = nv < -0.25f;
    const float3 n = flip ? -nRaw : nRaw;
    Rad.Store4(dl, uint4(0x59524947u, asuint(nv), asuint(viewDist), flip ? 1u : 0u));
    const float3 up = abs(n.z) < 0.999f ? float3(0, 0, 1) : float3(1, 0, 0);
    const float3 tx = normalize(cross(up, n));
    const float3 ty = cross(n, tx);
    const float selfGap = 0.1f + viewDist * 0.02f;
    uint selfInst = 0xFFFFFFFFu;  // 0.5.48: as GiTrace finds it
    {
        RayDesc cr;
        cr.Origin = PerSceneRows[0].xyz;
        cr.Direction = posRel / max(viewDist, 1e-4f);
        cr.TMin = max(0.05f, viewDist - 0.5f);
        cr.TMax = viewDist + 0.3f;
        RayQuery<RAY_FLAG_FORCE_OPAQUE | RAY_FLAG_SKIP_PROCEDURAL_PRIMITIVES> cq;
        cq.TraceRayInline(Scene, RAY_FLAG_NONE, kSolidMask, cr);
        cq.Proceed();
        if (cq.CommittedStatus() == COMMITTED_TRIANGLE_HIT)
            selfInst = cq.CommittedInstanceID();
    }
    [loop] for (uint i = 0; i < 15; ++i)
    {
        const float2 u = frac(float2(0.5f, 0.5f) + float(i) * float2(0.6180340f, 0.7548777f));
        const float r = sqrt(u.x), phi = 2.0f * 3.14159265f * u.y;
        const float3 dir = normalize(tx * (r * cos(phi)) + ty * (r * sin(phi)) + n * sqrt(max(1.0f - u.x, 0.0f)));
        RayDesc ray;
        ray.Origin = PerSceneRows[0].xyz + posRel + n * (0.05f + viewDist * 0.002f);
        ray.Direction = dir;
        ray.TMin = 0.0f;
        ray.TMax = 100.0f;
        RayQuery<RAY_FLAG_SKIP_PROCEDURAL_PRIMITIVES> rq;
        uint skipped = 0;
        [loop] for (uint tries = 0; tries < 4; ++tries)
        {
            rq.TraceRayInline(Scene, RAY_FLAG_NONE, kSolidMask, ray);
            PROCEED_ALPHA_NOPLAYER(rq)
            if (tries < 3 && rq.CommittedStatus() == COMMITTED_TRIANGLE_HIT &&
                ((rq.CommittedRayT() < selfGap && (!rq.CommittedTriangleFrontFace() || rq.CommittedInstanceID() == selfInst)) ||
                 (!rq.CommittedTriangleFrontFace() && GiPassesBackFace(rq.CommittedInstanceID(), rq.CommittedInstanceContributionToHitGroupIndex())) ||
                 (rq.CommittedInstanceContributionToHitGroupIndex() == 3u && rq.CommittedRayT() < 1.5f)))  // 0.5.188: near stand-in hits
            {
                ray.TMin = rq.CommittedRayT() + 0.01f;
                ++skipped;
                continue;
            }
            break;
        }
        const bool hit = rq.CommittedStatus() == COMMITTED_TRIANGLE_HIT;
        Rad.Store4(dl + 16 + i * 16, uint4(asuint(hit ? rq.CommittedRayT() : -1.0f),
            hit ? ((rq.CommittedTriangleFrontFace() ? 1u : 0u) | (rq.CommittedInstanceContributionToHitGroupIndex() << 1) | (skipped << 4)) : (skipped << 4),
            hit ? rq.CommittedInstanceID() : 0xFFFFFFFFu, asuint(dot(dir, nRaw))));
    }
}

uint3 TriangleIndices(uint meshB, uint prim)
{
    const uint firstIndex = Meshes.Load(meshB + 36);
    return uint3(LoadU16(IndexPool, (firstIndex + prim * 3) * 2), LoadU16(IndexPool, (firstIndex + prim * 3 + 1) * 2),
                 LoadU16(IndexPool, (firstIndex + prim * 3 + 2) * 2));
}

float3 LoadPosition(ByteAddressBuffer vb, uint base, uint i)
{
    const uint a = base + i * 6;
    const uint x = LoadU16(vb, a), y = LoadU16(vb, a + 2), z = LoadU16(vb, a + 4);
    return float3(int(x << 16) >> 16, int(y << 16) >> 16, int(z << 16) >> 16);
}

float3 SunDirectionWorld()
{
    const float3 f = normalize(PerSceneRows[16].xyz);
    const float3 r = normalize(PerSceneRows[13].xyz - dot(PerSceneRows[13].xyz, f) * f);
    const float3 u = cross(r, f);
    const float3 v = ContactRows[5].xyz;
    return normalize(r * v.x + u * v.y + f * v.z);
}

// Albedo at a hit, the G-buffer shader's way (StandardMaterial PSO 12209): texture set (material +116) entry +0,
// UV set from material +112 bit 0, UV = uv * half2(+168) + half2(+172), times the per-instance tint.
// 0.2.32: texture level from a ray cone (Akenine-Moller et al. 2019): footprint width at the hit times the triangle's
// texel density (texels per world unit, from its UV area x texture size over its world area).
// 0.3.6: also returns the material's own light (emission, scene units = radiance) for family-0 materials. Emission block
// of CommonMaterialEntry (decoded from Neon F8 dumps): +0 luminous emittance (float), +4 exposure offset (EV), +8 max
// offset, +16 flags (0 = no emission), +28 tint (RGB = bytes 2,1,0). Emissive texture = texture set +24.
float3 HitAlbedo(uint instance, uint meshB, uint3 idx, float2 bary, float coneWidth, float worldArea, float invExposure,
                 out float3 emission)
{
    emission = 0.0f;
    const uint bucket = Lods.Load(instance * 80);  // 0.5.218: entry 0 again (see LoadAlphaMaterial)
    const uint material = (bucket >> 13) & 0x7FFFu, type = bucket & 0x1Fu;
    float3 albedo = (type == 3) ? float3(0.25f, 0.32f, 0.18f) : float3(0.5f, 0.5f, 0.5f);  // no material: grey / foliage green
    if (type == 0 && material < MaterialCount)
    {
        const uint b = material * 288;
        const uint texSet = Materials.Load(b + 116);
        const uint tex = TextureSets.Load(texSet * 40);
        const uint uvHandle = Meshes.Load(meshB + ((Materials.Load(b + 112) & 1u) ? 8 : 4));
        if (tex != 0 && tex < kMaxHeapIndex && (uvHandle & 0x3FFFu) >= 8)  // 0.3.7: bounds
        {
            ByteAddressBuffer uvBuf = ResourceDescriptorHeap[kBindlessBase + (uvHandle & 0x3FFFu)];
            const uint uvBase = (uvHandle >> 6) & 0xFFFF00u;
            const float w[3] = { 1.0f - bary.x - bary.y, bary.x, bary.y };
            float2 uv = 0, tuv[3];
            [unroll] for (uint j = 0; j < 3; ++j)
            {
                const uint h = uvBuf.Load(uvBase + idx[j] * 4);
                tuv[j] = float2(f16tof32(h), f16tof32(h >> 16));
                uv += w[j] * tuv[j];
            }
            const uint sc = Materials.Load(b + 168), of = Materials.Load(b + 172);
            const float2 scale = float2(f16tof32(sc >> 16), f16tof32(sc));
            uv = uv * scale + float2(f16tof32(of >> 16), f16tof32(of));
            Texture2D<float4> albedoTex = ResourceDescriptorHeap[tex];
            uint tw, th, levels;
            albedoTex.GetDimensions(0, tw, th, levels);
            const float2 e1 = (tuv[1] - tuv[0]) * scale, e2 = (tuv[2] - tuv[0]) * scale;
            const float texelArea = abs(e1.x * e2.y - e1.y * e2.x) * float(tw) * float(th);
            float mip = 0.0f;
            if (worldArea > 1e-12f && texelArea > 0.0f)
                mip = log2(max(coneWidth * sqrt(texelArea / worldArea), 1e-6f));
            albedo = albedoTex.SampleLevel(LinearWrap, uv, clamp(mip, 0.0f, float(levels) - 1.0f)).rgb;
            const float emScale = f16tof32(LocalShadowMax >> 16);
            if (emScale > 0.0f && Materials.Load(b + 16) != 0u)
            {
                const uint tw2 = Materials.Load(b + 28);
                const float3 tint = float3((tw2 >> 16) & 0xFFu, (tw2 >> 8) & 0xFFu, tw2 & 0xFFu) / 255.0f;
                const uint emTex = TextureSets.Load(texSet * 40 + 24);
                float3 em = 1.0f.xxx;
                if (emTex >= 32u && emTex < kMaxHeapIndex)  // small indices are the engine's default (placeholder) textures
                {
                    Texture2D<float4> emT = ResourceDescriptorHeap[emTex];
                    em = emT.SampleLevel(LinearWrap, uv, clamp(mip, 0.0f, float(levels) - 1.0f)).rgb;
                }
                const float lum = asfloat(Materials.Load(b + 0)), ev = asfloat(Materials.Load(b + 4));
                const float strength = (LocalShadowMax & 0x100u)
                    ? max(lum, 0.0f) * 0.0795775f                             // 0.5.122: luminous emittance / 4 pi (radiance; a probe:
                                                                               // lum 95.5 -> 7.6, the game showed 7.75)
                    : exp2(clamp(ev, -16.0f, 16.0f)) * invExposure;            // adaptive: fixed brightness on screen
                emission = tint * em * strength * emScale;
                if (!all(isfinite(emission))) emission = 0.0f;
            }
        }
    }
    const uint tint = Tints.Load((Instances.Load(instance * 96 + 12) & 0xFFFFu) * 32);
    return albedo * float3((tint >> 16) & 0xFFu, (tint >> 8) & 0xFFu, tint & 0xFFu) / 255.0f;
}

// Positive floats only (debug colours): float -> half bits -> drop low mantissa bits.
uint PackR11G11B10(float3 c)
{
    c = clamp(c, 0.0f, 65000.0f);
    const uint r = (f32tof16(c.r) >> 4) & 0x7FFu;
    const uint g = (f32tof16(c.g) >> 4) & 0x7FFu;
    const uint b = (f32tof16(c.b) >> 5) & 0x3FFu;
    return r | (g << 11) | (b << 22);
}

float3 HashColour(uint v)
{
    v ^= v >> 16; v *= 0x7feb352du; v ^= v >> 15; v *= 0x846ca68bu; v ^= v >> 16;
    return float3(v & 0xFFu, (v >> 8) & 0xFFu, (v >> 16) & 0xFFu) / 255.0f * 0.8f + 0.2f;
}

// Indirect#0's decode: v = xy*4-2, f = dot(v,v)/4, n = (v*sqrt(1-f), -(1-dot(v,v)/2)) in view space.
float3 DecodeNormalWorld(float2 xy)
{
    const float2 v = xy * 4.0f - 2.0f;
    const float d = dot(v, v);
    float3 n = float3(v * sqrt(max(1.0f - d * 0.25f, 0.0f)), -(1.0f - d * 0.5f));
    n = normalize(n);
    return normalize(n.x * PerSceneRows[17].xyz + n.y * PerSceneRows[18].xyz + n.z * PerSceneRows[19].xyz);
}

float3 UnpackR11G11B10(uint v)
{
    return float3(f16tof32((v & 0x7FFu) << 4), f16tof32(((v >> 11) & 0x7FFu) << 4), f16tof32(((v >> 22) & 0x3FFu) << 5));
}

// 0.2.32: angle one screen pixel covers. PerScene row 27.y = tan(vertical half FOV) (row 26.x = horizontal).
float PixelAngle()
{
    return 2.0f * PerSceneRows[27].y / float(Size.y);
}

// Indirect#0's exposure: row 311.y if set, else row 311.z / max(1.2 * row 311.x, eps); clamped to row 312 (.y, .z).
float Exposure()
{
    const float4 a = PerSceneRows[311], b = PerSceneRows[312];
    const float e = (a.y > 1e-10f) ? a.y : a.z / max(a.x * 1.2f, 1e-4f);
    return clamp(e, b.y, b.z);
}

// Radiance leaving a mirror-ray hit, toward the ray origin. `ambient` is the light that isn't the sun.
// `cone` = (width at the ray origin, spread angle): the ray's footprint for texture filtering (0.2.32).
// 0.4.4: pow(0, 0) is NaN on the GPU (exp2(log2(0) * 0)). The game's face lights are spots with a 0 cone exponent:
// every pixel outside their cone went NaN, and NaN turns a pixel black (16x16 black squares around heads).
float SafePow(float x, float y)
{
    return (x <= 0.0f) ? (y <= 0.0f ? 1.0f : 0.0f) : pow(x, y);
}

// 0.5.223: moved up from the RT lamp pass so reflection / GI hits use the same lamp maths.
// Decodes light i (camera-space record) into: position (camera space), axis, falloff parameters. Returns false if the
// record isn't a plausible light.
struct DlLight
{
    float3 pos, axis, colour;
    float  k, nearOff, pHi, pLo, r4x, r4y, coneEnd;
    bool   noInvSq;
    uint   channels;  // 0.4.4: row 0.y, light-channel mask (ANDed with the pixel's G-buffer type word bits 4..7)
    bool   gameShadow;  // 0.5.38: row 0.x bit 20 = the game casts shadows from this lamp (has shadow data in cb0)
};

bool DlLoad(uint i, out DlLight l)
{
    const uint row = i * 8;
    const uint4 r0 = asuint(LightRows[row]);
    const float4 r1 = LightRows[row + 1], r2 = LightRows[row + 2], r3 = LightRows[row + 3], r4 = LightRows[row + 4];
    const uint r5w = asuint(LightRows[row + 5].w);
    l.pos = r2.xyz;
    l.axis = r1.xyz;
    l.nearOff = r1.w;
    l.colour = r3.xyz;
    l.k = asfloat(r0.z);
    l.pHi = f16tof32(r5w >> 16);
    l.pLo = f16tof32(r5w & 0xFFFFu);
    l.r4x = r4.x;
    l.r4y = r4.y;
    l.coneEnd = LightRows[row + 6].w;
    l.noInvSq = (r0.w & 1u) != 0;
    l.channels = r0.y;
    l.gameShadow = ((r0.x >> 20) & 1u) != 0;
    return l.k >= 0.0f && l.k < 1.0e8f && all(l.colour >= 0.0f) && max(l.colour.r, max(l.colour.g, l.colour.b)) < 1.0e6f &&
           all(isfinite(l.pos));
}

// Irradiance-scale attenuation and direction (camera space) of light `l` of `type` at camera-space point P, as the game
// computes it. range = shadow-ray length.
// 0.5.229: where the 0.5.42 "last 30%" skip ends: the 0.5.39 stop short of the fixture (near offset + 0.1, at least 0.3 m).
// Between range and this, only alpha-tested surfaces (grates, fences, leaves) block (LampTailBlocked).
static float g_dlTailEnd = 0.0f;
static float FlashlightFade = 1.5f;  // 0.5.248: fade exponent for spots without distance falloff (the flashlight); 0 = off
static float FlashlightScale = 0.3f;  // 0.5.248: their brightness (owner's RT on/off shots: RT drew a saturated white disc,
                                      // the game a dim soft beam; it dims it with the projected pattern we don't apply)
// 0.5.247: the flashlight / helmet lamp: a spot lamp at the camera (within 1.2 m; lamp records are camera-relative) that
// points the way the camera looks. The game doesn't shadow it, so RT lamps passed it through walls and objects; it now
// gets shadow rays like the lamps the game shadows.
bool IsCameraLamp(uint type, float3 pos, float3 axis)
{
    return type == 2u && dot(pos, pos) < 1.44f && axis.z > 0.8f;
}
static const float3 kFlashlightOffset = float3(0.22f, -0.18f, 0.0f);  // 0.5.249: right, down (metres, camera space)
float DlAtten(uint type, DlLight l, float3 P, out float3 L, out float range)
{
    g_dlTailEnd = 0.0f;
    // 0.5.249: the first-person flashlight shines from the shoulder, not from the eye. At the camera (it sits ~0.15 m in front
    // of it) every shadow it casts falls straight behind its object, where the object hides it: RT shadows were there but
    // never visible (owner: "it does not cast shadows from things"). Camera space: x right, y up, z forward.
    if (IsCameraLamp(type, l.pos, l.axis))
        l.pos += kFlashlightOffset;
    const float3 d = l.pos - P;
    const float dist2 = dot(d, d);
    float att;
    if (type == 1)
    {
        const float along = dot(-d, l.axis);
        const float a = saturate((along - l.nearOff) * 2.0f);
        const float fall = saturate(1.0f - SafePow(max(l.k * along * along, 0.0f), l.pHi));
        const float rad = length(cross(l.axis, -d));
        const float t = saturate((rad - l.r4y) / (l.r4x - l.r4y));
        const float radial = SafePow(max(t * t * (3.0f - 2.0f * t), 0.0f), l.pLo);
        att = (l.noInvSq ? 1.0f : 1.0f / (along * along + 1.0f)) * (3.0f - 2.0f * a) * (a * fall) * (a * fall) * radial;
        L = -l.axis;
        range = 2000.0f;
        g_dlTailEnd = range;  // 0.5.232
    }
    else
    {
        const float dist = sqrt(dist2);
        L = d / max(dist, 1e-4f);
        const float fall = saturate(1.0f - SafePow(max(l.k * dist2, 0.0f), l.pHi));
        att = (l.noInvSq ? 1.0f : 1.0f / (dist2 + 1.0f)) * fall * fall;
        if (type == 2)
        {
            const float along = dot(-d, l.axis);
            const float a = saturate((along - l.nearOff) * 2.0f);
            const float cosA = saturate(dot(-L, l.axis));
            float cone = saturate(SafePow(saturate((cosA - l.r4y) / max(l.coneEnd - l.r4y, 1e-4f)), l.pLo));
            // 0.5.248: the flashlight (a spot without distance falloff, noInvSq: probe 21:14, flags 0xc710000, cone 25 deg with
            // full strength out to 16.5 deg, exponent 0.33) drew a flat, hard-edged bright disc: the game softens it with a
            // projected pattern we don't apply. Such spots fade smoothly from the centre to the cone's edge instead.
            if (l.noInvSq && FlashlightFade > 0.0f)
            {
                const float tt = saturate((cosA - l.r4y) / max(1.0f - l.r4y, 1e-4f));
                // 0.5.257: multiplied into the game's cone instead of replacing it. Replacing it spread a red lamp of the same
                // kind (narrow inner cone, wide outer cone: a laser dot or a beacon) over its whole outer cone, which turned
                // glossy and metal surfaces red (probe 21:58: the flashlight's own terms neutral, +1.7 red from another lamp).
                cone *= lerp(1.0f, pow(tt * tt * (3.0f - 2.0f * tt), FlashlightFade), saturate(FlashlightFade));
                cone *= FlashlightScale;
            }
            att *= (3.0f - 2.0f * a) * a * a * cone;
        }
        // 0.5.39: stop the shadow ray short of the lamp by its near offset (the game's shadows start there too), and by at
        // least 30 cm. Lamps sit inside their fixtures (strip lights above Jemison's posters): stopping 10 cm short, the
        // ray hit the lamp's own housing and the posters it lights went dark.
        // 0.5.42: and nothing in the last 30% of the way to the lamp. The 0.5.41 probe at a Jemison poster: its main lamp
        // (game-shadowed) was blocked by trim 1.8 m from the lamp, 25% of the way, while the game lit the poster. Shadow maps
        // lose such near-light occluders (near plane, bias, resolution); occluders nearer the surface still shadow.
        range = dist - max(max(0.3f, l.nearOff + 0.1f), 0.3f * dist);
        g_dlTailEnd = dist - max(0.3f, l.nearOff + 0.1f);  // 0.5.229
    }
    return att;
}

// 0.5.229: the stretch of a lamp shadow ray the 0.5.42 rule skips (the last 30% to the lamp), traced for alpha-tested
// surfaces only (RAY_FLAG_CULL_OPAQUE). A grate ceiling just under its lamps (Va'ruun'kai interior probes, 21:19): the game
// throws the grid's shadow across the walls, but the grate was in the skipped stretch, so RT lamps lit the walls evenly.
// Solid trim near a fixture (the reason for the rule: shadow maps lose it) still doesn't block.
// 0.5.246: is the pixel a character (the camera ray, searched just around the depth, hits a character copy)? Only then do
// lamp shadow rays skip characters within kCharSelfGap: for the floor next to a shoe, that skip cut the shoe's lamp shadow
// away (owner probes 20:58: the copy sits exactly on the drawn foot, but the gap's lamp rays "reach the lamp").
bool PixelOnCharacter(float3 posRel)
{
    const float d = length(posRel);
    RayDesc cr;
    cr.Origin = PerSceneRows[0].xyz;
    cr.Direction = posRel / max(d, 1e-4f);
    cr.TMin = max(d - (0.08f + d * 0.02f), 0.0f);
    cr.TMax = d + 0.05f + d * 0.01f;
    RayQuery<RAY_FLAG_CULL_OPAQUE | RAY_FLAG_ACCEPT_FIRST_HIT_AND_END_SEARCH | RAY_FLAG_SKIP_PROCEDURAL_PRIMITIVES> cq;
    cq.TraceRayInline(Scene, RAY_FLAG_NONE, kSolidMask, cr);
    uint c = 0;
    while (cq.Proceed())
    {
        if (cq.CandidateType() != CANDIDATE_NON_OPAQUE_TRIANGLE || cq.CandidateInstanceContributionToHitGroupIndex() != 2u)
            continue;
        if (++c > 8) { cq.Abort(); break; }
        cq.CommitNonOpaqueTriangleHit();
        cq.Abort();
    }
    return cq.CommittedStatus() == COMMITTED_TRIANGLE_HIT;
}

static bool g_lampPixelOnChar = true;  // 0.5.246: set by DlShade per pixel; true keeps the old skip
bool LampTailBlocked(float3 origin, float3 dir, float from, float to)
{
    if (!(to > from + 0.05f))
        return false;
    RayDesc tr;
    tr.Origin = origin;
    tr.Direction = dir;
    tr.TMin = max(from, 0.0f);
    tr.TMax = to;
    // 0.5.232: the first solid alpha sample ends the search, and at most 16 candidates are tested (then: blocked). Was a
    // nearest-hit search: in a room of stacked grates every layer was alpha tested, up to 8 lamps per pixel; two GPU hangs
    // (TDR, one locking up the whole PC) in that room.
    RayQuery<RAY_FLAG_CULL_OPAQUE | RAY_FLAG_ACCEPT_FIRST_HIT_AND_END_SEARCH | RAY_FLAG_SKIP_PROCEDURAL_PRIMITIVES> aq;
    aq.TraceRayInline(Scene, RAY_FLAG_NONE, kSolidMask, tr);
    uint cands = 0;
    while (aq.Proceed())
    {
        if (aq.CandidateType() != CANDIDATE_NON_OPAQUE_TRIANGLE)
            continue;
        const uint hg = aq.CandidateInstanceContributionToHitGroupIndex();
        if (hg == 1u || (hg == 2u && aq.CandidateTriangleRayT() <= (g_lampPixelOnChar ? kCharSelfGap : 0.02f)))
            continue;  // the first-person player casts no shadow (0.5.49); characters skip their own copy (0.5.12; 0.5.246: only on them)
        if (++cands > 16 || AlphaPasses(aq.CandidateInstanceID(), aq.CandidatePrimitiveIndex(), aq.CandidateTriangleBarycentrics()))
        {
            aq.CommitNonOpaqueTriangleHit();
            aq.Abort();
        }
    }
    return aq.CommittedStatus() == COMMITTED_TRIANGLE_HIT;
}

// 0.2.58: light from the game's local lights (point, spot, box-bounded directional) at world point `pw` with normal `nw`,
// following the falloff of the game's tiled lighting (PSO 11809). The first few that contribute get a shadow ray.
float3 LocalLights(float3 pw, float3 nw)
{
    // 0.5.223: the same lamp maths as the on-screen RT lamp pass (DlShade): DlLoad / DlAtten, and the diffuse 1/pi of the
    // game's Lambert term. Before, hit lamps had no 1/pi (3.14x brighter than the same surface on screen), and the shadow
    // rays went to the first lamps found above a threshold, not the strongest ones the game shadows: Neon, a floor under
    // three game-shadowed spot lamps was lit to HDR 6 by "game lamps" in reflections while the screen showed ~0.5-1.6.
    // The shadow ray stops short of the lamp as on screen (DlAtten's range: past the fixture, and the last 30% of the way).
    if (!(Flags & 16u))
        return 0.0f;
    const float3 f = normalize(PerSceneRows[16].xyz);
    const float3 rr = normalize(PerSceneRows[13].xyz - dot(PerSceneRows[13].xyz, f) * f);
    const float3 uu = cross(rr, f);
    const float3 rel = pw - PerSceneRows[0].xyz;
    const float3 P = float3(dot(rel, rr), dot(rel, uu), dot(rel, f));
    const float3 N = float3(dot(nw, rr), dot(nw, uu), dot(nw, f));
    const float3 lw = float3(0.2126f, 0.7152f, 0.0722f);
    const uint shadowMax = min((LocalShadowMax >> 9) & 0xFu, 4u);  // 0.4.5: hit-shading shadow rays (bits 9..12)
    float3 topC[4], topL[4];
    float  topW[4], topR[4];
    [unroll] for (uint z = 0; z < 4; ++z) { topC[z] = 0.0f; topL[z] = 0.0f; topW[z] = 0.0f; topR[z] = 0.0f; }
    float3 sum = 0.0f;
    uint budget = 512;
    [loop] for (uint type = 0; type < 3; ++type)
    {
        const uint b = min(LightCounts.Load(type * 8), 512u), e = min(LightCounts.Load(type * 8 + 4), 512u);
        [loop] for (uint i = b; i < e && budget > 0; ++i, --budget)
        {
            // 0.5.224: cheap reject first (2 of the record's 8 rows): a point or spot lamp is out of reach once k d^2 >= 1
            // (its falloff is 0 there), and it gives nothing to a surface facing away from it. Every reflection, glass and
            // GI hit walked the whole lamp list (up to 512) loading every record in full: most of GI's cost indoors.
            if (type != 1u)
            {
                const float kk = asfloat(asuint(LightRows[i * 8].z));
                const float3 dd = LightRows[i * 8 + 2].xyz - P;
                if ((kk > 0.0f && kk * dot(dd, dd) >= 1.0f) || dot(N, dd) <= 0.0f)
                    continue;
            }
            DlLight l;
            if (!DlLoad(i, l))
                continue;  // not a light record (stale or wrong buffer): skip
            float3 L;
            float range;
            const float att = DlAtten(type, l, P, L, range);
            const float ndl = saturate(dot(N, L));
            const float3 c = l.colour * (att * ndl * 0.31830989f);
            if (!(max(c.r, max(c.g, c.b)) > 1e-5f) || !all(isfinite(c)))
                continue;
            // the strongest shadowMax lamps the game shadows get a shadow ray (0.5.191: only game-shadowed ones; fill lamps
            // often sit inside their fixtures); a lamp pushed out of the list goes in unshadowed.
            if (shadowMax > 0 && (l.gameShadow || IsCameraLamp(type, l.pos, l.axis)) && range > 0.1f)  // 0.5.247: + the flashlight
            {
                const float w = dot(c, lw);
                uint weakest = 0;
                [unroll] for (uint t = 1; t < 4; ++t) if (t < shadowMax && topW[t] < topW[weakest]) weakest = t;
                if (w > topW[weakest])
                {
                    sum += topC[weakest];
                    topC[weakest] = c; topL[weakest] = L; topW[weakest] = w; topR[weakest] = range;
                    continue;
                }
            }
            sum += c;
        }
    }
    // 0.5.224: a lamp giving under 3% of this hit's lamp light gets no shadow ray (its shadow can't be seen next to the rest)
    const float total = dot(sum + topC[0] + topC[1] + topC[2] + topC[3], lw);
    [unroll] for (uint t = 0; t < 4; ++t)
    {
        if (!(topW[t] > 0.0f))
            continue;
        if (topW[t] < 0.03f * total)
        {
            sum += topC[t];
            continue;
        }
        // Nearest hit, stepping past coarse stand-ins (hit group 3: giant blocks, ground tiles; 0.5.188) and, once, a layer
        // lying right on the surface (kLampCoverGap, as the on-screen pass).
        RayDesc sray;
        sray.Origin = pw + nw * 0.05f;
        sray.Direction = rr * topL[t].x + uu * topL[t].y + f * topL[t].z;
        sray.TMin = 0.0f;
        sray.TMax = topR[t];
        RayQuery<RAY_FLAG_SKIP_PROCEDURAL_PRIMITIVES> sq;
        bool blocked = false, coverSkipped = false;
        [loop] for (uint tries = 0; tries < 3; ++tries)
        {
            sq.TraceRayInline(Scene, RAY_FLAG_NONE, kSolidMask, sray);
            PROCEED_ALPHA(sq)
            if (sq.CommittedStatus() != COMMITTED_TRIANGLE_HIT)
                break;
            const bool cover = !coverSkipped && sq.CommittedRayT() <= kLampCoverGap;
            if (sq.CommittedInstanceContributionToHitGroupIndex() == 3u || cover)
            {
                coverSkipped = coverSkipped || cover;
                sray.TMin = sq.CommittedRayT() + 0.01f;
                continue;
            }
            blocked = true;
            break;
        }
        if (!blocked)
            sum += topC[t];
    }
    return sum * LocalLightScale;
}

// 0.5.125: the parts of the last ShadeHit result (per thread), for the glass probe ring: albedo, emission, the game's
// lamps, and ambient + sun. All in the same units as the result.
static float3 g_shAlbedo = 0.0f, g_shEmission = 0.0f, g_shLamps = 0.0f, g_shOther = 0.0f;
float3 ShadeHit(float3 origin, float3 r, float t, uint instance, uint prim, float2 bary, float3x4 o2w, float3 ambient,
                float sunScale, float2 cone)
{
    float3 albedo = float3(0.5f, 0.5f, 0.5f);
    float3 emission = 0.0f;  // 0.3.6
    float3 hn = -r;  // fallback: facing the ray
    float worldArea = 0.0f;
    if (MaterialCount != 0)
    {
        const uint meshB = RecordMesh(instance) * 52;
        const uint3 idx = TriangleIndices(meshB, prim);
        const uint posHandle = Meshes.Load(meshB + 0);
        if ((posHandle & 0x3FFFu) >= 8)
        {
            ByteAddressBuffer vb = ResourceDescriptorHeap[kBindlessBase + (posHandle & 0x3FFFu)];
            const uint vbase = (posHandle >> 6) & 0xFFFF00u;
            const float3 p0 = LoadPosition(vb, vbase, idx.x), p1 = LoadPosition(vb, vbase, idx.y), p2 = LoadPosition(vb, vbase, idx.z);
            const float3 on = cross(p1 - p0, p2 - p0);
            if (dot(on, on) > 0.0f)
            {
                hn = normalize(mul((float3x3)o2w, on));
                if (dot(hn, r) > 0.0f) hn = -hn;  // face the incoming ray
            }
            // World-space triangle area: the transform maps SNORM units (int16 / 32767) to world units.
            const float3 w1 = mul((float3x3)o2w, p1 - p0), w2 = mul((float3x3)o2w, p2 - p0);
            worldArea = 0.5f * length(cross(w1, w2)) / (32767.0f * 32767.0f);
        }
        albedo = HitAlbedo(instance, meshB, idx, bary, cone.x + cone.y * t, worldArea, sunScale, emission);
    }
    float3 light = ambient;
    if ((Flags & 1u) && !(Flags & 4u))
    {
        const float3 L = SunDirectionWorld();
        const float ndl = saturate(dot(hn, L));
        if (ndl > 0.0f)
        {
            RayDesc sray;
            sray.Origin = origin + r * t + hn * 0.05f;
            sray.Direction = L;
            sray.TMin = 0.0f;
            sray.TMax = 2000.0f;
            RayQuery<RAY_FLAG_ACCEPT_FIRST_HIT_AND_END_SEARCH | RAY_FLAG_SKIP_PROCEDURAL_PRIMITIVES> sq;
            sq.TraceRayInline(Scene, RAY_FLAG_NONE, kSolidMask, sray);
            PROCEED_ALPHA(sq)
            if (sq.CommittedStatus() != COMMITTED_TRIANGLE_HIT)
                light += SunIntensity * sunScale * ndl;
        }
    }
    const float3 lamps = LocalLights(origin + r * t, hn);  // 0.2.58
    g_shAlbedo = albedo;
    g_shEmission = emission;
    g_shLamps = albedo * lamps;
    g_shOther = albedo * light;
    light += lamps;
    return albedo * light + emission;  // 0.3.6: + the material's own light
}

static const float kPi = 3.14159265f;

float Ign(float2 p)
{
    return frac(52.9829189f * frac(dot(p, float2(0.06711056f, 0.00583715f))));
}

// GGX visible-normal sample (Heitz 2018) in the tangent frame of `n`. `v` points from the surface to the camera.
float3 SampleGgxReflection(float3 n, float3 v, float alpha, float2 u)
{
    const float3 up = abs(n.z) < 0.999f ? float3(0, 0, 1) : float3(1, 0, 0);
    const float3 tx = normalize(cross(up, n));
    const float3 ty = cross(n, tx);
    const float3 ve = float3(dot(v, tx), dot(v, ty), dot(v, n));
    const float3 vh = normalize(float3(alpha * ve.x, alpha * ve.y, max(ve.z, 1e-4f)));
    const float lensq = vh.x * vh.x + vh.y * vh.y;
    const float3 t1 = lensq > 0.0f ? float3(-vh.y, vh.x, 0.0f) * rsqrt(lensq) : float3(1, 0, 0);
    const float3 t2 = cross(vh, t1);
    const float r = sqrt(u.x), phi = 2.0f * kPi * u.y;
    const float a = r * cos(phi);
    float b = r * sin(phi);
    const float sh = 0.5f * (1.0f + vh.z);
    b = (1.0f - sh) * sqrt(max(1.0f - a * a, 0.0f)) + sh * b;
    const float3 nh = a * t1 + b * t2 + sqrt(max(0.0f, 1.0f - a * a - b * b)) * vh;
    const float3 he = normalize(float3(alpha * nh.x, alpha * nh.y, max(0.0f, nh.z)));
    const float3 h = he.x * tx + he.y * ty + he.z * n;
    const float3 l = reflect(-v, h);
    return dot(l, n) > 1e-3f ? l : reflect(-v, n);
}

// 0.5.108: roughness and metalness for lighting. G-buffer types 1 and 8 (skin and hair) take their roughness from a
// material table the game's lighting shader indexes with t5.z (RT_FINDINGS "Indirect"); their t2.y is not a roughness
// (near 0 on NPC hair: mirror-sharp, very bright RT lamp highlights, the soak test's "NPC hair very shiny"). We don't
// bind that table, so they get a soft dielectric: roughness 0.5, metalness 0.
static const float kTableMaterialRough = 0.5f;
bool TableMaterial(uint2 g)
{
    const uint type = GType[g] & 15u;
    return type == 1u || type == 8u;
}
void GameRoughMetal(uint2 g, out float rough, out float metal)
{
    const float4 mat = GMat[g];
    const bool table = TableMaterial(g);
    rough = table ? kTableMaterialRough : saturate(mat.y);
    metal = table ? 0.0f : saturate(mat.z);
}

uint PackNormal(float3 n)
{
    const uint3 q = uint3(saturate(n * 0.5f + 0.5f) * 1023.0f + 0.5f);
    return q.x | (q.y << 10) | (q.z << 20);
}

float3 UnpackNormal(uint v)
{
    return float3(v & 1023u, (v >> 10) & 1023u, (v >> 20) & 1023u) / 1023.0f * 2.0f - 1.0f;
}

// Everything the composite needs about a pixel (shared by the trace and resolve passes).
struct Surface
{
    bool   valid;      // false: sky, or RT not used here (k = 0 or too faint)
    bool   keepGame;   // 0.2.31: when not valid, keep the game's value (else write no reflection)
    float3 n, view, game, w, probe;
    float  rough, k, e, viewDist, ao, ndv;
    float3 posRel;
    float  metal;      // 0.5.128: G-buffer metalness (for the probe floor on off-screen hits)
};

void DumpLamps(uint dl, float3 posRel, float3 n, uint pixelChannels, float viewDist);  // 0.5.40, defined after DlAtten
Surface LoadSurface(uint2 p, uint addr)
{
    Surface sf = (Surface)0;
    uint2 gs;
    GDepth.GetDimensions(gs.x, gs.y);
    const float2 uv = (float2(p) + 0.5f) / float2(Size);
    const uint2 g = min(uint2(uv * float2(gs)), gs - 1);
    const float depth = GDepth[g];
    sf.game = UnpackR11G11B10(GameSpec.Load(addr));
    sf.keepGame = true;
    if (depth <= 0.0f)
        return sf;
    sf.n = DecodeNormalWorld(GNormal[g].xy);
    const float4 mat = GMat[g];
    sf.rough = saturate(mat.y);
    sf.metal = saturate(mat.z);  // 0.5.128
    sf.ao = saturate(mat.x);
    const uint type = GType[g] & 15u;
    const float2 ndc = float2(uv.x * 2.0f - 1.0f, 1.0f - uv.y * 2.0f);
    const float4 h = ndc.x * PerSceneRows[13] + ndc.y * PerSceneRows[14] + depth * PerSceneRows[15] + PerSceneRows[16];
    sf.posRel = h.xyz / h.w;
    bool veg = false;
    if ((SmoothTypes >> type) & 1u)
    {
        // 0.5.152: G-buffer type 2 isn't only glass: plant leaves are type 2 too (Jemison potted plant probes: family 3,
        // roughness 0.51-0.62 turned into 0, so the leaves were noisy mirrors). Ask the ray scene what is drawn here and
        // keep the game's roughness for vegetation. Only type-2 pixels pay for this camera ray.
        const uint pi = PixelInstance(sf.posRel);
        veg = pi != 0xFFFFFFFFu && (Lods.Load(pi * 80u) & 0x1Fu) == 3u;
        if (!veg)
            sf.rough *= GlassRoughScale;  // 0.2.46: thick glass (doors) reflects sharply instead of like a smudged mirror
    }
    sf.viewDist = length(sf.posRel);
    sf.view = sf.posRel / max(sf.viewDist, 1e-4f);
    const bool replaceAll = (Flags & 2u) != 0;
    // 0.5.24: art controls (replace-all mode, where the fade range is unused): FadeStart = roughness scale (lower = sharper,
    // glossier reflections), FadeEnd = strength. Starfield's floors are fairly rough dielectrics, so physically their
    // reflections are faint and blurry; the Cyberpunk-like look wants them glossier.
    // 0.5.154: not on leaves (see below).
    // 0.5.198: both boosts fade out on rough surfaces (original roughness 0.3 -> 0.5): a dark rug (roughness 0.49) was made
    // semi-gloss (0.27) and, being nearly black, showed the room as a sheen. Polished floors (0.1-0.25) keep the full boost.
    const float boostFade = 1.0f - smoothstep(0.3f, 0.5f, sf.rough);
    if (replaceAll && type != 1 && type != 8 && !veg)
        sf.rough *= lerp(1.0f, lerp(saturate(FadeStart), 1.0f, saturate(mat.z)), boostFade);  // 0.5.27: non-metals only (metals turned into dark, smeary mirrors)
    if (type == 1 || type == 8)
        sf.k = 0.0f;  // skin/hair-like: the game's shader takes their roughness from a table; leave them to the game
    else
        sf.k = replaceAll ? 1.0f : 1.0f - smoothstep(FadeStart, max(FadeEnd, FadeStart + 1e-3f), sf.rough);
    if (sf.k <= 0.0f)
        return sf;
    sf.keepGame = !replaceAll;  // from here on, a skipped pixel gets no reflection in replace-all mode
    const float3 albedo = GAlbedo[g].rgb;
    const float3 f0 = lerp((type == 3 ? 0.028f : 0.04f).xxx, albedo, mat.z);
    sf.ndv = saturate(dot(sf.n, -sf.view));
    const float fres = pow(1.0f - sf.ndv, 5.0f);
    const float3 f0r = f0 + (max((1.0f - sf.rough).xxx, f0) - f0) * fres;
    const float2 ab = BrdfLut.SampleLevel(LinearClamp, float2(sf.ndv, clamp(sf.rough, 0.045f, 0.95f)), 0).xy;
    sf.w = max(f0r * ab.x + ab.y, 1e-4f);
    // 0.5.154: leaves get no gloss or strength boost, and a third of the weight. Jemison atrium at night: the trees
    // "glow" and Numpad 0 (reflections off) was the only toggle that darkened them. Probe: leaf roughness 0.71 was boosted
    // to 0.39, and the reflection added 16x the game's own leaf specular (0.04 vs 0.0025 HDR). A leaf card inside a canopy
    // sees mostly other leaves; the game's foliage shading keeps its specular faint.
    if (veg)
        sf.w *= 0.33f;
    else if (replaceAll)
        sf.w = min(sf.w * lerp(1.0f, lerp(max(FadeEnd, 0.0f), 1.0f, saturate(mat.z)), boostFade), 1.0f.xxx);  // 0.5.24 strength; 0.5.27: non-metals only; 0.5.198: faded on rough
    // 0.2.34: fade (not cut) faint reflections: the weight follows the viewing angle, so on a flat wall a hard
    // threshold made a visible circle (RT inside, nothing outside). Faint pixels fade to the game's value.
    const float wmax = max(sf.w.r, max(sf.w.g, sf.w.b)) * sf.k;
    // 0.2.37: MinWeight 0 (replace-all default) traces every pixel: a faint cut-off still drew a ring near the
    // camera on floors (looking down = low Fresnel), with the game's reflection inside it.
    const float ramp = MinWeight > 0.0f ? smoothstep(0.5f * MinWeight, 1.5f * MinWeight, wmax) : 1.0f;
    if (ramp <= 0.0f)
    {
        sf.keepGame = true;
        return sf;
    }
    sf.k *= ramp;
    sf.e = Exposure();
    sf.probe = sf.game / (sf.w * sf.e);
    if (Flags & 8192u)
        sf.w = 1.0f.xxx;  // 0.5.72: reflection source view: full weight so the source colours show
    sf.valid = true;
    return sf;
}

// Lagarde & de Rousiers 2014 specular occlusion from AO (the game's own term is folded into `probe` on misses).
float SpecularOcclusion(float ndv, float ao, float rough)
{
    return saturate(pow(max(ndv + ao, 1e-4f), exp2(-16.0f * rough - 1.0f)) - 1.0f + ao);
}

// 0.2.34: `q` is the trace-grid position (TraceScale x TraceScale pixels per ray); the traced pixel inside the block
// rotates every frame so the upsample (and DLSS) sees every pixel over time.
uint2 TraceSize()
{
    return (Size + TraceScale - 1) / TraceScale;
}

// 0.5.92: the traced pixel inside a trace cell for a frame. 2x2: the 4 pixels in turn; 4x4 (Medium/Low GI): the 16 in
// a Bayer order so any 4 frames in a row spread across the cell.
uint2 TraceJitter(uint frame)
{
    if (TraceScale <= 1) return uint2(0, 0);
    if (TraceScale == 2) { const uint f = frame & 3u; return uint2(f & 1u, f >> 1); }
    static const uint kBayer[16] = { 0, 10, 2, 8, 5, 15, 7, 13, 1, 11, 3, 9, 4, 14, 6, 12 };
    const uint b = kBayer[frame & 15u];
    return min(uint2(b & 3u, b >> 2), (TraceScale - 1).xx);
}

// 0.5.75: per-object shading correction (after the reflection-ray dump: Size.x * Size.y * 48 + 1280, 16 B per instance
// record: RGB = the game's on-screen colour / our shading of the same point, A = 1 once learned). Our shading of a hit
// (sun, the game's lamps, ambient, glow) is duller than the game's lit image; hits that were on screen take the image's
// colour, so reflections switched from bright to dull at the edge of the screen's reach: a circle that moved with the
// camera. On-screen hits teach each object its correction; off-screen hits use it, so both sides match.
static const uint kShadeCacheCap = 1u << 19;
uint ShadeCacheAddr(uint inst) { return Size.x * Size.y * 48u + 1280u + inst * 16u; }

// 0.5.109: glow memory. Video screens (material family 7) read black in the G-buffer, so our shading of an off-screen hit
// on one is black: no screen in reflections or GI once it leaves the view. On-screen hits now also learn each object's
// glow: the part of its on-screen colour that our shading can't explain even with the largest correction (x8). Off-screen
// hits add it back. Entry: rgb glow (image / exposure), w = the object's LOD material dword (a reused record slot holding
// another object doesn't inherit the glow).
// 0.5.110: which trace cells learn the correction / glow this frame: whole 8x8 blocks (one thread group), 1 block in 16,
// rotating. 0.5.75-0.5.109 picked 1 cell in 16 inside every block, so every group waited for its few learners (GI went
// from about 3 to 4-7.5 ms with the 0.5.109 glow learning).
bool LearnThisFrame(uint2 q)
{
    const uint2 b = q >> 3;
    return ((b.x + b.y * 5u) & 15u) == (Frame & 15u);
}
// 0.5.116: family 7 screens play their video by switching material every frame (the 0.5.115 glass ring: instance 3398,
// materials 372, 408, 358, 434, ...), so for them the tag leaves the material bits (13+) out, or the entry never matched.
// 0.5.117: ...and every video frame is a separate instance record too (probes: instances 2977, 3111, 3072, 3146, same mesh
// 9049, same place). For family 7 the entry is keyed by the instance's world position (0.5 m cells) instead of its index,
// so all frames of one screen share one entry.
uint GlowPosHash(uint inst)
{
    const int3 c = int3(floor(asfloat(Instances.Load3(inst * 96u + 32u)) * 2.0f));
    uint h = asuint(c.x) * 73856093u ^ asuint(c.y) * 19349663u ^ asuint(c.z) * 83492791u;
    h ^= h >> 16; h *= 0x7feb352du; h ^= h >> 15; h *= 0x846ca68bu; h ^= h >> 16;
    return h;
}
bool GlowByPlace(uint inst) { return (Lods.Load(inst * 80u) & 0x1Fu) == 7u; }
uint GlowSlot(uint inst) { return GlowByPlace(inst) ? (GlowPosHash(inst) & (kShadeCacheCap - 1u)) : inst; }
uint GlowTag(uint inst)
{
    const uint lod = Lods.Load(inst * 80u);
    return ((lod & 0x1Fu) == 7u ? (GlowPosHash(inst) | 0x40000000u) : lod) | 0x80000000u;
}
// 0.5.146: only surfaces that can make light learn a glow: standard materials with emission flags (+16), the video-screen
// family 7, and families whose materials we can't read (shaded as a grey placeholder, so "brighter than ours" is all we
// know). Never vegetation (family 3) or a standard material without emission. Probes in Jemison: a tree under spotlights
// our lamps don't reach shaded at ~0.01 while the screen showed ~0.3, so it learned a "glow" and lit its surroundings
// yellow-green through GI; a gold metal lattice (no diffuse colour, so our shading is black) learned one too, and the
// gold trim reflecting it fizzed between that and the real on-screen colour.
bool GlowEligible(uint inst)
{
    const uint lod = Lods.Load(inst * 80u);
    const uint family = lod & 0x1Fu;
    if (family == 3u)
        return false;
    if (family == 0u)
    {
        const uint material = (lod >> 13) & 0x7FFFu;
        return material < MaterialCount && Materials.Load(material * 288u + 16u) != 0u;
    }
    return true;
}
void LearnGlow(uint addr, uint inst, float3 radiance, float3 ours, float k)
{
    if (!GlowEligible(inst))
        return;
    const uint tag = GlowTag(inst);
    // 0.5.112: families whose materials we can't read (not 0 standard, not 3 vegetation) are shaded as a grey placeholder,
    // so "8x our shading" could out-shine a bright screen (a family 12 screen at HDR 2.9 / 1.0 / 3.4 never learned a glow).
    // For them the glow is simply what our shading misses.
    const uint family = Lods.Load(inst * 80u) & 0x1Fu;  // 0.5.117: from the record (the tag may be a position key)
    const float maxCorr = (family == 0u || family == 3u) ? 8.0f : 1.0f;
    const float3 g = max(radiance - maxCorr * max(ours, 0.0f) - k, 0.0f);
    const uint4 old = Rad.Load4(addr);
    float3 nu;
    if (old.w == tag && all(isfinite(asfloat(old.xyz))))
        nu = lerp(asfloat(old.xyz), g, 0.1f);
    else if (any(g > 0.0f))
        nu = g;
    else
        return;
    if (all(isfinite(nu)))
        Rad.Store4(addr, uint4(asuint(nu), tag));
}
float3 GlowOf(uint addr, uint inst)
{
    if (!GlowEligible(inst))
        return 0.0f;  // 0.5.146 (also drops glows learned before)
    const uint4 v = Rad.Load4(addr);
    const float3 g = asfloat(v.xyz);
    return (v.w == GlowTag(inst) && all(isfinite(g))) ? max(g, 0.0f) : 0.0f;
}
uint ReflGlowAddr(uint inst) { return ShadeCacheAddr(kShadeCacheCap) + GlowSlot(inst) * 16u; }  // after the correction cache

void TraceGlossy(uint2 q)
{
    const uint2 ts = TraceSize();
    if (q.x >= ts.x || q.y >= ts.y)
        return;
    const uint radAddr = (q.y * ts.x + q.x) * 16;
    const uint2 jitter = TraceJitter(Frame);  // 0.5.92
    const uint2 p = min(q * TraceScale + jitter, Size - 1);
    const uint addr = p.y * PitchBytes + p.x * 4;
    const Surface sf = LoadSurface(p, addr);
    if (!sf.valid)
    {
        Rad.Store4(radAddr, uint4(0, 0, 0, 0));  // view dist 0 = no sample here
        return;
    }
    const float alpha = max(sf.rough * sf.rough, 1e-3f);
    const float2 u = float2(Ign(float2(p) + 5.588238f * float(Frame & 63u)), Ign(float2(p.yx) + 3.1754f * float(Frame & 63u) + 17.0f));
    const float3 r = sf.rough < 0.03f ? reflect(sf.view, sf.n) : SampleGgxReflection(sf.n, -sf.view, alpha, u);
    RayDesc ray;
    ray.Origin = PerSceneRows[0].xyz + sf.posRel + sf.n * (0.05f + sf.viewDist * 0.002f);
    ray.Direction = r;
    ray.TMin = 0.0f;
    ray.TMax = MaxDistance;
    RayQuery<RAY_FLAG_SKIP_PROCEDURAL_PRIMITIVES> rq;
    // 0.5.33: skip self-hits. Past the game's level-of-detail switch the drawn surface is a simpler mesh than our RT copy,
    // centimetres apart on curved shapes, so the ray started inside our copy and hit its inner face: copper columns
    // reflected copper (deep red) beyond a circle around the camera. A back-face hit close to the start is passed through.
    // 0.5.76: ...and a FRONT-face hit close to the start that lies parallel to the surface (its own copy, in front of the
    // game's simpler distant model). Ryujin lobby probe: a wall 12 m away reflected itself (hit at 0.01 m, same object),
    // so beyond that distance the wall showed no reflection: the "circle" that grew as you walked in. Objects standing
    // on the surface face another way and still reflect.
    const float selfGap = 0.1f + sf.viewDist * 0.02f;
    [loop] for (uint tries = 0; tries < 4; ++tries)
    {
        rq.TraceRayInline(Scene, RAY_FLAG_NONE, kReflectMask, ray);  // 0.5.121
        PROCEED_ALPHA_NOPLAYER(rq)
        if (tries < 3 && rq.CommittedStatus() == COMMITTED_TRIANGLE_HIT && rq.CommittedRayT() < selfGap)
        {
            bool skip = !rq.CommittedTriangleFrontFace();
            if (!skip)
            {
                const float3 hn = GeometricNormal(rq.CommittedInstanceID(), rq.CommittedPrimitiveIndex(),
                                                  rq.CommittedObjectToWorld3x4(), r);
                skip = abs(dot(hn, sf.n)) > 0.8f;
            }
            if (skip)
            {
                ray.TMin = rq.CommittedRayT() + 0.01f;
                continue;
            }
        }
        break;
    }
    float3 radiance = sf.probe;  // miss: what the game's probe sees in that direction
    bool onScreen = false;
    uint lookup = 0u;  // 0.5.73 (source view): 1 = off screen, 2 = on screen but unusable there, 3 = distance mismatch
    if (rq.CommittedStatus() == COMMITTED_TRIANGLE_HIT && (Flags & 320u) == 320u)
    {
        // 0.4.4: a hit that was visible last frame takes its real lit colour from last frame's image (the GI capture),
        // like screen-space reflections: no per-ray shadow tests, so room reflections stop crawling. Off-screen hits
        // (and those behind glass or smoke, marked unusable in the capture) are ray-traced as before.
        const uint prev = asuint(GlassStrength);
        const float3 pr = ray.Origin + r * rq.CommittedRayT() - asfloat(Rad.Load3(prev));
        const float4 clip = pr.x * asfloat(Rad.Load4(prev + 80)) + pr.y * asfloat(Rad.Load4(prev + 96)) +
                            pr.z * asfloat(Rad.Load4(prev + 112)) + asfloat(Rad.Load4(prev + 128));
        lookup = 1u;
        if (clip.w > 1e-4f)
        {
            const float2 uvp = float2(clip.x / clip.w * 0.5f + 0.5f, 0.5f - clip.y / clip.w * 0.5f);
            if (all(uvp >= 0.0f) && all(uvp < 1.0f))
            {
                const uint2 pp = min(uint2(uvp * float2(Size)), Size - 1);
                const uint2 d = PrevFrame.Load2((pp.y * Size.x + pp.x) * 8);
                const float expect = length(pr);
                lookup = PrevDistance(d.y) < 0.0f ? 2u : 3u;
                // 0.5.186: a coarse stand-in (hit group 3: ground tiles, giant blocks) sits up to a metre or more off what the game
                // draws, so the screen pixel never matched: an Akila puddle reflected the bare tile lit by our lamps (HDR 8.6 vs
                // the game's 0.1), a bright "cylinder". For those, the real ground on screen near that distance is used.
                const bool standIn = rq.CommittedInstanceContributionToHitGroupIndex() == 3u;
                if (abs(PrevDistance(d.y) - expect) < (standIn ? 0.1f * expect + 2.0f : 0.03f * expect + 0.1f))
                {
                    radiance = UnpackR11G11B10(d.x) / max(sf.e, 1e-6f);
                    // 0.5.75: learn this object's correction on 1 pixel in 16 per frame (rotating), and not from smoke-
                    // covered pixels (their colour is the smoke's, not the object's).
                    const uint inst = rq.CommittedInstanceID();
                    if (inst < kShadeCacheCap && asfloat(d.y) > 0.0f && LearnThisFrame(q))
                    {
                        const float pix = PixelAngle() * float(TraceScale);
                        const float3 ours = ShadeHit(ray.Origin, r, rq.CommittedRayT(), inst, rq.CommittedPrimitiveIndex(),
                            rq.CommittedTriangleBarycentrics(), rq.CommittedObjectToWorld3x4(), sf.probe * ProbeAmbient,
                            1.0f / max(sf.e, 1e-6f), float2(sf.viewDist * pix, pix + 0.25f * alpha));
                        const float k = 0.02f / max(sf.e, 1e-6f);  // keeps the ratio sane on very dark points
                        // 0.5.189: floor 1/64 (was 1/4). Bar probes (Cydonia): objects under a bar shaded 7.6-16 HDR by us (lamps at
                        // hits are unshadowed) against 0.065 on screen; at 1/4 the off-screen colour stayed ~30x too bright, so the
                        // glossy panels flickered between the two as hits went on and off screen.
                        const float3 ratio = clamp((radiance + k) / (max(ours, 0.0f) + k), 1.0f / 64.0f, 8.0f);
                        LearnGlow(ReflGlowAddr(inst), inst, radiance, ours, k);  // 0.5.109
                        if (all(isfinite(ratio)))
                        {
                            const uint ca = ShadeCacheAddr(inst);
                            const float4 old = asfloat(Rad.Load4(ca));
                            const float4 nu = (old.w > 0.5f && all(isfinite(old))) ? float4(lerp(old.rgb, ratio, 0.1f), 1.0f) : float4(ratio, 1.0f);
                            Rad.Store4(ca, asuint(nu));
                        }
                    }
                    radiance *= SpecularOcclusion(sf.ndv, sf.ao, sf.rough);
                    onScreen = true;
                }
                // 0.5.118: family 7 screens draw their picture as a transparent layer over a black panel, so their pixels
                // are marked covered (-(dist + 10)) and never taught the glow. For them, a covered pixel at the right
                // distance teaches it (the colour is the picture, which is what should light the room).
                if (asfloat(d.y) < -5.0f && abs(-asfloat(d.y) - 10.0f - expect) < 0.03f * expect + 0.1f)
                {
                    const uint inst = rq.CommittedInstanceID();
                    if (inst < kShadeCacheCap && GlowByPlace(inst) && LearnThisFrame(q))
                    {
                        const float pix = PixelAngle() * float(TraceScale);
                        const float3 ours = ShadeHit(ray.Origin, r, rq.CommittedRayT(), inst, rq.CommittedPrimitiveIndex(),
                            rq.CommittedTriangleBarycentrics(), rq.CommittedObjectToWorld3x4(), sf.probe * ProbeAmbient,
                            1.0f / max(sf.e, 1e-6f), float2(sf.viewDist * pix, pix + 0.25f * alpha));
                        LearnGlow(ReflGlowAddr(inst), inst, UnpackR11G11B10(d.x) / max(sf.e, 1e-6f), ours, 0.02f / max(sf.e, 1e-6f));
                    }
                }
            }
        }
    }
    if (!onScreen && rq.CommittedStatus() == COMMITTED_TRIANGLE_HIT)
    {
        // Sun scaled by 1 / exposure: a sunlit white surface comes out about as bright as the exposure maps to 1.
        // `probe` is the light leaving surfaces the probe saw, so it already holds their albedo; ProbeAmbient
        // (default 2.5) makes up for counting albedo twice.
        const float pix = PixelAngle() * float(TraceScale);
        radiance = ShadeHit(ray.Origin, r, rq.CommittedRayT(), rq.CommittedInstanceID(), rq.CommittedPrimitiveIndex(),
            rq.CommittedTriangleBarycentrics(), rq.CommittedObjectToWorld3x4(), sf.probe * ProbeAmbient, 1.0f / max(sf.e, 1e-6f),
            float2(sf.viewDist * pix, pix + 0.25f * alpha));
        // 0.5.222: the hit's own light (material emission, glow memory) kept apart: the cap below is for our lamp-lit shading
        // only. It capped emitters too: a ceiling light reflected in a Neon floor vanished as soon as the light left the
        // screen (on screen the reflection takes its real brightness, HDR ~11.7; off screen our shading was cut to 4x the
        // game's dim probe).
        float3 own = g_shEmission;
        if ((Flags & 16384u) && rq.CommittedInstanceID() < kShadeCacheCap)  // 0.5.75: the object's learned correction
        {
            const float4 corr = asfloat(Rad.Load4(ShadeCacheAddr(rq.CommittedInstanceID())));
            if (corr.w > 0.5f && all(isfinite(corr)))
            {
                radiance *= clamp(corr.rgb, 1.0f / 64.0f, 8.0f);  // 0.5.189: was 0.25
                own *= clamp(corr.rgb, 1.0f / 64.0f, 8.0f);
            }
            const float3 glow = GlowOf(ReflGlowAddr(rq.CommittedInstanceID()), rq.CommittedInstanceID());  // 0.5.109
            radiance += glow;
            own += glow;
        }
        own = min(own, radiance);
        // 0.5.32: an off-screen hit is lit only by the sun, the game's lamps and a weak ambient term, while the game's
        // probe saw that direction fully lit (bounce light, emissives). Metals show nothing but their reflection, so they
        // went near-black (copper columns, The Viewport's facade) and the dark samples smeared across frames. Never darker
        // than the probe: RT keeps lamp highlights and sunlit hits, the probe fills the rest. Flags bit 10 (Ctrl+Numpad 5).
        // 0.5.128: metals only. On a glossy dielectric (the Jemison sign boxes, metalness 0) the floor pasted the game's
        // cubemap over the real reflection wherever our shading was darker in any channel: a dark red wall behind the
        // player (0.48, 0.06, 0.07) came out as the cubemap's grey (0.54, 0.62, 0.52). Metals keep it, scaled by
        // metalness, since they show nothing but their reflection.
        if (Flags & 1024u)
            radiance = max(radiance, sf.probe * saturate((sf.metal - 0.3f) / 0.4f));
        // 0.5.193: and never brighter than 4x the game's probe in that direction (+ 0.05 HDR). Cydonia hangar: a ceiling made
        // glossy by fReflectionGloss reflected an object 24 m away that our lamps lit to 2.6 HDR (0.035 without lamps; the
        // game's probe 0.036), 70x the game: a bright spot on the ceiling. Only our own shading is capped: hits taken from
        // the screen keep their real colour.
        // 0.5.222: 2x (was 4x), and only the lamp-lit part: Neon, glossy walls reflected a floor our lamps lit to HDR 8-9 while
        // the game shows it at ~0.5; 4x the probe still left it 2-4x too bright.
        {
            const float3 lw = float3(0.2126f, 0.7152f, 0.0722f);
            const float cap = 2.0f * dot(sf.probe, lw) + 0.05f / max(sf.e, 1e-6f);
            const float3 lit = max(radiance - own, 0.0f);
            const float lum = dot(lit, lw);
            radiance = (lum > cap ? lit * (cap / lum) : lit) + own;
        }
        radiance *= SpecularOcclusion(sf.ndv, sf.ao, sf.rough);  // 0.2.29: was the plain AO
    }
    // 0.5.74: Numpad . dump of the crosshair pixel's reflection ray (after the image region: Size.x * Size.y * 48 + 1024):
    // what it hit, where its colour came from, and our own shading of that hit next to it (both x exposure = HDR).
    if ((Flags & 32u) && all(q == (Size / 2) / TraceScale))
    {
        const uint db = Size.x * Size.y * 48u + 1024u;
        const bool hit = rq.CommittedStatus() == COMMITTED_TRIANGLE_HIT;
        float3 rtRad = 0.0f;
        if (hit)
        {
            const float pix = PixelAngle() * float(TraceScale);
            rtRad = ShadeHit(ray.Origin, r, rq.CommittedRayT(), rq.CommittedInstanceID(), rq.CommittedPrimitiveIndex(),
                rq.CommittedTriangleBarycentrics(), rq.CommittedObjectToWorld3x4(), sf.probe * ProbeAmbient, 1.0f / max(sf.e, 1e-6f),
                float2(sf.viewDist * pix, pix + 0.25f * alpha));
        }
        Rad.Store4(db, uint4(0x444C4652u, hit ? 1u : 0u, hit ? rq.CommittedInstanceID() : 0xFFFFFFFFu, asuint(hit ? rq.CommittedRayT() : -1.0f)));
        Rad.Store4(db + 16, uint4(hit ? Lods.Load(rq.CommittedInstanceID() * 80) : 0u, lookup, onScreen ? 1u : 0u, asuint(sf.viewDist)));
        Rad.Store3(db + 32, asuint(radiance * sf.e));
        Rad.Store3(db + 48, asuint(rtRad * sf.e));
        Rad.Store3(db + 64, asuint(sf.probe * sf.e));
        Rad.Store3(db + 80, asuint(r));
        Rad.Store3(db + 96, asuint(sf.w));
        Rad.Store(db + 108, asuint(sf.rough));
        // 0.5.195: the same ray against everything reflection rays leave out (mask 0xF6: glass, effects, glowing cards,
        // phantoms, windows), player skipped: what is hidden from reflections along this ray. Neon: a floor reflected a
        // screen straight through a big billboard standing in the way.
        RayQuery<RAY_FLAG_SKIP_PROCEDURAL_PRIMITIVES> aq;
        aq.TraceRayInline(Scene, RAY_FLAG_NONE, 0xB6u, ray);
        PROCEED_ALPHA_NOPLAYER(aq)
        const bool ah = aq.CommittedStatus() == COMMITTED_TRIANGLE_HIT;
        const uint aInst = ah ? aq.CommittedInstanceID() : 0xFFFFFFFFu;
        const uint aLod = ah ? Lods.Load(aInst * 80) : 0u;
        const uint aMat = (aLod >> 13) & 0x7FFFu;
        const bool aStd = ah && (aLod & 0x1Fu) == 0u && aMat < MaterialCount;
        Rad.Store4(db + 112, uint4(ah ? 1u : 0u, aInst, asuint(ah ? aq.CommittedRayT() : -1.0f), aLod));
        Rad.Store4(db + 128, uint4(ah ? aq.CommittedInstanceContributionToHitGroupIndex() : 0u, ah && aq.CommittedTriangleFrontFace() ? 1u : 0u,
            aStd ? Materials.Load(aMat * 288 + 108) : 0u, aStd ? Materials.Load(aMat * 288 + 16) : 0u));
    }
    // 0.5.72: reflection source view (Alt+Numpad 0): green = colour from last frame's image (on-screen hit), blue = no
    // hit (the game's probe). 0.5.73 splits the ray-traced case by reason: red = the hit was off screen last frame,
    // yellow = on screen but the distance there didn't match (another surface in front, or our full-detail copy vs the
    // game's simpler distant model), white = on screen but marked unusable (smoke, glass, metal), magenta = the ray hit
    // something within 50 cm + 3% of the view distance of its start (likely the surface's own copy).
    if (Flags & 8192u)
    {
        const bool hit = rq.CommittedStatus() == COMMITTED_TRIANGLE_HIT;
        float3 src = float3(0.0f, 0.0f, 0.6f);
        if (hit && rq.CommittedRayT() < 0.5f + 0.03f * sf.viewDist)
            src = float3(0.6f, 0.0f, 0.6f);  // 0.5.76: checked first (a self-hit lands on its own on-screen pixel)
        else if (onScreen)
            src = float3(0.0f, 0.6f, 0.0f);
        else if (hit)
            src = lookup == 3u ? float3(0.6f, 0.6f, 0.0f) : lookup == 2u ? float3(0.6f, 0.6f, 0.6f) : float3(0.6f, 0.0f, 0.0f);
        radiance = src / max(sf.e, 1e-6f);
    }
    radiance = min(radiance, 16.0f / max(sf.e, 1e-6f));  // firefly guard (0.4.3: 16x the exposure's white, was 64x)
    Rad.Store4(radAddr, uint4(f32tof16(radiance.r) | (f32tof16(radiance.g) << 16), f32tof16(radiance.b) | (f32tof16(sf.rough) << 16),
                              asuint(sf.viewDist), PackNormal(sf.n)));
}

// Weight of one trace sample for the full-resolution pixel `sf` (normal, distance and roughness must agree).
float SampleWeight(uint4 d, Surface sf, out float3 L)
{
    L = float3(f16tof32(d.x), f16tof32(d.x >> 16), f16tof32(d.y));
    const float vd = asfloat(d.z);
    if (vd <= 0.0f)
        return 0.0f;
    float wt = pow(saturate(dot(UnpackNormal(d.w), sf.n)), 16.0f);
    wt *= saturate(1.0f - abs(vd - sf.viewDist) / (0.03f * sf.viewDist + 0.05f));
    wt *= saturate(1.0f - abs(f16tof32(d.y >> 16) - sf.rough) * 4.0f);
    return wt / (1.0f + dot(L * sf.e, float3(0.2126f, 0.7152f, 0.0722f)));  // Karis: tames bright outliers
}

[numthreads(8, 8, 1)]
void Resolve(uint3 tid : SV_DispatchThreadID)
{
    const uint2 p = tid.xy;
    if (p.x >= Size.x || p.y >= Size.y)
        return;
    const uint addr = p.y * PitchBytes + p.x * 4;
    const Surface sf = LoadSurface(p, addr);
    if ((Flags & 32u) && all(p == Size / 2))
    {
        // 0.2.65: F8 dump of the G-buffer and the reflection decision at the screen centre, into the unused tail of the
        // glossy-sample buffer (read back by RecordReflectionDebug): 0 'MDMP', 4 depth, 8 type word, 12..24 material
        // (ao, rough, metal, w), 28 flags (1 valid, 2 keep game), 32 k, 36 ndv, 40..48 weight, 52..60 game value,
        // 64..72 albedo, 76 material table index word (t5).
        uint2 gs;
        GDepth.GetDimensions(gs.x, gs.y);
        const uint2 g = min(uint2((float2(p) + 0.5f) / float2(Size) * float2(gs)), gs - 1);
        const uint d = Size.x * Size.y * 16 - 512;
        const float4 m = GMat[g];
        Rad.Store(d + 0, 0x504D444Du);
        // 0.5.40: and every lamp near the centre surface (Numpad . probe), 4096 bytes before the end of the buffer.
        if ((Flags & 16u) && sf.viewDist > 0.0f)
        {
            DumpLamps(Size.x * Size.y * 16 - 4096, sf.posRel, sf.n, (GType[g] >> 4) & 15u, sf.viewDist);
            DumpGiRays(Size.x * Size.y * 16 - 4096 + 3328, sf.posRel, DecodeNormalWorld(GNormal[g].xy), sf.viewDist);  // 0.5.47
        }
        else
            Rad.Store4(Size.x * Size.y * 16 - 4096, uint4(0x504D414Cu, 0u, (GType[g] >> 4) & 15u, asuint(sf.viewDist)));
        Rad.Store(d + 4, asuint(GDepth[g]));
        Rad.Store(d + 8, GType[g]);
        Rad.Store4(d + 12, asuint(m));
        Rad.Store(d + 28, (sf.valid ? 1u : 0u) | (sf.keepGame ? 2u : 0u));
        Rad.Store(d + 32, asuint(sf.k));
        Rad.Store(d + 36, asuint(sf.ndv));
        Rad.Store3(d + 40, asuint(sf.w));
        Rad.Store3(d + 52, asuint(sf.game));
        Rad.Store3(d + 64, asuint(GAlbedo[g].rgb));
        Rad.Store(d + 76, asuint(GMatIdx[g].z));
        // 0.3.5: what the crosshair ray hits: 96 instance (~0 = nothing), 100 LOD dword 0 (material | family), 104 distance,
        // 108 texture set index (material +116), 112 mesh, 128..415 standard material entry (family 0), 416..455 texture set.
        const float2 ndc = float2(((float2(p) + 0.5f) / float2(Size)).x * 2.0f - 1.0f, 1.0f - ((float2(p) + 0.5f) / float2(Size)).y * 2.0f);
        const float4 hn = ndc.x * PerSceneRows[13] + ndc.y * PerSceneRows[14] + PerSceneRows[15] + PerSceneRows[16];
        RayDesc cr;
        cr.Origin = PerSceneRows[0].xyz;
        cr.Direction = normalize(hn.xyz / hn.w);
        cr.TMin = 0.5f;
        cr.TMax = 1.0e5f;
        // 0.5.196: every instance mask, the player skipped (it stopped on the first-person weapon 0.6-1 m out, Neon probes).
        RayQuery<RAY_FLAG_SKIP_PROCEDURAL_PRIMITIVES> cq;
        cq.TraceRayInline(Scene, RAY_FLAG_NONE, 0xFFu, cr);
        while (cq.Proceed())
        {
            if (cq.CandidateType() == CANDIDATE_NON_OPAQUE_TRIANGLE && cq.CandidateInstanceContributionToHitGroupIndex() != 1u)
                cq.CommitNonOpaqueTriangleHit();
        }
        Rad.Store(d + 96, 0xFFFFFFFFu);
        if (cq.CommittedStatus() == COMMITTED_TRIANGLE_HIT && MaterialCount != 0)
        {
            const uint inst = cq.CommittedInstanceID();
            const uint bucket = Lods.Load(inst * 80);
            const uint mat = (bucket >> 13) & 0x7FFFu;
            Rad.Store(d + 96, inst);
            Rad.Store(d + 100, bucket);
            Rad.Store(d + 104, asuint(cq.CommittedRayT()));
            Rad.Store(d + 112, RecordMesh(inst));
            uint ts = 0xFFFFFFFFu;
            if ((bucket & 0x1Fu) == 0 && mat < MaterialCount)
            {
                for (uint b = 0; b < 288; b += 4) Rad.Store(d + 128 + b, Materials.Load(mat * 288 + b));
                ts = Materials.Load(mat * 288 + 116);
                if (ts < 8192)
                    for (uint t = 0; t < 40; t += 4) Rad.Store(d + 416 + t, TextureSets.Load(ts * 40 + t));
            }
            Rad.Store(d + 108, ts);
        }
    }
    if (!sf.valid)
    {
        // not traced: the game's value, or none (0.2.31); 0.5.104: the game's value fades out with the fade-in
        Out.Store(addr, sf.keepGame ? GameSpec.Load(addr) : PackR11G11B10(UnpackR11G11B10(GameSpec.Load(addr)) * (1.0f - RtFade())));
        return;
    }
    // 0.2.34: joint upsample + filter. Samples live on the trace grid; each is weighted against THIS pixel's own
    // normal, distance and roughness, so edges stay sharp at half resolution. The 2x2 trace cells around the
    // pixel are always gathered, plus a Vogel disk (radius ~ sqrt(roughness)) on rough surfaces.
    const uint2 ts = TraceSize();
    const float2 c = (float2(p) + 0.5f) / float(TraceScale) - 0.5f;
    const int2 base = int2(floor(c));
    float3 sum = 0;
    float wsum = 0;
    float3 L;
    [unroll] for (int k = 0; k < 4; ++k)
    {
        const int2 q = clamp(base + int2(k & 1, k >> 1), int2(0, 0), int2(ts) - 1);
        const float wt = SampleWeight(Rad.Load4(GlassMomentIndex + (uint(q.y) * ts.x + uint(q.x)) * 16), sf, L);  // 0.3.4: accumulated
        sum += L * wt;
        wsum += wt;
    }
    // 0.5.149: mixed raw mode (Flags bit 17): polished surfaces go to Ray Reconstruction unblurred (fading in over roughness
    // 0.15..0.25, so there is no seam).
    const float rawMix = (Flags & 131072u) ? 1.0f - smoothstep(0.08f, 0.15f, sf.rough) : 0.0f;  // 0.5.152: was 0.15..0.25
    const float radius = BlurPx * sqrt(sf.rough) / float(TraceScale) * (1.0f - rawMix);
    if (radius >= 0.75f)
    {
        const int taps = sf.rough > 0.5f ? 20 : 12;  // 0.2.31: more taps on rough surfaces
        const float rot = Ign(float2(p)) * 2.0f * kPi;
        [loop] for (int i = 0; i < taps; ++i)
        {
            const float rr = radius * sqrt((float(i) + 0.5f) / float(taps));
            const float th = float(i) * 2.39996323f + rot;
            const int2 q = clamp(int2(round(c + rr * float2(cos(th), sin(th)))), int2(0, 0), int2(ts) - 1);
            const float wt = SampleWeight(Rad.Load4(GlassMomentIndex + (uint(q.y) * ts.x + uint(q.x)) * 16), sf, L);
            sum += L * wt;
            wsum += wt;
        }
    }
    const float3 Lf = wsum > 0.0f ? sum / wsum : sf.probe;
    const float3 rt = sf.w * Lf * sf.e * Scale;
    Out.Store(addr, PackR11G11B10(lerp(sf.game, rt, sf.k * RtFade())));  // 0.5.104: x fade-in
}

[numthreads(8, 8, 1)]
void main(uint3 tid : SV_DispatchThreadID)
{
    if (Mode == 5)
    {
        TraceGlossy(tid.xy);  // 0.2.34: dispatched over the trace grid
        return;
    }
    const uint2 p = tid.xy;
    if (p.x >= Size.x || p.y >= Size.y)
        return;
    const uint addr = p.y * PitchBytes + p.x * 4;
    if (Mode == 7)
    {
        // 0.2.46: G-buffer material type legend. 0 black, 1 red, 2 green, 3 blue, 4 yellow, 5 cyan, 6 magenta, 7 white,
        // 8 orange, 9 purple, 10 teal, 11 pink, 12 grey, 13 brown, 14 lime, 15 navy.
        static const float3 kLegend[16] = {
            float3(0, 0, 0), float3(1, 0, 0), float3(0, 1, 0), float3(0, 0, 1), float3(1, 1, 0), float3(0, 1, 1), float3(1, 0, 1), float3(1, 1, 1),
            float3(1, 0.5f, 0), float3(0.5f, 0, 1), float3(0, 0.5f, 0.5f), float3(1, 0.5f, 0.75f), float3(0.5f, 0.5f, 0.5f), float3(0.5f, 0.25f, 0),
            float3(0.5f, 1, 0), float3(0, 0, 0.5f) };
        uint2 gs3;
        GDepth.GetDimensions(gs3.x, gs3.y);
        const uint2 g3 = min(uint2((float2(p) + 0.5f) / float2(Size) * float2(gs3)), gs3 - 1);
        const float3 c = GDepth[g3] <= 0.0f ? float3(0, 0, 0) : kLegend[GType[g3] & 15u];
        Out.Store(addr, PackR11G11B10(c * Scale * 4.0f));
        return;
    }
    if (Mode == 6)
    {
        // 0.2.45: coverage. What the RT reflection pass does with each pixel: green = RT replaces the reflection
        // (brightness = blend weight), red = left to the game (material type 1/8), yellow = left to the game for another
        // reason, grey = no surface. Blue adds the G-buffer material type (0..15 -> 0..1).
        uint2 gs2;
        GDepth.GetDimensions(gs2.x, gs2.y);
        const float2 uv2 = (float2(p) + 0.5f) / float2(Size);
        const uint2 g2 = min(uint2(uv2 * float2(gs2)), gs2 - 1);
        const uint type = GType[g2] & 15u;
        const Surface sf = LoadSurface(p, addr);
        float3 c;
        if (GDepth[g2] <= 0.0f)
            c = float3(0.15f, 0.15f, 0.15f);
        else if (type == 1 || type == 8)
            c = float3(1.0f, 0.0f, 0.0f);
        else if (sf.valid)
            c = float3(0.0f, 0.25f + 0.75f * sf.k, 0.0f);
        else
            c = float3(1.0f, 1.0f, 0.0f);
        c.b = float(type) / 15.0f;
        Out.Store(addr, PackR11G11B10(c * Scale));
        return;
    }

    uint2 gs;
    GDepth.GetDimensions(gs.x, gs.y);
    const float2 uv = (float2(p) + 0.5f) / float2(Size);
    const uint2 g = min(uint2(uv * float2(gs)), gs - 1);
    const float depth = GDepth[g];
    if (depth <= 0.0f)
    {
        Out.Store(addr, 0u);
        return;
    }
    const float3 n = DecodeNormalWorld(GNormal[g].xy);
    const float rough = saturate(GMat[g].y);
    const float2 ndc = float2(uv.x * 2.0f - 1.0f, 1.0f - uv.y * 2.0f);
    const float4 h = ndc.x * PerSceneRows[13] + ndc.y * PerSceneRows[14] + depth * PerSceneRows[15] + PerSceneRows[16];
    const float3 posRel = h.xyz / h.w;
    const float viewDist = length(posRel);
    const float3 view = posRel / max(viewDist, 1e-4f);
    const float3 r = reflect(view, n);
    RayDesc ray;
    ray.Origin = PerSceneRows[0].xyz + posRel + n * (0.05f + viewDist * 0.002f);
    ray.Direction = r;
    ray.TMin = 0.0f;
    ray.TMax = MaxDistance;

    float3 colour;
    if (Mode == 1)
    {
        colour = n * 0.5f + 0.5f;
    }
    else if (Mode == 3)
    {
        colour = rough.xxx;
    }
    else
    {
        RayQuery<RAY_FLAG_SKIP_PROCEDURAL_PRIMITIVES> q;
        q.TraceRayInline(Scene, RAY_FLAG_NONE, kSolidMask, ray);
        PROCEED_ALPHA_NOPLAYER(q)
        if (q.CommittedStatus() == COMMITTED_TRIANGLE_HIT && Mode == 4)
        {
            colour = ShadeHit(ray.Origin, r, q.CommittedRayT(), q.CommittedInstanceID(), q.CommittedPrimitiveIndex(),
                q.CommittedTriangleBarycentrics(), q.CommittedObjectToWorld3x4(), Ambient.xxx, 1.0f,
                float2(viewDist * PixelAngle(), PixelAngle()));
        }
        else if (q.CommittedStatus() == COMMITTED_TRIANGLE_HIT)
        {
            const float t = q.CommittedRayT();
            colour = HashColour(q.CommittedInstanceID()) * (1.0f / (1.0f + t * 0.01f));
        }
        else if (Mode == 4)
        {
            colour = float3(0.35f, 0.5f, 0.8f) * Ambient * 2.0f;
        }
        else
        {
            colour = float3(0.25f, 0.45f, 0.9f) * saturate(r.z * 0.5f + 0.5f);
        }
    }
    Out.Store(addr, PackR11G11B10(colour * Scale));
}

// ---------------------------------------------------------------- 0.2.51 (G3): RT reflections on thin glass
// Thin glass is not in the G-buffer: it is drawn after the opaque scene with moment-based OIT. This pass runs right after
// CompositeMomentBasedOIT, on a copy of the HDR scene target (Out). Per pixel:
//   1. Skip unless the OIT moments say a blended surface covers the pixel (b0 > GlassMinCoverage). Additive effects
//      (light beams, glows) don't write moments, so they never get a reflection.
//   2. Trace a camera ray against the see-through instances only (mask 0x02: material flags +108 bit 0 clear) up to just
//      before the opaque surface. A hit there is the glass surface (thick glass in the G-buffer sits at the opaque depth
//      and is excluded by the margin: it already has its RT reflection).
//   3. Mirror ray from the glass (Schlick Fresnel, F0 0.04), shaded like the main reflection pass, added on top.
float3 GeometricNormal(uint instance, uint prim, float3x4 o2w, float3 dir)
{
    float3 n = -dir;
    if (MaterialCount == 0)
        return n;
    const uint meshB = RecordMesh(instance) * 52;
    const uint posHandle = Meshes.Load(meshB + 0);
    if ((posHandle & 0x3FFFu) < 8)
        return n;
    const uint3 idx = TriangleIndices(meshB, prim);
    ByteAddressBuffer vb = ResourceDescriptorHeap[kBindlessBase + (posHandle & 0x3FFFu)];
    const uint vbase = (posHandle >> 6) & 0xFFFF00u;
    const float3 p0 = LoadPosition(vb, vbase, idx.x), p1 = LoadPosition(vb, vbase, idx.y), p2 = LoadPosition(vb, vbase, idx.z);
    const float3 on = cross(p1 - p0, p2 - p0);
    if (dot(on, on) <= 0.0f)
        return n;
    n = normalize(mul((float3x3)o2w, on));
    return dot(n, dir) > 0.0f ? -n : n;  // face the camera
}

// 0.5.61: smoke-proof thin glass. Until now the reflection was switched (and faded) per pixel by the game's transparency
// coverage b0, which drifting smoke changes every frame. Two things went wrong under smoke:
//   - objects tagged as see-through that the game never draws as glass (light beams, glow cards, other additive or
//     hidden meshes) got a mirror reflection exactly where smoke drifted over them, and lost it when it moved on;
//   - real glass with a faint coverage of its own got a strength that followed the smoke density.
// Now every tagged object earns a score: the share of its pixels where the game draws something see-through, sampled
// on a rotating 1-in-16 pixel pattern whether or not anything is drawn there (so the sample is unbiased), and averaged
// over frames by GlassScore (slow up, fast down). Real glass is always covered: score ~1. A mesh only revealed by smoke
// is covered only where the smoke is: low score, no reflection. The strength then depends on the object's score, not
// on the smoke over each pixel, so it cannot flicker with it.
// Stats live in Out after the image (Out = the glass buffer): GlassStatsBase + 8 i = (samples, covered) for record i,
// GlassStatsBase + 8 cap + 4 i = score (float). cap = GlassStatCap. Flags bit 10 = score gate off (0.5.60 behaviour).
#define GlassStatsBase asuint(FadeStart)
#define GlassStatCap   asuint(FadeEnd)
// 0.5.70: after the scores: this frame's glass reflection per pixel (8 B: R11G11B10 contribution, f32 glass distance,
// 0 = no glass), blurred and added by GlassComposite; then the camera rows (PerScene 0..16) of the frame whose image the
// GI capture holds, for the on-screen lookup (Flags bit 11).
// 0.5.96: then per record (standoff samples, samples clearly off the surface behind) at GlassStatsBase + 12 cap + 8 i and
// the standoff score at GlassStatsBase + 20 cap + 4 i (see GlassStandoff).
#define GlassStandBase      (GlassStatsBase + GlassStatCap * 12u)
#define GlassStandScoreBase (GlassStatsBase + GlassStatCap * 20u)
#define GlassReflBase  (GlassStatsBase + GlassStatCap * 24u)
#define GlassCamBase   (GlassReflBase + Size.x * Size.y * 8u)
// 0.5.98: 64-frame ring of what the glass pass decided at the screen-centre pixel (32 B per frame), read back by the
// Numpad . probe: frame, stage | bits, instance, glass distance, candidates (first | fallback << 16), standoff weight,
// final weight, reflection HDR luminance.
#define GlassRingBase  (GlassCamBase + 512u)

float GlassScore(uint inst)
{
    if (inst >= GlassStatCap)
        return 1.0f;  // not tracked: trust the tag
    const float s = asfloat(Out.Load(GlassStatsBase + GlassStatCap * 8u + inst * 4u));
    return (s >= 0.0f && s <= 1.0f) ? s : 0.0f;  // also catches NaN
}

// Max of the 2x2 half-res b0 texels around the pixel: the half-res mask is blocky, and a pane's edge pixels would
// otherwise read the texel next to the pane and count as uncovered.
float CoverageAt(uint2 p)
{
    Texture2D<float> moments = ResourceDescriptorHeap[GlassMomentIndex];
    uint2 ms;
    moments.GetDimensions(ms.x, ms.y);
    const float2 f = (float2(p) + 0.5f) * float2(ms) / float2(Size) - 0.5f;
    const int2 a = clamp(int2(floor(f)), int2(0, 0), int2(ms) - 1);
    const int2 b = min(a + 1, int2(ms) - 1);
    return max(max(moments.Load(int3(a, 0)), moments.Load(int3(b.x, a.y, 0))),
               max(moments.Load(int3(a.x, b.y, 0)), moments.Load(int3(b, 0))));
}

[numthreads(8, 8, 1)]
void Glass(uint3 tid : SV_DispatchThreadID)
{
    const uint2 p = tid.xy;
    if (p.x >= Size.x || p.y >= Size.y)
        return;
    // Flags bit 8 = stage debug view (see the debug colours below).
    const bool debugView = (Flags & 8u) != 0;
    const bool gated = GlassMinCoverage >= 0.0f;
    const bool scoreGate = gated && (Flags & 1024u) == 0u;
    const float b0 = CoverageAt(p);
    const bool covered = b0 > max(GlassMinCoverage, 1.0e-4f);
    // 0.5.61: the statistics pixel of this 4x4 block this frame (rotates through all 16 over 16 frames).
    const bool rotPixel = ((p.x & 3u) | ((p.y & 3u) << 2)) == (Frame & 15u);  // 0.5.96: also samples the standoff score
    const bool statPixel = scoreGate && rotPixel;
    const bool centre = (Flags & 32u) && all(p == Size / 2);
    const bool ringPixel = all(p == Size / 2);  // 0.5.98
    uint ringBits = 0u, ringInst = 0xFFFFFFFFu, gc_ = 0u, gcFirst = 0u, gcFall = 0u;
    float ringT = 0.0f, ringStand = -1.0f, ringValid = -1.0f, ringLum = -1.0f;
    // 0.5.115: 48 B per frame: + the reflection ray's hit instance, its LOD dword, the screen lookup result and the glow added
    uint ringHit = 0xFFFFFFFFu, ringHitLod = 0u, ringLookup = 0u;
    float ringGlow = 0.0f;
    // 0.5.125: + 16 B: the reflection hit's albedo, emission, lamp light and ambient + sun (HDR luminance, albedo plain)
    float4 ringParts = -1.0f;
    #define GLASS_RING(stage) { if (ringPixel) { const uint ra_ = GlassRingBase + (Frame & 63u) * 64u; Out.Store4(ra_ + 48u, asuint(ringParts)); Out.Store4(ra_, uint4(Frame, (stage) | ringBits, ringInst, asuint(ringT))); Out.Store4(ra_ + 16u, uint4(gcFirst | (gcFall << 16), asuint(ringStand), asuint(ringValid), asuint(ringLum))); Out.Store4(ra_ + 32u, uint4(ringHit, ringHitLod, ringLookup, asuint(ringGlow))); } }
    const uint addr = p.y * PitchBytes + p.x * 4;
    const uint reflAddr = GlassReflBase + (p.y * Size.x + p.x) * 8u;
    Out.Store2(reflAddr, uint2(0u, 0u));  // 0.5.70: no glass reflection here unless written below
    const float3 scene = UnpackR11G11B10(Out.Load(addr));
    const float sceneLum = dot(scene, float3(0.3f, 0.59f, 0.11f)) + 0.02f;
    if (centre)
    {
        // 0.3.6: the final HDR colour and exposure at the crosshair (calibrates material emission against the screen).
        Rad.Store3(416, asuint(scene));
        Rad.Store(428, asuint(Exposure()));
    }
    // 0.5.236: RT water reflections (prototype). The game draws water in its own forward pass, not in the G-buffer, so the
    // main reflection pass never sees it. Here, after the water is drawn: a camera ray against the water tiles only (mask
    // 0x40) up to the opaque surface; where it hits, the pixel is water. A mirror ray off the tile (water F0 0.02, a fixed
    // per-pixel GGX jitter of WaterRough, then GlassComposite's blur) is shaded like a glass reflection and added; the game's
    // own water colour is dimmed by Fresnel x WaterReplace first, so its cubemap reflection doesn't double the RT one.
    // No wave normals yet (the tile is flat): the game's waves stay in its own shading underneath.
    #define WaterRough    f16tof32(asuint(GlassRoughScale) & 0xFFFFu)  // 0.5.239: half floats: roughness | reflectivity << 16
    #define WaterBase     f16tof32(asuint(GlassRoughScale) >> 16)
    #define WaterReplace  MinWeight
    #define WaterStrength f16tof32(SmoothTypes & 0xFFFFu)  // 0.5.237: half floats: strength | wave slope << 16
    #define WaterWaves    f16tof32(SmoothTypes >> 16)
    if ((Flags & (1u << 22)) && !(Flags & 8u))
    {
        Texture2D<float> wDepthTex = ResourceDescriptorHeap[GlassDepthIndex];
        const float wDepth = wDepthTex.Load(int3(p, 0));
        const float2 wuv = (float2(p) + 0.5f) / float2(Size);
        const float2 wndc = float2(wuv.x * 2.0f - 1.0f, 1.0f - wuv.y * 2.0f);
        const float4 wNear = wndc.x * PerSceneRows[13] + wndc.y * PerSceneRows[14] + PerSceneRows[15] + PerSceneRows[16];
        const float3 wdir = normalize(wNear.xyz / wNear.w);
        float wOpaque = 1.0e5f;
        if (wDepth > 0.0f)
        {
            const float4 wh = wndc.x * PerSceneRows[13] + wndc.y * PerSceneRows[14] + wDepth * PerSceneRows[15] + PerSceneRows[16];
            wOpaque = length(wh.xyz / wh.w);
        }
        RayDesc wr;
        wr.Origin = PerSceneRows[0].xyz;
        wr.Direction = wdir;
        wr.TMin = 0.05f;
        // 0.5.240: up to just PAST the depth: the Water pass writes depth, so the depth here is often the water surface
        // itself, and stopping short of it (0.5.236-0.5.239) found no water at all.
        wr.TMax = min(wOpaque + 0.15f + wOpaque * 0.005f, 3000.0f);
        if (wr.TMax > wr.TMin)
        {
            RayQuery<RAY_FLAG_SKIP_PROCEDURAL_PRIMITIVES | RAY_FLAG_FORCE_OPAQUE> wq;
            wq.TraceRayInline(Scene, RAY_FLAG_NONE, 0x40u, wr);
            wq.Proceed();
            if (wq.CommittedStatus() == COMMITTED_TRIANGLE_HIT)
            {
                const float tw = wq.CommittedRayT();
                float3 wn = GeometricNormal(wq.CommittedInstanceID(), wq.CommittedPrimitiveIndex(), wq.CommittedObjectToWorld3x4(), wdir);
                // 0.5.237: animated ripples (four directional waves, 0.6-6 m long, sum of slopes scaled to fWaterWaves) on an
                // up-facing surface, until the game's own wave normals are found (the water survey in the log).
                if (WaterWaves > 0.0f && wn.z > 0.7f)
                {
                    const float3 wp = wr.Origin + wdir * tw;
                    const float tsec = float(Frame) / 60.0f;
                    const float4 kW[4] = { float4(0.83f, 0.56f, 5.7f, 1.6f), float4(-0.45f, 0.89f, 2.9f, 1.1f),
                                           float4(0.97f, -0.24f, 1.3f, 0.75f), float4(-0.71f, -0.70f, 0.63f, 0.5f) };
                    const float kS[4] = { 0.40f, 0.30f, 0.20f, 0.10f };
                    float2 slope = 0.0f;
                    [unroll] for (uint i = 0; i < 4; ++i)
                    {
                        const float kk = 6.2831853f / kW[i].z;
                        slope += kW[i].xy * (kS[i] * cos(kk * (dot(kW[i].xy, wp.xy) - kW[i].w * tsec)));
                    }
                    wn = normalize(float3(-slope * WaterWaves, 1.0f));
                }
                const float ndvW = saturate(dot(wn, -wdir));
                const float fw = 0.02f + 0.98f * pow(1.0f - ndvW, 5.0f);
                float3 rw = reflect(wdir, wn);
                if (WaterRough > 0.0f)  // fixed per pixel (no frame-to-frame noise), smoothed by GlassComposite's blur
                {
                    const float2 u = float2(Ign(float2(p)), Ign(float2(p.yx) + 17.0f));
                    rw = SampleGgxReflection(wn, -wdir, WaterRough * WaterRough, u);
                }
                RayDesc wray;
                wray.Origin = wr.Origin + wdir * tw + wn * (0.02f + tw * 0.001f);
                wray.Direction = rw;
                wray.TMin = 0.0f;
                wray.TMax = MaxDistance;
                RayQuery<RAY_FLAG_SKIP_PROCEDURAL_PRIMITIVES> wrq;
                wrq.TraceRayInline(Scene, RAY_FLAG_NONE, kReflectMask, wray);
                PROCEED_ALPHA_NOPLAYER(wrq)
                const float we = max(Exposure(), 1e-6f);
                float3 wrad;
                if (wrq.CommittedStatus() == COMMITTED_TRIANGLE_HIT)
                {
                    const float pix = PixelAngle();
                    wrad = ShadeHit(wray.Origin, rw, wrq.CommittedRayT(), wrq.CommittedInstanceID(), wrq.CommittedPrimitiveIndex(),
                        wrq.CommittedTriangleBarycentrics(), wrq.CommittedObjectToWorld3x4(), Ambient.xxx * ProbeAmbient / we, 1.0f / we,
                        float2(tw * pix, pix));
                    if ((Flags & (1u << 20)) && wrq.CommittedInstanceID() < kShadeCacheCap)
                    {
                        const float4 corr = asfloat(Rad.Load4(ShadeCacheAddr(wrq.CommittedInstanceID())));
                        if (corr.w > 0.5f && all(isfinite(corr)))
                            wrad *= clamp(corr.rgb, 1.0f / 64.0f, 8.0f);
                        wrad += GlowOf(ReflGlowAddr(wrq.CommittedInstanceID()), wrq.CommittedInstanceID());
                    }
                    // last frame's lit image where the hit was on screen (as glass, 0.5.70)
                    if (Flags & 2048u)
                    {
                        const float3 prel = wray.Origin + rw * wrq.CommittedRayT() - asfloat(Out.Load3(GlassCamBase));
                        const float4 clip = prel.x * asfloat(Out.Load4(GlassCamBase + 80)) + prel.y * asfloat(Out.Load4(GlassCamBase + 96)) +
                                            prel.z * asfloat(Out.Load4(GlassCamBase + 112)) + asfloat(Out.Load4(GlassCamBase + 128));
                        if (clip.w > 1e-4f)
                        {
                            const float2 uvp = float2(clip.x / clip.w * 0.5f + 0.5f, 0.5f - clip.y / clip.w * 0.5f);
                            if (all(uvp >= 0.0f) && all(uvp < 1.0f))
                            {
                                const uint2 pp = min(uint2(uvp * float2(Size)), Size - 1);
                                const uint2 d = PrevFrame.Load2((pp.y * Size.x + pp.x) * 8);
                                const float expect = length(prel);
                                if (abs(PrevDistance(d.y) - expect) < 0.03f * expect + 0.1f)
                                    wrad = UnpackR11G11B10(d.x) / we;
                            }
                        }
                    }
                }
                else
                {
                    // sky: no RT result; leave the game's own (sky) reflection there
                    wrad = -1.0f;
                }
                // 0.5.239: crosshair ring (stage 6 = water): the water tile, its distance, what the reflection hit, the weight.
                ringInst = wq.CommittedInstanceID();
                ringT = tw;
                if (wrq.CommittedStatus() == COMMITTED_TRIANGLE_HIT)
                {
                    ringHit = wrq.CommittedInstanceID();
                    ringHitLod = Lods.Load(ringHit * 80u);
                    ringBits |= 128u;
                }
                if (wrad.x >= 0.0f)
                {
                    wrad = min(wrad, 4.0f / we);
                    // 0.5.239: the game's water is far more reflective than real water (physical Fresnel: 2-5% at usual viewing
                    // angles), so the RT reflection was too faint to see (a companion on the bank didn't show). The weight now
                    // starts at WaterBase (fRTWaterReflectivity, 0.35) and rises to 1 at grazing angles.
                    const float k = saturate(lerp(saturate(WaterBase), 1.0f, fw) * max(WaterStrength, 0.0f));
                    ringValid = k;
                    ringLum = dot(wrad * we, float3(0.3f, 0.59f, 0.11f));
                    Out.Store(addr, PackR11G11B10(scene * (1.0f - saturate(k) * saturate(WaterReplace))));
                    Out.Store2(reflAddr, uint2(PackR11G11B10(wrad * we * k), asuint(max(tw, 1e-3f))));
                }
                GLASS_RING(6u)
                return;  // a water pixel (glass in front of water isn't handled yet)
            }
        }
    }
    // Debug colours (0.2.56): blue = not covered by OIT glass; magenta = covered, camera ray found nothing; pure red =
    // covered, but the depth buffer leaves the ray no room; yellow = hit a glass-tagged instance; white = hit an
    // instance not tagged as glass (still reflected). 0.5.61: orange = hit an object the game doesn't draw as glass
    // (low score: only smoke covers it), so no reflection; green = a reflecting object still fading in.
    float3 dbg = float3(0.0f, 0.0f, 1.0f) + (covered ? float3(1.0f, 0.0f, 0.0f) : 0.0f);
    #define GLASS_DEBUG_OUT { if (debugView) Out.Store(addr, PackR11G11B10(lerp(scene, dbg * sceneLum * 2.0f, 0.6f))); }
    if (covered) ringBits |= 16u;
    if (gated && !covered && !statPixel)
    {
        GLASS_DEBUG_OUT
        GLASS_RING(1u)
        return;
    }

    Texture2D<float> depthTex = ResourceDescriptorHeap[GlassDepthIndex];
    const float depth = depthTex.Load(int3(p, 0));
    const float2 uv = (float2(p) + 0.5f) / float2(Size);
    const float2 ndc = float2(uv.x * 2.0f - 1.0f, 1.0f - uv.y * 2.0f);
    const float4 hNear = ndc.x * PerSceneRows[13] + ndc.y * PerSceneRows[14] + PerSceneRows[15] + PerSceneRows[16];  // depth 1 = near plane
    const float3 dir = normalize(hNear.xyz / hNear.w);
    float opaque = 1.0e5f;  // sky: nothing behind
    if (depth > 0.0f)
    {
        const float4 h = ndc.x * PerSceneRows[13] + ndc.y * PerSceneRows[14] + depth * PerSceneRows[15] + PerSceneRows[16];
        opaque = length(h.xyz / h.w);
    }
    RayDesc pr;
    pr.Origin = PerSceneRows[0].xyz;
    pr.Direction = dir;
    // 0.2.67: was 0.5 m, to get past the player's own head. 0.5.82: 0.05 m; the camera ray skips the player since 0.5.69,
    // and glass within 0.5 m of the camera got no reflection: a blank disc on a pane you stand close to.
    pr.TMin = 0.05f;
    pr.TMax = opaque - (0.05f + opaque * 0.01f);
    if (pr.TMax <= pr.TMin)
    {
        if (covered) dbg = float3(1.0f, 0.0f, 0.0f);
        GLASS_DEBUG_OUT
        GLASS_RING(2u)
        return;
    }
    // 0.2.56: glass-tagged instances first; then (optional) anything else in front of the opaque surface, for window
    // panes whose material isn't tagged as see-through.
    // 0.5.69: the camera ray skips the player (hit group 1). It used to force everything opaque, so the player tag did
    // nothing here: the first-person gun's lens and sight parts are glass-tagged, and our copy of the gun (at its world
    // position, not where the game draws the first-person view) was taken for a window: a pale gun-shaped reflection
    // next to the real gun. Every other candidate is committed as before (no alpha test on the camera ray).
    // 0.5.97: the candidate cap was 64. Candidates don't arrive nearest first, so a ray toward the Neon smoke and truss
    // layers used up 64 far ones before reaching the storefront pane 0.4 m away: magenta (no pane) patches that changed
    // every frame = the flicker behind the glass. 512 still guards against a runaway loop (the 0.3.2 hang).
    #define GLASS_CAMERA_PROCEED(q) { gc_ = 0; while (q.Proceed()) { if (q.CandidateType() == CANDIDATE_NON_OPAQUE_TRIANGLE) {         if (++gc_ > 512) q.Abort();         else if (q.CandidateInstanceContributionToHitGroupIndex() != 1u) q.CommitNonOpaqueTriangleHit(); } } }
    RayQuery<RAY_FLAG_SKIP_PROCEDURAL_PRIMITIVES> gq;
    gq.TraceRayInline(Scene, RAY_FLAG_NONE, 0x02u, pr);
    GLASS_CAMERA_PROCEED(gq)
    gcFirst = min(gc_, 65535u);
    bool tagged = gq.CommittedStatus() == COMMITTED_TRIANGLE_HIT;
    bool glassHit = tagged;
    // 0.3.8: the untagged-window search rejects ordinary solid materials (family 0 with the solid flag), the player body
    // (0.4.4) and family 7 (0.5.63: the effect / glowing-panel family: the Neon smoke plume; the glowing panels are solid
    // G-buffer surfaces that already get the main reflection).
    #define GLASS_FALLBACK_OK(q, ok) { ok = q.CommittedStatus() == COMMITTED_TRIANGLE_HIT; if (ok) { if (q.CommittedInstanceContributionToHitGroupIndex() == 1u) ok = false; const uint fb_ = Lods.Load(q.CommittedInstanceID() * 80); const uint fm_ = (fb_ >> 13) & 0x7FFFu; if ((fb_ & 0x1Fu) == 0u && fm_ < MaterialCount && (Materials.Load(fm_ * 288 + 108) & 1u) != 0u) ok = false; if ((fb_ & 0x1Fu) == 7u) ok = false; } }
    // 0.5.99: the search also runs in front of a tagged hit (up to its distance). The Neon storefront pane is untagged;
    // every third frame the tagged ray found a tagged layer on the floor 18 m behind it, which skipped the search: the
    // pane 0.4 m in front lost its reflection that frame (crosshair ring: reflected, reflected, rejected, ...).
    RayDesc pf = pr;
    bool doFall = (covered || statPixel) && !(Flags & 512u);  // 0.4.10: Flags bit 9 = untagged-window fallback off
    if (tagged)
    {
        pf.TMax = gq.CommittedRayT() - 0.01f;
        doFall = doFall && pf.TMax > pf.TMin;
    }
    if (doFall)
    {
        bool useFall = !tagged;
        if (tagged)
        {
            RayQuery<RAY_FLAG_SKIP_PROCEDURAL_PRIMITIVES> fq;
            fq.TraceRayInline(Scene, RAY_FLAG_NONE, 0xABu, pf);
            GLASS_CAMERA_PROCEED(fq)
            GLASS_FALLBACK_OK(fq, useFall)
        }
        if (useFall)
        {
            gq.TraceRayInline(Scene, RAY_FLAG_NONE, 0xABu, pf);  // 0.2.64: everything except effects (mask 0x04)
            GLASS_CAMERA_PROCEED(gq)
            gcFall = min(gc_, 65535u);
            ringBits |= 512u;  // fallback used
            tagged = false;
            GLASS_FALLBACK_OK(gq, glassHit)  // 0.5.64: the "clearly in front" tests below apply to tagged hits too
        }
    }    // 0.5.64: a pane stands clearly off the surface behind it (0.3.8 / 0.3.10 tests, until now only for the untagged
    // search). In the Neon video (debug view), tagged see-through layers lying on solid surfaces (the overhead truss,
    // the far walkway floor) flicked to "reflected" from frame to frame: their RT copy sits a few centimetres off the
    // drawn surface, so with the jittered depth it landed in front of the margin in some frames and not in others. In
    // dense smoke every pixel counts as covered, so the score couldn't reject them.
    // 0.5.96: decided per object, not per pixel. Where the floor or an object (the Neon storefront: the cart, the floor at
    // the pane's foot) sits just behind a real pane, the per-pixel test sat right on its margin and flipped with the
    // jittered depth every frame: the pane's reflection flickered on and off in patches. Each sampled pixel now votes and
    // the object's standoff score (share of its pixels clearly off the surface behind) decides for all its pixels: a pane
    // standing in the open scores high; a layer lying on a surface scores low.
    float standValid = 1.0f;
    if (glassHit)
    {
        bool standoff = true;
        if (depth > 0.0f)
        {
            const float tHit = gq.CommittedRayT();
            if (opaque - tHit <= 0.15f + 0.03f * min(opaque, 1000.0f))
                standoff = false;
            else
            {
                uint2 gs;
                GDepth.GetDimensions(gs.x, gs.y);
                const uint2 g = min(uint2(uv * float2(gs)), gs - 1);
                const float3 nb = DecodeNormalWorld(GNormal[g].xy);
                if (abs(dot(dir * (tHit - opaque), nb)) < 0.2f)
                    standoff = false;
            }
        }
        const uint si = gq.CommittedInstanceID();
        if (si < GlassStatCap && !(Flags & 65536u))
        {
            if (rotPixel)
            {
                Out.InterlockedAdd(GlassStandBase + si * 8u, 1u);
                if (standoff)
                    Out.InterlockedAdd(GlassStandBase + si * 8u + 4u, 1u);
            }
            float ss = asfloat(Out.Load(GlassStandScoreBase + si * 4u));
            if (!(ss >= 0.0f && ss <= 1.0f)) ss = 0.0f;
            standValid = saturate((ss - 0.35f) / 0.2f);
        }
        else
            standValid = standoff ? 1.0f : 0.0f;  // untracked record, or the 0.5.95 per-pixel test (Flags bit 16)
        if (standValid <= 0.0f)
            glassHit = false;
    }
    const uint inst = glassHit ? gq.CommittedInstanceID() : 0xFFFFFFFFu;
    if (gq.CommittedStatus() == COMMITTED_TRIANGLE_HIT)
    {
        ringInst = gq.CommittedInstanceID();
        ringT = gq.CommittedRayT();
        ringBits |= tagged ? 32u : 0u;
        ringBits |= ((Lods.Load(ringInst * 80) & 0x1Fu) << 24);  // family
    }
    ringStand = standValid;
    if (glassHit) ringBits |= 64u;
    // 0.5.61: count the sample (unbiased: taken whether or not the pixel is covered).
    if (statPixel && glassHit && inst < GlassStatCap)
    {
        Out.InterlockedAdd(GlassStatsBase + inst * 8u, 1u);
        if (covered)
            Out.InterlockedAdd(GlassStatsBase + inst * 8u + 4u, 1u);
    }
    // 0.5.126: the camera ray above stops short of the visible surface, so a glass-tagged object the game draws as that
    // surface (a G-buffer panel with pane-like material flags) was never sampled. On statistics pixels not covered by OIT
    // glass, look for a glass-tagged object right at the visible surface: there, the game drew it solid (a sample that
    // isn't see-through). Real panes aren't in the depth buffer, so they aren't found here.
    if (statPixel && !glassHit && !covered && opaque > 0.2f && opaque < 1.0e4f)
    {
        RayDesc sr = pr;
        sr.TMin = max(opaque - (0.1f + opaque * 0.02f), 0.05f);
        sr.TMax = opaque + 0.1f + opaque * 0.02f;
        RayQuery<RAY_FLAG_SKIP_PROCEDURAL_PRIMITIVES> sq;
        sq.TraceRayInline(Scene, RAY_FLAG_NONE, 0x02u, sr);
        uint sc_ = 0;
        while (sq.Proceed())
        {
            if (sq.CandidateType() == CANDIDATE_NON_OPAQUE_TRIANGLE)
            {
                if (++sc_ > 64) sq.Abort();
                else if (sq.CandidateInstanceContributionToHitGroupIndex() != 1u) sq.CommitNonOpaqueTriangleHit();
            }
        }
        if (sq.CommittedStatus() == COMMITTED_TRIANGLE_HIT && sq.CommittedInstanceID() < GlassStatCap)
            Out.InterlockedAdd(GlassStatsBase + sq.CommittedInstanceID() * 8u, 1u);
    }
    const float score = glassHit ? GlassScore(inst) : 0.0f;
    // Full strength from a score of 0.9, none below 0.7 (0.5.63: was 0.85 / 0.5; smoke that covers itself scored up to
    // 0.6, a real pane scores ~1 and loses only a little at its edges).
    const float valid = (scoreGate ? saturate((score - 0.7f) / 0.2f) : 1.0f) * standValid;  // 0.5.96: x standoff
    if (centre)
    {
        Rad.Store(0, 0x504D4447u);
        Rad.Store(4, covered ? 1u : 0u);
        Rad.Store(8, glassHit ? inst : 0xFFFFFFFFu);
        Rad.Store(28, asuint(scoreGate ? score : -1.0f));
        if (glassHit)
        {
            // 0.2.62: F8 dump of what the glass pass found at the screen centre (read back by RecordGlassReflections):
            // 0 'GDMP', 4 covered, 8 instance, 12 tagged, 16 distance, 20 LOD dword 0 (material | type), 24 primitive,
            // 28 score (0.5.61, -1 = no score gate), 32..127 instance record (96 B), 128..415 standard material entry.
            const uint bucket = Lods.Load(inst * 80);
            Rad.Store(12, tagged ? 1u : 0u);
            Rad.Store(16, asuint(gq.CommittedRayT()));
            Rad.Store(20, bucket);
            Rad.Store(24, gq.CommittedPrimitiveIndex());
            for (uint b = 0; b < 96; b += 4) Rad.Store(32 + b, Instances.Load(inst * 96 + b));
            const uint mat = (bucket >> 13) & 0x7FFFu;
            if ((bucket & 0x1Fu) == 0 && mat < MaterialCount)
                for (uint m = 0; m < 288; m += 4) Rad.Store(128 + m, Materials.Load(mat * 288 + m));
        }
    }
    if (!glassHit || (gated && !covered) || valid <= 0.0f)
    {
        if (glassHit && covered && valid <= 0.0f)
            dbg = float3(1.0f, 0.45f, 0.0f);  // orange: the game draws no glass on this object, only smoke over it
        ringValid = valid;
        GLASS_DEBUG_OUT
        GLASS_RING(3u)
        return;
    }
    dbg = valid < 1.0f ? float3(0.0f, 1.0f, 0.0f) : tagged ? float3(1.0f, 1.0f, 0.0f) : float3(1.0f, 1.0f, 1.0f);
    const float tg = gq.CommittedRayT();
    const float3 n = GeometricNormal(inst, gq.CommittedPrimitiveIndex(), gq.CommittedObjectToWorld3x4(), dir);
    const float ndv = saturate(dot(n, -dir));
    const float fresnel = 0.04f + 0.96f * pow(1.0f - ndv, 5.0f);
    const float3 r = reflect(dir, n);

    RayDesc ray;
    ray.Origin = pr.Origin + dir * tg + n * (0.02f + tg * 0.001f);
    ray.Direction = r;
    ray.TMin = 0.0f;
    ray.TMax = MaxDistance;
    RayQuery<RAY_FLAG_SKIP_PROCEDURAL_PRIMITIVES> rq;
    rq.TraceRayInline(Scene, RAY_FLAG_NONE, kReflectMask, ray);  // 0.5.121
    PROCEED_ALPHA_NOPLAYER(rq)

    const float e = max(Exposure(), 1e-6f);
    const float3 ambient = Ambient.xxx * ProbeAmbient / e;  // no probe here: a flat ambient (scene units)
    float3 radiance;
    if (rq.CommittedStatus() == COMMITTED_TRIANGLE_HIT)
    {
        const float pix = PixelAngle();
        radiance = ShadeHit(ray.Origin, r, rq.CommittedRayT(), rq.CommittedInstanceID(), rq.CommittedPrimitiveIndex(),
            rq.CommittedTriangleBarycentrics(), rq.CommittedObjectToWorld3x4(), ambient, 1.0f / e, float2(tg * pix, pix));
        {
            const float3 lw = float3(0.3f, 0.59f, 0.11f);
            ringParts = float4(dot(g_shAlbedo, lw), dot(g_shEmission * e, lw), dot(g_shLamps * e, lw), dot(g_shOther * e, lw));
        }
        // 0.5.113: + the object's learned glow (video screens), from the main reflection pass's memory (Flags bit 20 = usable)
        if ((Flags & (1u << 20)) && rq.CommittedInstanceID() < kShadeCacheCap)
        {
            // 0.5.190: + the object's learned brightness correction (main pass, 0.5.75), as the main reflections apply it.
            // Cydonia glass railing: off-screen floor hits shaded ~10x brighter than the screen (lamps 4.3 HDR, unshadowed)
            // made a bright "square" in the glass whose edge (the screen border, reflected) moved with the camera.
            const float4 corr = asfloat(Rad.Load4(ShadeCacheAddr(rq.CommittedInstanceID())));
            if (corr.w > 0.5f && all(isfinite(corr)))
                radiance *= clamp(corr.rgb, 1.0f / 64.0f, 8.0f);
            const float3 glow = GlowOf(ReflGlowAddr(rq.CommittedInstanceID()), rq.CommittedInstanceID());
            radiance += glow;
            ringGlow = dot(glow * e, float3(0.3f, 0.59f, 0.11f));
        }
        else
            ringGlow = (Flags & (1u << 20)) ? -2.0f : -1.0f;  // -1 = glow memory not usable in this pass
        ringHit = rq.CommittedInstanceID();
        ringHitLod = Lods.Load(rq.CommittedInstanceID() * 80u);
    }
    else
    {
        // 0.5.70: a softer, less blue miss colour (the old sky blue tinted every window in interiors such as Neon).
        radiance = float3(0.55f, 0.6f, 0.7f) * Ambient * 1.6f * saturate(r.z * 0.5f + 0.5f) / e;
    }
    // 0.5.70: a hit that was visible last frame takes its real lit colour from last frame's image (the GI capture), as the
    // main reflections do since 0.4.4: people, signs and lit walls keep the game's own detail and colour instead of our
    // flat hit shading. Pixels behind smoke, glass and metal are marked unusable in that image and stay ray traced.
    if ((Flags & 2048u) && rq.CommittedStatus() == COMMITTED_TRIANGLE_HIT)
    {
        ringLookup = 1u;  // 0.5.115: 1 off screen last frame
        const float3 prel = ray.Origin + r * rq.CommittedRayT() - asfloat(Out.Load3(GlassCamBase));
        const float4 clip = prel.x * asfloat(Out.Load4(GlassCamBase + 80)) + prel.y * asfloat(Out.Load4(GlassCamBase + 96)) +
                            prel.z * asfloat(Out.Load4(GlassCamBase + 112)) + asfloat(Out.Load4(GlassCamBase + 128));
        if (clip.w > 1e-4f)
        {
            const float2 uvp = float2(clip.x / clip.w * 0.5f + 0.5f, 0.5f - clip.y / clip.w * 0.5f);
            if (all(uvp >= 0.0f) && all(uvp < 1.0f))
            {
                const uint2 pp = min(uint2(uvp * float2(Size)), Size - 1);
                const uint2 d = PrevFrame.Load2((pp.y * Size.x + pp.x) * 8);
                const float expect = length(prel);
                ringLookup = PrevDistance(d.y) < 0.0f ? 2u : 3u;  // 2 under smoke/glass/metal, 3 distance mismatch
                if (abs(PrevDistance(d.y) - expect) < 0.03f * expect + 0.1f)
                {
                    ringLookup = 4u;  // used
                    radiance = UnpackR11G11B10(d.x) / e;
                    ringBits |= 256u;  // 0.5.98: colour from last frame's image
                }
            }
        }
    }
    // 0.5.143: was 64x the exposure's white. Spaceport roof pane, camera still: on 1 frame in 10 the reflection ray grazed
    // a light panel (instance 28174, emission ~43 HDR lum against ~0.35 for what it normally hits), so the glass flashed.
    // 4x, as GI (0.4.6): lamps still read bright in windows, but a stray hit can't light up the whole pane.
    radiance = min(radiance, 4.0f / e);
    ringValid = valid;
    ringLum = dot(radiance * e, float3(0.3f, 0.59f, 0.11f));
    if (rq.CommittedStatus() == COMMITTED_TRIANGLE_HIT) ringBits |= 128u;
    if (debugView)
    {
        GLASS_DEBUG_OUT
        GLASS_RING(4u)
        return;
    }
    // 0.5.61: no per-pixel coverage fade any more (it followed the smoke density); the object's score sets the strength.
    // 0.5.70: written to the reflection layer; GlassComposite blurs it and adds it to the scene.
    Out.Store2(reflAddr, uint2(PackR11G11B10(radiance * e * fresnel * GlassStrength * valid), asuint(max(tg, 1e-3f))));
    GLASS_RING(5u)
}

// 0.5.70: blurs the glass reflection layer and adds it to the scene. BlurPx = radius in pixels (0 = sharp). Only glass
// pixels at a similar distance are mixed, so the blur never crosses a pane's edge or mixes two panes.
[numthreads(8, 8, 1)]
void GlassComposite(uint3 tid : SV_DispatchThreadID)
{
    const uint2 p = tid.xy;
    if (p.x >= Size.x || p.y >= Size.y)
        return;
    const uint2 c = Out.Load2(GlassReflBase + (p.y * Size.x + p.x) * 8u);
    const float tc = asfloat(c.y);
    if (!(tc > 0.0f))
        return;
    float3 sum = UnpackR11G11B10(c.x);
    float wsum = 1.0f;
    if (BlurPx >= 0.5f)
    {
        const float step = BlurPx / 3.0f;
        const float tol = 0.03f * tc + 0.05f;
        [loop] for (int dy = -3; dy <= 3; ++dy)
        {
            [loop] for (int dx = -3; dx <= 3; ++dx)
            {
                if (dx == 0 && dy == 0)
                    continue;
                const int2 q = clamp(int2(p) + int2(round(float2(dx, dy) * step)), int2(0, 0), int2(Size) - 1);
                const uint2 n = Out.Load2(GlassReflBase + (uint(q.y) * Size.x + uint(q.x)) * 8u);
                const float tn = asfloat(n.y);
                if (!(tn > 0.0f))
                    continue;
                const float w = exp(-float(dx * dx + dy * dy) / 4.5f) * saturate(1.0f - abs(tn - tc) / tol);
                sum += UnpackR11G11B10(n.x) * w;
                wsum += w;
            }
        }
    }
    const uint addr = p.y * PitchBytes + p.x * 4;
    Out.Store(addr, PackR11G11B10(UnpackR11G11B10(Out.Load(addr)) + sum / wsum * RtFade()));  // 0.5.104: x fade-in
}

// 0.5.61: per-object score update, one thread per instance record, after Glass. Rises slowly toward this frame's
// covered share (about 0.5 s to validate a new pane) and drops fast (smoke can't keep a phantom validated for long).
[numthreads(64, 1, 1)]
void GlassScoreUpdate(uint3 tid : SV_DispatchThreadID)
{
    const uint i = tid.x;
    if (i >= GlassStatCap)
        return;
    // 0.5.96: standoff score (see Glass): about 0.5 s to accept, 0.25 s to drop; always updated (Flags bit 10 only
    // skips the coverage score below).
    const uint2 st = Out.Load2(GlassStandBase + i * 8u);
    if (st.x >= 2u)
    {
        const uint ssa = GlassStandScoreBase + i * 4u;
        float ss = asfloat(Out.Load(ssa));
        if (!(ss >= 0.0f && ss <= 1.0f)) ss = 0.0f;
        const float sr = float(min(st.y, st.x)) / float(st.x);
        ss += (sr - ss) * (sr > ss ? 0.06f : 0.12f) * min(float(st.x) / 16.0f, 1.0f);
        Out.Store(ssa, asuint(saturate(ss)));
        Out.Store2(GlassStandBase + i * 8u, uint2(0u, 0u));
    }
    if (Flags & 1024u)
        return;  // coverage score gate off
    const uint2 c = Out.Load2(GlassStatsBase + i * 8u);
    if (c.x < 2u)
        return;  // too few samples: keep counting into next frame
    const float ratio = float(min(c.y, c.x)) / float(c.x);
    const uint sa = GlassStatsBase + GlassStatCap * 8u + i * 4u;
    float s = asfloat(Out.Load(sa));
    if (!(s >= 0.0f && s <= 1.0f)) s = 0.0f;
    const float w = min(float(c.x) / 16.0f, 1.0f);
    s += (ratio - s) * (ratio > s ? 0.04f : 0.25f) * w;
    Out.Store(sa, asuint(saturate(s)));
    Out.Store2(GlassStatsBase + i * 8u, uint2(0u, 0u));
    // 0.5.126: "drawn solid" bit per record (Rad is rebound to the bit array for this dispatch). A glass-tagged object the
    // game draws as an ordinary solid surface (never see-through where the glass ray finds it) gets the bit; the TLAS
    // build then gives it the solid mask too, so reflection rays stop passing through it. Set only when both the score and
    // this frame's samples say solid (a new pane starts at score 0 but samples near 1), cleared once either says see-through.
    // 0.5.225: cleared only by the score (was: either), so one frame of see-through samples no longer flips it (~0.2 s now);
    // and a second bit per material (family << 15 | material index, after the record bits): set with a record's bit,
    // cleared when a record of that material scores see-through. The TLAS build gives a new copy of a material known to be
    // drawn solid the solid mask from its first frame. The 0.5.224 soak run: 1,245 glass -> drawn-solid switches near the
    // camera (materials 672, 141, 261, 105), each a copy walked up to that started as glass (lamp light, reflections and
    // GI through it) and turned solid a moment later: lamp, GI and reflection pops.
    if ((Flags & 2u) && c.x >= 4u)
    {
        const uint word = (i >> 5) * 4u, bit = 1u << (i & 31u);
        const uint bucket = Lods.Load(i * 80);
        const uint mkey = ((bucket & 0x1Fu) << 15) | ((bucket >> 13) & 0x7FFFu);
        const uint mword = GlassStatCap / 8u + (mkey >> 5) * 4u, mbit = 1u << (mkey & 31u);
        // 0.5.227: + a "known see-through" bit per record (after the material bits). The material bit applies only to copies
        // not scored yet: a see-through copy of a material that also has solid copies (materials 76, 1545) followed the
        // material bit, which its own score kept clearing and the solid copies kept setting: ~2,400 flips each way per run.
        const uint gword = GlassStatCap / 8u + 131072u + word;
        if (s < 0.15f && ratio < 0.15f)
        {
            Rad.InterlockedOr(word, bit);
            Rad.InterlockedOr(mword, mbit);
            Rad.InterlockedAnd(gword, ~bit);
        }
        else if (s > 0.5f)
        {
            Rad.InterlockedAnd(word, ~bit);
            Rad.InterlockedAnd(mword, ~mbit);
            Rad.InterlockedOr(gword, bit);
        }
    }
}

// ---------------------------------------------------------------- 0.3.0: RT diffuse GI
// Replaces the game's indirect diffuse (GatherIndirect SV_Target0 = diffuse colour / pi x irradiance x exposure, with
// diffuse colour = albedo x (1 - metalness)) by ray-traced one-bounce light: one cosine-weighted ray per trace cell, hits
// shaded like reflection hits (sun with shadow, the game's local lights, plus a share of the game's own ambient as a
// multi-bounce stand-in), escaped rays see the game's ambient. Three passes over the same root signature:
//   GiTrace (trace grid) -> GiTemporal (trace grid, reprojected history) -> GiResolve (full res, edge-aware filter).
// Out = GI output footprint, GameSpec = copy of the game's indirect diffuse, Rad = GI scratch buffer.
// Constants the GI passes reuse (unused by them otherwise):
#define GiStrength    GlassStrength     // output scale (1 = physical)
#define GiBounce      GlassMinCoverage  // share of the game's ambient that lights ray hits (multi-bounce stand-in)
#define GiTraceOffset GlassDepthIndex   // byte offsets in Rad: this frame's ray results,
#define GiHistRead    GlassMomentIndex  //   last frame's history,
#define GiHistWrite   SmoothTypes       //   this frame's history,
#define GiPrevOffset  Mode              //   last frame's camera (PerScene rows 0..8)
#define GiRayLength   FadeStart
#define GiMaxHistory  FadeEnd
#define GiRadius      BlurPx            // spatial filter radius, trace cells
#define GiScreenLight GlassRoughScale   // 0.3.3: scale of light taken from last frame's image (1 = physical; >1 can run away)
#define GiGlowBoost MinWeight           // 0.5.144: extra scale for self-lit surfaces at GI hits (screens, signs; 1 = physical)
uint GiGlowAddr(uint inst) { return GiPrevOffset + 512u + GlowSlot(inst) * 16u; }  // 0.5.109: glow memory after the camera rows
// Flags: bit 6 (64) = history usable, bit 7 (128) = debug: show the GI light alone (grey surfaces),
//        bit 8 (256) = PrevFrame (last frame's lit image) usable.

struct GiPix
{
    bool   valid;
    float3 posRel, n, diffuse;
    float  viewDist;
    float  ao;  // 0.5.135: the material's baked ambient occlusion (G-buffer t2.x)
};

GiPix LoadGiPixel(uint2 p)
{
    GiPix s = (GiPix)0;
    uint2 gs;
    GDepth.GetDimensions(gs.x, gs.y);
    const float2 uv = (float2(p) + 0.5f) / float2(Size);
    const uint2 g = min(uint2(uv * float2(gs)), gs - 1);
    const float depth = GDepth[g];
    if (depth <= 0.0f)
        return s;
    s.n = DecodeNormalWorld(GNormal[g].xy);
    float giRough_, giMetal_;
    GameRoughMetal(g, giRough_, giMetal_);  // 0.5.108: skin/hair are not metal
    s.diffuse = GAlbedo[g].rgb * (1.0f - giMetal_);
    s.ao = saturate(GMat[g].x);  // 0.5.135
    const float2 ndc = float2(uv.x * 2.0f - 1.0f, 1.0f - uv.y * 2.0f);
    const float4 h = ndc.x * PerSceneRows[13] + ndc.y * PerSceneRows[14] + depth * PerSceneRows[15] + PerSceneRows[16];
    s.posRel = h.xyz / h.w;
    s.viewDist = length(s.posRel);
    s.valid = s.viewDist > 0.0f;
    // 0.5.47: a normal clearly facing away from the camera (two-sided thin surfaces such as the lobby chair backs) sent
    // the GI rays out of the back, into the chair frame: dark frame-shaped patterns on the chairs. Face it to the camera.
    if (s.valid && dot(s.n, s.posRel) > 0.25f * s.viewDist)
        s.n = -s.n;
    return s;
}

uint GiHash(uint x)
{
    x ^= x >> 16; x *= 0x7feb352du; x ^= x >> 15; x *= 0x846ca68bu; x ^= x >> 16;
    return x;
}

// The game's own ambient at a pixel, as radiance (scene units): its indirect diffuse / (diffuse colour x exposure).
float3 GiGameRadiance(uint addr, float3 diffuse, float e)
{
    return UnpackR11G11B10(GameSpec.Load(addr)) / (max(diffuse, 0.04f.xxx) * e);
}

uint4 GiPackCell(float3 L, float count, float viewDist, float3 n)
{
    return uint4(f32tof16(L.r) | (f32tof16(L.g) << 16), f32tof16(L.b) | (f32tof16(count) << 16), asuint(viewDist), PackNormal(n));
}

void GiUnpackCell(uint4 d, out float3 L, out float count, out float viewDist, out float3 n)
{
    L = float3(f16tof32(d.x & 0xFFFFu), f16tof32(d.x >> 16), f16tof32(d.y & 0xFFFFu));
    count = f16tof32(d.y >> 16);
    viewDist = asfloat(d.z);
    n = UnpackNormal(d.w);
}

uint2 GiCellPixel(uint2 q)
{
    const uint2 jitter = TraceJitter(Frame);  // 0.5.92
    return min(q * TraceScale + jitter, Size - 1);
}

// 0.4.7: world position of last frame's sample in trace cell pq: last frame's camera (rows 0 and 13..16 stored at
// `prev`), the pixel last frame's jitter picked in that cell, and the view distance stored with it.
float3 PrevSampleWorld(uint prev, uint2 pq, float dist)
{
    const uint2 jitter = TraceJitter(Frame - 1u);  // 0.5.92
    const uint2 pp = min(pq * TraceScale + jitter, Size - 1);
    const float2 uv = (float2(pp) + 0.5f) / float2(Size);
    const float2 ndc = float2(uv.x * 2.0f - 1.0f, 1.0f - uv.y * 2.0f);
    const float4 h = ndc.x * asfloat(Rad.Load4(prev + 208)) + ndc.y * asfloat(Rad.Load4(prev + 224)) +
                     asfloat(Rad.Load4(prev + 240)) + asfloat(Rad.Load4(prev + 256));  // depth 1 = near plane
    return asfloat(Rad.Load3(prev)) + normalize(h.xyz / h.w) * dist;
}

// 0.4.7: is last frame's sample on this surface? Same plane (distance along the normal), not the same distance from the
// camera: on walls and ceilings seen at a slant, neighbouring pixels differ by more than 5% in camera distance, so the
// old test kept throwing their history away while moving (raw noise, blurred wide: the "waving").
bool SameSurface(float3 prevWorld, float3 world, float3 n, float dist)
{
    const float3 d = prevWorld - world;
    return abs(dot(d, n)) < 0.03f + 0.01f * dist && dot(d, d) < (0.3f + 0.05f * dist) * (0.3f + 0.05f * dist);
}

[numthreads(8, 8, 1)]
void GiTrace(uint3 tid : SV_DispatchThreadID)
{
    const uint2 q = tid.xy;
    const uint2 ts = TraceSize();
    if (q.x >= ts.x || q.y >= ts.y)
        return;
    const uint cell = GiTraceOffset + (q.y * ts.x + q.x) * 16;
    const uint2 p = GiCellPixel(q);
    const GiPix s = LoadGiPixel(p);
    if (!s.valid)
    {
        Rad.Store4(cell, uint4(0, 0, asuint(-1.0f), 0));
        return;
    }
    const float e = max(Exposure(), 1e-6f);
    const float3 gameL = GiGameRadiance(p.y * PitchBytes + p.x * 4, s.diffuse, e);

    // 0.5.15: characters keep the game's own indirect light. Faces and hair animate every frame, so our GI history never
    // builds up there and the raw ray noise showed as a dot grid on faces (gone with GI off in the tester's check). One
    // camera ray: if the surface this pixel shows is a character (hit group 2), store the game's value instead of tracing.
    uint selfInst = 0xFFFFFFFFu;  // 0.5.48: the object this pixel shows, as found by the camera ray
    {
        RayDesc cr;
        cr.Origin = PerSceneRows[0].xyz;
        cr.Direction = s.posRel / max(length(s.posRel), 1e-4f);
        // 0.5.19: start just in front of the surface. From the camera, the ray first hit the player's own first-person body
        // copy (hit group 1, around the camera) at some angles, so the NPC behind it wasn't recognised: blotchy faces
        // "depending on where they stood".
        cr.TMin = max(0.05f, s.viewDist - 0.5f);
        cr.TMax = s.viewDist + 0.3f;
        RayQuery<RAY_FLAG_FORCE_OPAQUE | RAY_FLAG_SKIP_PROCEDURAL_PRIMITIVES> cq;
        cq.TraceRayInline(Scene, RAY_FLAG_NONE, kSolidMask, cr);
        cq.Proceed();
        if (cq.CommittedStatus() == COMMITTED_TRIANGLE_HIT)
            selfInst = cq.CommittedInstanceID();
        bool character = cq.CommittedStatus() == COMMITTED_TRIANGLE_HIT && cq.CommittedInstanceContributionToHitGroupIndex() == 2u &&
                         cq.CommittedRayT() > s.viewDist - 0.3f;
        if (!character)
        {
            // 0.5.21: and a short ray back into the surface along its normal. On the side of a face turning away from the
            // camera, the camera ray grazes the face and slipped past our (morph-less) copy to the background: dots on
            // the shadowed side of faces. The normal ray hits the copy whatever the view angle.
            RayDesc nr;
            nr.Origin = PerSceneRows[0].xyz + s.posRel + s.n * 0.12f;
            nr.Direction = -s.n;
            nr.TMin = 0.0f;
            nr.TMax = 0.3f;
            RayQuery<RAY_FLAG_FORCE_OPAQUE | RAY_FLAG_SKIP_PROCEDURAL_PRIMITIVES> nq;
            nq.TraceRayInline(Scene, RAY_FLAG_NONE, kSolidMask, nr);
            nq.Proceed();
            character = nq.CommittedStatus() == COMMITTED_TRIANGLE_HIT && nq.CommittedInstanceContributionToHitGroupIndex() == 2u;
        }
        if (character)
        {
            Rad.Store4(cell, GiPackCell(gameL / max(GiStrength, 1e-3f), 1.0f, s.viewDist, s.n));  // resolve scales by GiStrength
            return;
        }
    }

    // Cosine-weighted direction around the normal.
    // 0.4.8: Scale = rays per cell (Ultra: 2). Each extra ray walks the same sequence from a shifted start.
    const uint nRays = clamp(uint(Scale + 0.5f), 1u, 8u);
    float3 Lsum = 0.0f;
    [loop] for (uint ri = 0; ri < nRays; ++ri)
    {
        // 0.3.4: low-discrepancy over time (each pixel walks a golden-ratio sequence from its own offset): the 16-32 frames
        // the temporal pass blends cover the hemisphere evenly instead of clumping, so the result settles with less noise.
        const float2 u = frac(float2(Ign(float2(p)), Ign(float2(p.yx) + 37.0f)) + (float(Frame & 1023u) * float(nRays) + float(ri)) * float2(0.6180340f, 0.7548777f));
        const float3 up = abs(s.n.z) < 0.999f ? float3(0, 0, 1) : float3(1, 0, 0);
        const float3 tx = normalize(cross(up, s.n));
        const float3 ty = cross(s.n, tx);
        const float r = sqrt(u.x), phi = 2.0f * kPi * u.y;
        const float3 dir = normalize(tx * (r * cos(phi)) + ty * (r * sin(phi)) + s.n * sqrt(max(1.0f - u.x, 0.0f)));

        RayDesc ray;
        ray.Origin = PerSceneRows[0].xyz + s.posRel + s.n * (0.05f + s.viewDist * 0.002f);
        ray.Direction = dir;
        ray.TMin = 0.0f;
        ray.TMax = GiRayLength;
        RayQuery<RAY_FLAG_SKIP_PROCEDURAL_PRIMITIVES> rq;
        // 0.5.46: skip self-hits, as reflections (0.5.33) and lamp shadows (0.5.45) do. Past the game's level-of-detail
        // switch the drawn surface is a simpler mesh than our RT copy, the ray started inside our copy and hit its inner
        // face, so surfaces went dark beyond a ring around the camera (stepped shadows on the lobby ceiling).
        // 0.5.48: and any hit on the pixel's own object within that gap, front face too. Probe on a lobby chair at 5.3 m:
        // our RT chair sat 7 cm in front of the chair the game draws at that distance, so all 15 GI rays hit the chair's own
        // front face 1-6 cm out: dark spots on the chair backs that grew with distance.
        const float selfGap = 0.1f + s.viewDist * 0.02f;
        [loop] for (uint tries = 0; tries < 4; ++tries)
        {
            rq.TraceRayInline(Scene, RAY_FLAG_NONE, kReflectMask, ray);  // 0.5.121
            PROCEED_ALPHA_NOPLAYER(rq)
            if (tries < 3 && rq.CommittedStatus() == COMMITTED_TRIANGLE_HIT &&
                ((rq.CommittedRayT() < selfGap && (!rq.CommittedTriangleFrontFace() || rq.CommittedInstanceID() == selfInst)) ||
                 (!rq.CommittedTriangleFrontFace() && GiPassesBackFace(rq.CommittedInstanceID(), rq.CommittedInstanceContributionToHitGroupIndex())) ||  // 0.5.137
                 // 0.5.188: a coarse stand-in (hit group 3) within 1.5 m is the stand-in's offset, not a real occluder (Cydonia:
                 // 8 of 15 GI rays hit one 0.08-0.33 m above a floor).
                 (rq.CommittedInstanceContributionToHitGroupIndex() == 3u && rq.CommittedRayT() < 1.5f)))
            {
                ray.TMin = rq.CommittedRayT() + 0.01f;
                continue;
            }
            break;
        }
        float3 L;
        if (rq.CommittedStatus() == COMMITTED_TRIANGLE_HIT)
        {
            const float3 hitPos = ray.Origin + dir * rq.CommittedRayT();
            bool onScreen = false;
            if ((Flags & 320u) == 320u)  // last frame's image and camera both usable
            {
                // 0.3.3: was the hit visible last frame? Project it with last frame's camera and compare distances.
                const float3 prevCam = asfloat(Rad.Load3(GiPrevOffset));
                const float3 pr = hitPos - prevCam;
                const float4 r5 = asfloat(Rad.Load4(GiPrevOffset + 5 * 16)), r6 = asfloat(Rad.Load4(GiPrevOffset + 6 * 16));
                const float4 r7 = asfloat(Rad.Load4(GiPrevOffset + 7 * 16)), r8 = asfloat(Rad.Load4(GiPrevOffset + 8 * 16));
                const float4 clip = pr.x * r5 + pr.y * r6 + pr.z * r7 + r8;
                if (clip.w > 1e-4f)
                {
                    const float2 uvp = float2(clip.x / clip.w * 0.5f + 0.5f, 0.5f - clip.y / clip.w * 0.5f);
                    if (all(uvp >= 0.0f) && all(uvp < 1.0f))
                    {
                        const uint2 pp = min(uint2(uvp * float2(Size)), Size - 1);
                        const uint2 d = PrevFrame.Load2((pp.y * Size.x + pp.x) * 8);
                        const float expect = length(pr);
                        // 0.5.186: wider for coarse stand-ins (ground tiles, giant blocks), as for reflections.
                        const bool standIn = rq.CommittedInstanceContributionToHitGroupIndex() == 3u;
                        if (abs(asfloat(d.y) - expect) < (standIn ? 0.1f * expect + 2.0f : 0.03f * expect + 0.1f))
                        {
                            L = UnpackR11G11B10(d.x) / (e * max(GiStrength, 1e-3f)) * GiScreenLight;
                            onScreen = true;
                            // 0.5.144: screens and lit signs spill more of their colour (tester: "screens should give off
                            // stronger color"). Only the light the surface makes itself is boosted: its material emission,
                            // or the glow learned for video screens. Lit walls stay physical, so light can't feed on itself.
                            // Checked only for bright hits (over half the exposure's white), where a screen can be.
                            if (GiGlowBoost > 1.0f && dot(L * e, float3(0.3f, 0.59f, 0.11f)) > 0.5f)
                            {
                                const uint gInst = rq.CommittedInstanceID();
                                ShadeHit(ray.Origin, dir, rq.CommittedRayT(), gInst, rq.CommittedPrimitiveIndex(),
                                    rq.CommittedTriangleBarycentrics(), rq.CommittedObjectToWorld3x4(), gameL * GiBounce, 1.0f / e, float2(0.0f, 0.02f));
                                float3 self = g_shEmission;
                                // 0.5.145: learned glow only for the video-screen family (7). Any object brighter on screen than
                                // our shading (a tree under spotlights we don't fully match) learns a "glow" too, and doubling
                                // that made a tree in Jemison glow at night.
                                if (gInst < kShadeCacheCap && GlowByPlace(gInst))
                                    self += GlowOf(GiGlowAddr(gInst), gInst);
                                L += min(self, L) * (GiGlowBoost - 1.0f);
                            }
                            // 0.5.109: learn the hit object's glow on 1 cell in 16 per frame (rotating), not under smoke.
                            const uint inst = rq.CommittedInstanceID();
                            if (inst < kShadeCacheCap && asfloat(d.y) > 0.0f && LearnThisFrame(q))
                            {
                                const float3 ours = ShadeHit(ray.Origin, dir, rq.CommittedRayT(), inst, rq.CommittedPrimitiveIndex(),
                                    rq.CommittedTriangleBarycentrics(), rq.CommittedObjectToWorld3x4(), gameL * GiBounce, 1.0f / e, float2(0.0f, 0.02f));
                                LearnGlow(GiGlowAddr(inst), inst, UnpackR11G11B10(d.x) / e, ours, 0.02f / e);
                            }
                        }
                        else if (asfloat(d.y) < -5.0f && abs(-asfloat(d.y) - 10.0f - expect) < 0.03f * expect + 0.1f)
                        {
                            // 0.5.118: family 7 screens: covered pixels teach the glow (see TraceGlossy)
                            const uint inst = rq.CommittedInstanceID();
                            if (inst < kShadeCacheCap && GlowByPlace(inst) && LearnThisFrame(q))
                            {
                                const float3 ours = ShadeHit(ray.Origin, dir, rq.CommittedRayT(), inst, rq.CommittedPrimitiveIndex(),
                                    rq.CommittedTriangleBarycentrics(), rq.CommittedObjectToWorld3x4(), gameL * GiBounce, 1.0f / e, float2(0.0f, 0.02f));
                                LearnGlow(GiGlowAddr(inst), inst, UnpackR11G11B10(d.x) / e, ours, 0.02f / e);
                            }
                        }
                    }
                }
            }
            if (!onScreen)
            {
                L = ShadeHit(ray.Origin, dir, rq.CommittedRayT(), rq.CommittedInstanceID(), rq.CommittedPrimitiveIndex(),
                    rq.CommittedTriangleBarycentrics(), rq.CommittedObjectToWorld3x4(), gameL * GiBounce, 1.0f / e, float2(0.0f, 0.02f));
                float3 self = g_shEmission;  // 0.5.144
                if (rq.CommittedInstanceID() < kShadeCacheCap)  // 0.5.109: the object's learned glow (video screens)
                {
                    const float3 glow = GlowOf(GiGlowAddr(rq.CommittedInstanceID()), rq.CommittedInstanceID());
                    L += glow * GiScreenLight;
                    if (GlowByPlace(rq.CommittedInstanceID()))  // 0.5.145: boost video screens' learned glow only
                        self += glow;
                }
                if (GiGlowBoost > 1.0f)
                    L += self * (GiGlowBoost - 1.0f);
            }
        }
        else
        {
            L = gameL;  // escaped: the game's ambient (sky / probe light)
        }
        // 0.4.6: was 32x the exposure's white. A GI ray that hits a small bright lamp panel brings back a huge value and its
        // neighbour misses it: after blurring and blending, the spikes became slowly moving blobs ("waving" walls). 4x keeps
        // lamps lighting the room evenly instead of in rare spikes.
        L = min(max(L, 0.0f), 4.0f / e);
        Lsum += L;
    }
    const float3 Lavg = Lsum / float(nRays);
    Rad.Store4(cell, GiPackCell(Lavg, 1.0f, s.viewDist, s.n));
}

[numthreads(8, 8, 1)]
void GiTemporal(uint3 tid : SV_DispatchThreadID)
{
    const uint2 q = tid.xy;
    const uint2 ts = TraceSize();
    if (q.x >= ts.x || q.y >= ts.y)
        return;
    const uint idx = (q.y * ts.x + q.x) * 16;
    float3 L, n;
    float count, dist;
    GiUnpackCell(Rad.Load4(GiTraceOffset + idx), L, count, dist, n);
    if (dist < 0.0f)
    {
        Rad.Store4(GiHistWrite + idx, uint4(0, 0, asuint(-1.0f), 0));
        return;
    }
    count = 1.0f;
    if (Flags & 64u)
    {
        // Reproject this cell's surface into last frame's view (rows 0 = camera, 5..8 = camera-relative view-projection).
        const GiPix s = LoadGiPixel(GiCellPixel(q));
        const float3 world = PerSceneRows[0].xyz + s.posRel;
        const float3 prevCam = asfloat(Rad.Load3(GiPrevOffset));
        const float3 pr = world - prevCam;
        const float4 r5 = asfloat(Rad.Load4(GiPrevOffset + 5 * 16)), r6 = asfloat(Rad.Load4(GiPrevOffset + 6 * 16));
        const float4 r7 = asfloat(Rad.Load4(GiPrevOffset + 7 * 16)), r8 = asfloat(Rad.Load4(GiPrevOffset + 8 * 16));
        const float4 clip = pr.x * r5 + pr.y * r6 + pr.z * r7 + r8;
        if (s.valid && clip.w > 1e-4f)
        {
            const float2 uvp = float2(clip.x / clip.w * 0.5f + 0.5f, 0.5f - clip.y / clip.w * 0.5f);
            if (all(uvp >= 0.0f) && all(uvp < 1.0f))
            {
                const uint2 pq = min(uint2(uvp * float2(Size) / float(TraceScale)), ts - 1);
                float3 hL, hn;
                float hc, hd;
                GiUnpackCell(Rad.Load4(GiHistRead + (pq.y * ts.x + pq.x) * 16), hL, hc, hd, hn);
                if (hd > 0.0f && SameSurface(PrevSampleWorld(GiPrevOffset, pq, hd), world, n, dist) && dot(hn, n) > 0.8f &&
                    all(isfinite(hL)))
                {
                    // 0.3.4: clamp the history to what this frame's neighbourhood allows (mean +- 3 sigma of the 3x3 ray
                    // results): stops lights that moved or switched off from lingering, without making it noisier.
                    float3 m1 = 0.0f, m2 = 0.0f;
                    float nn = 0.0f;
                    [unroll] for (int y = -1; y <= 1; ++y)
                    [unroll] for (int x = -1; x <= 1; ++x)
                    {
                        const int2 qq = clamp(int2(q) + int2(x, y), int2(0, 0), int2(ts) - 1);
                        float3 cL, cn;
                        float cc, cd;
                        GiUnpackCell(Rad.Load4(GiTraceOffset + (uint(qq.y) * ts.x + uint(qq.x)) * 16), cL, cc, cd, cn);
                        if (cd > 0.0f && abs(cd - dist) < 0.1f * dist + 0.2f)
                        {
                            m1 += cL;
                            m2 += cL * cL;
                            nn += 1.0f;
                        }
                    }
                    if (nn > 0.0f)
                    {
                        const float3 mean = m1 / nn, sigma = sqrt(max(m2 / nn - mean * mean, 0.0f));
                        hL = clamp(hL, mean - 3.0f * sigma, mean + 3.0f * sigma);
                    }
                    count = min(hc + 1.0f, max(GiMaxHistory, 1.0f));
                    L = lerp(hL, L, 1.0f / count);
                }
            }
        }
    }
    Rad.Store4(GiHistWrite + idx, GiPackCell(L, count, dist, n));
}

[numthreads(8, 8, 1)]
void GiResolve(uint3 tid : SV_DispatchThreadID)
{
    const uint2 p = tid.xy;
    if (p.x >= Size.x || p.y >= Size.y)
        return;
    const uint addr = p.y * PitchBytes + p.x * 4;
    const GiPix s = LoadGiPixel(p);
    if (!s.valid)
    {
        Out.Store(addr, GameSpec.Load(addr));  // sky: the game's value
        return;
    }
    const float e = max(Exposure(), 1e-6f);
    const uint2 ts = TraceSize();
    const float2 c = (float2(p) + 0.5f) / float(TraceScale) - 0.5f;
    float3 sum = 0.0f;
    float wsum = 0.0f;
    const float rot = Ign(float2(p)) * 2.0f * kPi;
    const int taps = 16;
    // 0.3.4: little history here (just revealed or fast motion) -> blur wider to hide the raw noise.
    float centreCount;
    {
        float3 cL, cn;
        float cd;
        const int2 cq = clamp(int2(round(c)), int2(0, 0), int2(ts) - 1);
        GiUnpackCell(Rad.Load4(GiHistWrite + (uint(cq.y) * ts.x + uint(cq.x)) * 16), cL, centreCount, cd, cn);
    }
    const float radius = GiRadius * lerp(2.5f, 1.0f, saturate((centreCount - 1.0f) / 7.0f));
    [loop] for (int i = 0; i < taps + 4; ++i)
    {
        int2 q;
        if (i < 4)
        {
            q = int2(floor(c)) + int2(i & 1, i >> 1);  // the 2x2 cells around the pixel
        }
        else
        {
            const float rr = radius * sqrt((float(i - 4) + 0.5f) / float(taps));
            const float th = float(i) * 2.39996323f + rot;
            q = int2(round(c + rr * float2(cos(th), sin(th))));
        }
        q = clamp(q, int2(0, 0), int2(ts) - 1);
        float3 L, n;
        float count, dist;
        GiUnpackCell(Rad.Load4(GiHistWrite + (uint(q.y) * ts.x + uint(q.x)) * 16), L, count, dist, n);
        if (dist <= 0.0f || !all(isfinite(L)))
            continue;
        const float wd = saturate(1.0f - abs(dist - s.viewDist) / (0.05f * s.viewDist + 0.05f));
        const float wn = pow(saturate(dot(n, s.n)), 8.0f);
        const float w = wd * wn * (i < 4 ? 2.0f : 1.0f) * min(count, 8.0f);
        sum += L * w;
        wsum += w;
    }
    const float3 gameL = GiGameRadiance(addr, s.diffuse, e);
    // 0.5.135: our GI light x the material's baked AO, as the game's own indirect light is (RT_FINDINGS: its SV_Target0
    // carries the AO terms; Composite then adds the screen-space AO on top, for ours too). Without it creases, gaps and the
    // ground behind objects were lit as brightly as open surfaces ("nothing dark anymore"). The game's light (fade-in
    // blend) already has it.
    const float3 rtL = wsum > 1e-4f ? sum / wsum * s.ao : gameL;
    const float3 L = lerp(gameL / max(GiStrength, 1e-3f), rtL, RtFade());  // 0.5.104: fade-in from the game's light (x GiStrength below)
    const float3 diffuse = (Flags & 128u) ? float3(0.5f, 0.5f, 0.5f) : s.diffuse;
    Out.Store(addr, PackR11G11B10(diffuse * L * e * GiStrength));
}

// 0.3.3: after the OIT composite: last frame's lit image for GI. GameSpec = copy of the HDR target (footprint), the depth
// SRV is at heap index GlassDepthIndex; Out = PrevFrame buffer (8 B per pixel).
[numthreads(8, 8, 1)]
void GiCapture(uint3 tid : SV_DispatchThreadID)
{
    const uint2 p = tid.xy;
    if (p.x >= Size.x || p.y >= Size.y)
        return;
    Texture2D<float> depthTex = ResourceDescriptorHeap[GlassDepthIndex];
    const float depth = depthTex.Load(int3(p, 0));
    float dist = 1.0e9f;
    if (depth > 0.0f)
    {
        const float2 uv = (float2(p) + 0.5f) / float2(Size);
        const float2 ndc = float2(uv.x * 2.0f - 1.0f, 1.0f - uv.y * 2.0f);
        const float4 h = ndc.x * PerSceneRows[13] + ndc.y * PerSceneRows[14] + depth * PerSceneRows[15] + PerSceneRows[16];
        dist = length(h.xyz / h.w);
    }
    // 0.3.9: pixels covered by transparency (smoke, glass, effects) hold their colour, not the surface's: a GI ray hitting
    // the floor behind drifting smoke read the smoke and the GI flickered with it. Mark them unusable (ray falls back to
    // normal hit shading). GlassMomentIndex = the OIT optical-depth texture (half res), like the glass pass.
    // 0.5.71: stored as -(dist + 10) instead of -1: GI still rejects them (negative), but reflections may opt in
    // (Flags bit 12) and decode the distance, so smoke in front of a reflected surface shows in the reflection.
    bool covered = false;
    if (GlassMomentIndex != 0u)
    {
        Texture2D<float> moments = ResourceDescriptorHeap[GlassMomentIndex];
        uint2 ms;
        moments.GetDimensions(ms.x, ms.y);
        covered = moments.Load(int3(min(p * ms / Size, ms - 1), 0)) > 0.001f;
    }
    // 0.5.29: metal pixels are mostly their own reflection. A reflection ray that took a metal surface's colour from this
    // image reflected its reflection, frame after frame: copper columns facing each other darkened to a deep red, like an
    // endless mirror tunnel. Metal hits are shaded directly instead (one bounce).
    bool metal = false;
    if (depth > 0.0f)
    {
        uint2 gs;
        GDepth.GetDimensions(gs.x, gs.y);
        const uint2 g = min(uint2((float2(p) + 0.5f) / float2(Size) * float2(gs)), gs - 1);
        metal = !TableMaterial(g) && saturate(GMat[g].z) > 0.5f;  // 0.5.108
    }
    if (metal)
        dist = -1.0f;  // always unusable (0.5.29)
    else if (covered)
        dist = -(min(dist, 1.0e6f) + 10.0f);  // 0.5.71: unusable for GI, usable by reflections that want smoke
    Out.Store2((p.y * Size.x + p.x) * 8, uint2(GameSpec.Load(p.y * PitchBytes + p.x * 4), asuint(dist)));
}

// 0.3.4: temporal accumulation for RT reflections (trace grid). Reprojects each cell's surface into last frame's view,
// clamps last frame's value to this frame's 3x3 neighbourhood (mean +- 2.5 sigma) and blends: rough surfaces keep more
// history (they are the noisy ones), mirror-like ones less (their reflection moves with the view). Same 16-byte cell
// format as TraceGlossy. GlassDepthIndex = last frame's history, GlassMomentIndex = this frame's, GlassStrength (as
// uint) = last frame's camera rows; Flags bit 6 = history usable.
[numthreads(8, 8, 1)]
void ReflTemporal(uint3 tid : SV_DispatchThreadID)
{
    const uint2 q = tid.xy;
    const uint2 ts = TraceSize();
    if (q.x >= ts.x || q.y >= ts.y)
        return;
    const uint idx = (q.y * ts.x + q.x) * 16;
    const uint4 cur = Rad.Load4(idx);
    const float dist = asfloat(cur.z);
    if (dist <= 0.0f)
    {
        Rad.Store4(GlassMomentIndex + idx, cur);
        return;
    }
    float3 L = float3(f16tof32(cur.x), f16tof32(cur.x >> 16), f16tof32(cur.y));
    const float rough = f16tof32(cur.y >> 16);
    const float3 n = UnpackNormal(cur.w);
    if (Flags & 64u)
    {
        const GiPix s = LoadGiPixel(GiCellPixel(q));
        const uint prev = asuint(GlassStrength);
        const float3 pr = PerSceneRows[0].xyz + s.posRel - asfloat(Rad.Load3(prev));
        const float4 clip = pr.x * asfloat(Rad.Load4(prev + 80)) + pr.y * asfloat(Rad.Load4(prev + 96)) +
                            pr.z * asfloat(Rad.Load4(prev + 112)) + asfloat(Rad.Load4(prev + 128));
        if (s.valid && clip.w > 1e-4f)
        {
            const float2 uvp = float2(clip.x / clip.w * 0.5f + 0.5f, 0.5f - clip.y / clip.w * 0.5f);
            if (all(uvp >= 0.0f) && all(uvp < 1.0f))
            {
                const uint2 pq = min(uint2(uvp * float2(Size) / float(TraceScale)), ts - 1);
                const uint4 h = Rad.Load4(GlassDepthIndex + (pq.y * ts.x + pq.x) * 16);
                const float hd = asfloat(h.z);
                float3 hL = float3(f16tof32(h.x), f16tof32(h.x >> 16), f16tof32(h.y));
                if (hd > 0.0f && SameSurface(PrevSampleWorld(prev, pq, hd), PerSceneRows[0].xyz + s.posRel, n, dist) &&
                    dot(UnpackNormal(h.w), n) > 0.9f &&
                    abs(f16tof32(h.y >> 16) - rough) < 0.1f && all(isfinite(hL)))
                {
                    float3 m1 = 0.0f, m2 = 0.0f;
                    float nn = 0.0f;
                    [unroll] for (int y = -1; y <= 1; ++y)
                    [unroll] for (int x = -1; x <= 1; ++x)
                    {
                        const int2 qq = clamp(int2(q) + int2(x, y), int2(0, 0), int2(ts) - 1);
                        const uint4 c = Rad.Load4((uint(qq.y) * ts.x + uint(qq.x)) * 16);
                        const float cd = asfloat(c.z);
                        if (cd > 0.0f && abs(cd - dist) < 0.05f * dist + 0.1f)
                        {
                            const float3 cL = float3(f16tof32(c.x), f16tof32(c.x >> 16), f16tof32(c.y));
                            m1 += cL;
                            m2 += cL * cL;
                            nn += 1.0f;
                        }
                    }
                    if (nn > 0.0f)
                    {
                        const float3 mean = m1 / nn, sigma = sqrt(max(m2 / nn - mean * mean, 0.0f));
                        // 0.5.147: tighter for mirror-like surfaces (1.5 sigma), which now keep more history (below)
                        const float kSig = lerp(1.5f, 2.5f, saturate(rough * 2.5f));
                        hL = clamp(hL, mean - kSig * sigma, mean + kSig * sigma);
                    }
                    // weight of this frame. 0.5.147: mirror end 0.5 -> 0.25. Polished gold and similar metals (roughness ~0.07)
                    // kept only ~2 frames of history, so per-frame noise (lamp shadow samples at the hit, pixels switching
                    // between the screen's colour and our shading) showed almost raw: "very noisy" gold trim.
                    float a = lerp(0.25f, 0.08f, saturate(rough * 2.5f));
                    // 0.5.149: mixed raw mode: polished surfaces keep no history of ours (RR accumulates them itself)
                    if (Flags & 131072u)
                        a = lerp(a, 1.0f, 1.0f - smoothstep(0.08f, 0.15f, rough));  // 0.5.152: was 0.15..0.25
                    L = lerp(hL, L, a);
                }
            }
        }
    }
    Rad.Store4(GlassMomentIndex + idx, uint4(f32tof16(L.r) | (f32tof16(L.g) << 16), f32tof16(L.b) | (cur.y & 0xFFFF0000u), cur.z, cur.w));
}

// ---------------------------------------------------------------- 0.4.0: RT direct lighting from the game's lamps
// The game's tiled lighting no longer draws its local lights (their index ranges are zeroed, see CaptureLocalLights);
// instead, every lamp's direct light is computed here with the game's own falloff and BRDF conventions (Lambert with
// 1/pi, GGX specular, F0 = lerp(0.04, albedo, metal), as in TiledDeferredLight PSO 11809) and ray-traced shadows for the
// strongest few lamps per pixel. Diffuse goes into the indirect-diffuse target (RT0) and specular into the specular
// target (RT1) of GatherIndirect, which the game's composite adds to its own (sun) direct light.
// Pass 1, DlCull: lamp lists per 16x16-pixel tile (Out = tile buffer, 260 B per tile: count + 64 indices).
// Pass 2, DlShade: Out = RT0 copy (read-modify-write), Rad = RT1 copy, GameSpec = tile buffer.
#define DlScale   GlassStrength      // brightness of RT lamp light (1 = the game's)
#define DlTilesX  GlassDepthIndex    // tiles per row
static const uint kDlTile = 16;
static const uint kDlMaxPerTile = 64;


// 0.5.40: lamp probe. Every lamp within 8 m of the centre surface (box lights at any distance), as our RT lamp pass sees
// it, for comparing with the game's lighting. Header: 'LAMP', count, pixel light channels, view distance. Then 64 bytes
// per lamp: index | type << 16, flags (row 0.x), channels, k / near offset, pHi, pLo, r4x / r4y, cone end, distance,
// attenuation / N.L, luminance, cos(axis, lamp->surface), noInvSq | gameShadow << 1.
void DumpLamps(uint dl, float3 posRel, float3 n, uint pixelChannels, float viewDist)
{
    uint probeSelf = 0xFFFFFFFEu;  // 0.5.80: same self-object test as the lamp pass
    const float3 f = normalize(PerSceneRows[16].xyz);
    const float3 rr = normalize(PerSceneRows[13].xyz - dot(PerSceneRows[13].xyz, f) * f);
    const float3 uu = cross(rr, f);
    const float3 P = float3(dot(posRel, rr), dot(posRel, uu), dot(posRel, f));
    const float3 N = float3(dot(n, rr), dot(n, uu), dot(n, f));
    uint nL = 0;
    [loop] for (uint type = 0; type < 3; ++type)
    {
        const uint b = min(LightCounts.Load(type * 8), 512u), e = min(LightCounts.Load(type * 8 + 4), 512u);
        [loop] for (uint i = b; i < e && nL < 32; ++i)  // 0.5.252: 32 lamps at 96 B (was 40 at 80)
        {
            DlLight l;
            if (!DlLoad(i, l))
                continue;
            const float dist = length(l.pos - P);
            if (dist > 8.0f && type != 1)
                continue;
            float3 L;
            float range;
            const float att = DlAtten(type, l, P, L, range);
            const uint o = dl + 64 + nL * 96;  // 0.5.41: 80 bytes per lamp (+ shadow ray result); 0.5.252: 96 (+ colour)
            Rad.Store4(o, uint4(i | (type << 16), asuint(LightRows[i * 8].x), l.channels, asuint(l.k)));
            Rad.Store4(o + 16, asuint(float4(l.nearOff, l.pHi, l.pLo, l.r4x)));
            Rad.Store4(o + 32, asuint(float4(l.r4y, l.coneEnd, dist, att)));
            const float tailEnd = g_dlTailEnd;  // 0.5.230: the near-lamp stretch (LampTailBlocked), +4 = exists, +8 = blocked
            bool tailBlocked = false;
            if (att > 0.0f && range > 0.1f && tailEnd > range + 0.05f)
                tailBlocked = LampTailBlocked(PerSceneRows[0].xyz + posRel + n * (0.03f + viewDist * 0.001f), rr * L.x + uu * L.y + f * L.z,
                                              range, tailEnd);
            Rad.Store4(o + 48, asuint(float4(saturate(dot(N, L)), dot(l.colour, float3(0.2126f, 0.7152f, 0.0722f)),
                dot(normalize(P - l.pos), l.axis), (l.noInvSq ? 1.0f : 0.0f) + (l.gameShadow ? 2.0f : 0.0f) + (IsCameraLamp(type, l.pos, l.axis) ? 16.0f : 0.0f) +
                (tailEnd > range + 0.05f ? 4.0f : 0.0f) + (tailBlocked ? 8.0f : 0.0f))));
            // 0.5.41: the shadow ray our RT lamp pass would trace (same origin, direction and length): hit distance (-1 =
            // reached the lamp), the instance and the LOD dword of what blocked it, and the ray length.
            float hitT = -1.0f;
            uint hitInst = 0xFFFFFFFFu, hitBucket = 0;
            if (att > 0.0f && range > 0.1f)
            {
                hitT = LampShadowHit(PerSceneRows[0].xyz + posRel + n * (0.03f + viewDist * 0.001f),
                                     rr * L.x + uu * L.y + f * L.z, range, viewDist, n, posRel, probeSelf, hitInst);
                if (hitT >= 0.0f)
                    hitBucket = Lods.Load(hitInst * 80);
                else
                    hitInst = 0xFFFFFFFFu;
            }
            Rad.Store4(o + 64, uint4(asuint(hitT), hitInst, hitBucket, asuint(range)));
            Rad.Store4(o + 80, uint4(asuint(l.colour), 0u));  // 0.5.252: the lamp's colour (RGB, as recorded)
            ++nL;
        }
    }
    Rad.Store4(dl, uint4(0x504D414Cu, nL, pixelChannels, asuint(viewDist)));
}

uint DlType(uint i)
{
    // index ranges: [0,1) point, [2,3) box-directional, [4,5) spot (dwords of LightCounts)
    if (i >= LightCounts.Load(16) && i < LightCounts.Load(20)) return 2u;
    if (i >= LightCounts.Load(8) && i < LightCounts.Load(12)) return 1u;
    return 0u;
}

// 0.5.18: each tile keeps two lamp lists, one for its near pixels and one for its far pixels, split at the middle of its
// depth range. A tile across a silhouette (hair or a face against the street) used one box spanning both, ranked its
// lamps for that box and dropped lamps that only mattered for the near surface: squares along hair and profiles.
// Tile record (kDlTileStride bytes): [0] split depth, [4] near count, [8..264) near list, [264] far count, [268..524) far list.
static const uint kDlTileStride = 528;
static const uint kDlMaxCand = 512;
groupshared uint  gsDepthMin, gsDepthMax;
groupshared uint  gsBMin[2], gsBMax[2], gsCount[2];
groupshared uint  gsCand[2][kDlMaxCand];
groupshared float gsScore[2][kDlMaxCand];

[numthreads(16, 16, 1)]
void DlCull(uint3 gid : SV_GroupID, uint3 gtid : SV_GroupThreadID, uint gi : SV_GroupIndex)
{
    if (gi == 0)
    {
        gsDepthMin = 0x7F7FFFFFu;
        gsDepthMax = 0u;
        gsBMin[0] = gsBMin[1] = 0x7F7FFFFFu;
        gsBMax[0] = gsBMax[1] = 0u;
        gsCount[0] = gsCount[1] = 0u;
    }
    GroupMemoryBarrierWithGroupSync();
    const uint2 p = gid.xy * kDlTile + gtid.xy;
    uint2 gs;
    GDepth.GetDimensions(gs.x, gs.y);
    float depth = 0.0f;
    if (p.x < Size.x && p.y < Size.y)
    {
        const uint2 g = min(uint2((float2(p) + 0.5f) / float2(Size) * float2(gs)), gs - 1);
        depth = GDepth[g];
        if (depth > 0.0f)
        {
            InterlockedMin(gsDepthMin, asuint(depth));  // positive floats order like uints
            InterlockedMax(gsDepthMax, asuint(depth));
        }
    }
    GroupMemoryBarrierWithGroupSync();
    const bool any = gsDepthMax != 0u;
    const float split = any ? 0.5f * (asfloat(gsDepthMin) + asfloat(gsDepthMax)) : 0.0f;
    if (depth > 0.0f)
    {
        const uint b = depth >= split ? 0u : 1u;  // reversed Z: larger = nearer; 0 = near bucket
        InterlockedMin(gsBMin[b], asuint(depth));
        InterlockedMax(gsBMax[b], asuint(depth));
    }
    GroupMemoryBarrierWithGroupSync();

    // Each bucket's box in camera-relative world space from the tile's 4 corners at its nearest and farthest depth.
    float3 bmin[2], bmax[2];
    bool has[2];
    [unroll] for (uint bk = 0; bk < 2; ++bk)
    {
        has[bk] = gsBMax[bk] != 0u;
        bmin[bk] = 1e30f;
        bmax[bk] = -1e30f;
        if (has[bk])
        {
            const float dn = asfloat(gsBMax[bk]), df = asfloat(gsBMin[bk]);
            [unroll] for (uint c = 0; c < 8; ++c)
            {
                const float2 px = float2(gid.xy * kDlTile + uint2((c & 1u) ? kDlTile : 0u, (c & 2u) ? kDlTile : 0u));
                const float2 uv = px / float2(Size);
                const float2 ndc = float2(uv.x * 2.0f - 1.0f, 1.0f - uv.y * 2.0f);
                const float dd = (c & 4u) ? df : dn;
                const float4 h = ndc.x * PerSceneRows[13] + ndc.y * PerSceneRows[14] + dd * PerSceneRows[15] + PerSceneRows[16];
                const float3 w = h.xyz / h.w;
                bmin[bk] = min(bmin[bk], w);
                bmax[bk] = max(bmax[bk], w);
            }
        }
    }
    const float3 f = normalize(PerSceneRows[16].xyz);
    const float3 rr = normalize(PerSceneRows[13].xyz - dot(PerSceneRows[13].xyz, f) * f);
    const float3 uu = cross(rr, f);
    if (any && (Flags & 16u))
    {
        [loop] for (uint type = 0; type < 3; ++type)
        {
            const uint b = min(LightCounts.Load(type * 8), 512u), e = min(LightCounts.Load(type * 8 + 4), 512u);
            [loop] for (uint i = b + gi; i < e; i += 256)
            {
                DlLight l;
                if (!DlLoad(i, l))
                    continue;
                const float3 c = rr * l.pos.x + uu * l.pos.y + f * l.pos.z;  // camera-relative world
                const float lum = dot(l.colour, float3(0.3f, 0.59f, 0.11f));
                [unroll] for (uint bk = 0; bk < 2; ++bk)
                {
                    if (!has[bk])
                        continue;
                    bool hit = true;
                    float score = 1e30f;  // box-directional lights: always kept first
                    if (type != 1 && l.k > 0.0f)
                    {
                        const float radius = rsqrt(l.k) * 1.05f;  // falloff reaches 0 at k d^2 = 1
                        const float3 q = clamp(c, bmin[bk], bmax[bk]);
                        const float d2 = dot(q - c, q - c);
                        hit = d2 <= radius * radius;
                        score = lum * saturate(1.0f - l.k * d2) / max(d2, 0.25f);  // brightest at the box's nearest point
                    }
                    if (hit)
                    {
                        uint slot;
                        InterlockedAdd(gsCount[bk], 1u, slot);
                        if (slot < kDlMaxCand)
                        {
                            gsCand[bk][slot] = i;
                            gsScore[bk][slot] = score;
                        }
                    }
                }
            }
        }
    }
    GroupMemoryBarrierWithGroupSync();
    const uint tile = gid.y * DlTilesX + gid.x;
    const uint base = tile * kDlTileStride;
    if (gi == 0)
        Out.Store(base, asuint(split));
    [unroll] for (uint bk = 0; bk < 2; ++bk)
    {
        const uint nAll = min(gsCount[bk], kDlMaxCand);
        const uint n = min(nAll, kDlMaxPerTile);
        const uint lb = base + 4 + bk * 260;
        if (gi == 0)
            Out.Store(lb, n);
        [loop] for (uint c = gi; c < nAll; c += 256)
        {
            uint rank = c;  // few enough: keep the order
            if (nAll > kDlMaxPerTile)
            {
                rank = 0;  // strongest first; ties by candidate order
                const float sc = gsScore[bk][c];
                [loop] for (uint j = 0; j < nAll; ++j)
                    rank += (gsScore[bk][j] > sc || (gsScore[bk][j] == sc && j < c)) ? 1u : 0u;
            }
            if (rank < kDlMaxPerTile)
                Out.Store(lb + 4 + rank * 4, gsCand[bk][c]);
        }
    }
}

[numthreads(8, 8, 1)]
#define DlLampRadius SunIntensity  // 0.5.79: lamp size for soft shadows, metres (the lamp pass has no sun term)
#define DlAlphaRadius Ambient     // 0.5.234: the same for alpha-tested blockers (fRTLampGrateSoftness; no ambient term here)
void DlShade(uint3 tid : SV_DispatchThreadID)
{
    const uint2 p = tid.xy;
    if (p.x >= Size.x || p.y >= Size.y || !(Flags & 16u))
        return;
    uint2 gs;
    GDepth.GetDimensions(gs.x, gs.y);
    const float2 uv = (float2(p) + 0.5f) / float2(Size);
    const uint2 g = min(uint2(uv * float2(gs)), gs - 1);
    const float depth = GDepth[g];
    if (depth <= 0.0f)
        return;
    const float3 n = DecodeNormalWorld(GNormal[g].xy);
    float rough, metal;
    GameRoughMetal(g, rough, metal);  // 0.5.108: skin/hair from the fallback
    rough = clamp(rough, 0.03f, 1.0f);
    const float3 albedo = GAlbedo[g].rgb;
    const float3 diffuseColour = albedo * (1.0f - metal);
    // 0.5.252: tinted again (0.5.251 made it untinted for a red desk panel, but that panel's albedo is grey: not the cause).
    const float3 f0 = lerp(0.04f.xxx, albedo, metal);
    const uint pixelChannels = (GType[g] >> 4) & 15u;  // 0.4.4: which light channels light this pixel (as the game does)
    const float2 ndc = float2(uv.x * 2.0f - 1.0f, 1.0f - uv.y * 2.0f);
    const float4 h = ndc.x * PerSceneRows[13] + ndc.y * PerSceneRows[14] + depth * PerSceneRows[15] + PerSceneRows[16];
    const float3 posRel = h.xyz / h.w;
    const float viewDist = length(posRel);
    const float3 f = normalize(PerSceneRows[16].xyz);
    const float3 rr = normalize(PerSceneRows[13].xyz - dot(PerSceneRows[13].xyz, f) * f);
    const float3 uu = cross(rr, f);
    const float3 P = float3(dot(posRel, rr), dot(posRel, uu), dot(posRel, f));
    const float3 N = float3(dot(n, rr), dot(n, uu), dot(n, f));
    const float3 V = -normalize(P);
    const float ndv = max(dot(N, V), 1e-4f);
    const float a = rough * rough, a2 = a * a;

    // Strongest few lamps get a shadow ray; the rest are added unshadowed.
    const uint shadowMax = min(LocalShadowMax & 0xFFu, 8u);  // 0.4.8: up to 8 (Ultra)
    float3 topD[8], topS[8], topL[8];
    float topW[8], topRange[8], topTail[8], topRad[8];  // 0.5.229: + tail end (LampTailBlocked); 0.5.250: + soft-shadow radius
    [unroll] for (uint z = 0; z < 8; ++z) { topD[z] = 0; topS[z] = 0; topL[z] = 0; topW[z] = 0; topRange[z] = 0; topTail[z] = 0; topRad[z] = 0; }
    float3 sumD = 0.0f, sumS = 0.0f;
    const uint tile = (p.y / kDlTile) * DlTilesX + (p.x / kDlTile);
    // 0.5.18: the near or far list of this tile, by this pixel's depth against the tile's split (same test as DlCull)
    const uint tileBase = tile * kDlTileStride;
    const uint lb = tileBase + 4 + (depth >= asfloat(GameSpec.Load(tileBase)) ? 0u : 260u);
    const uint count = min(GameSpec.Load(lb), kDlMaxPerTile);
    uint nDbg = 0;  // 0.5.258
    if (all(p == Size / 2))
        [unroll] for (uint z3 = 0; z3 < 6; ++z3) Out.Store4(PitchBytes * Size.y + 192 + z3 * 48, uint4(0u, 0u, 0u, 0u));
    [loop] for (uint j = 0; j < count; ++j)
    {
        const uint i = GameSpec.Load(lb + 4 + j * 4);
        DlLight l;
        if (!DlLoad(i, l) || (l.channels & pixelChannels) == 0u)
            continue;  // 0.4.4: e.g. dialogue face lights only light characters
        if ((Flags & (1u << 23)) && l.noInvSq && DlType(i) == 2u)
            continue;  // 0.5.254: debug (Alt+Numpad 2): the flashlight left out
        float3 L;
        float range;
        const float att = DlAtten(DlType(i), l, P, L, range);
        const float ndl = saturate(dot(N, L));
        if (!(att * ndl > 1e-6f))
            continue;
        const float3 E = l.colour * att * ndl;  // irradiance
        const float3 H = normalize(L + V);
        const float ndh = saturate(dot(N, H)), vdh = saturate(dot(V, H));
        const float dd = ndh * ndh * (a2 - 1.0f) + 1.0f;
        const float D = a2 / (kPi * dd * dd);
        const float vis = 0.5f / (ndl * sqrt(ndv * ndv * (1.0f - a2) + a2) + ndv * sqrt(ndl * ndl * (1.0f - a2) + a2) + 1e-5f);
        const float3 F = f0 + (1.0f - f0) * pow(1.0f - vdh, 5.0f);
        const float3 d = E / kPi;            // x diffuse colour later
        const float3 s = E * D * vis * F;
        if (all(p == Size / 2))  // 0.5.258: the lamps lighting the screen centre, in the order the pass meets them (first 6)
        {
            const uint dbg3 = PitchBytes * Size.y + 192 + min(nDbg, 5u) * 48;  // 6 x 48 B
            if (nDbg++ < 6u)
            {
                const uint4 r0 = asuint(LightRows[i * 8]);
                Out.Store4(dbg3, uint4(i | (DlType(i) << 16), r0.x, asuint(att), asuint(ndl)));
                Out.Store4(dbg3 + 16, asuint(float4(l.colour, length(l.pos - P))));
                Out.Store4(dbg3 + 32, asuint(float4(s + d, l.r4y)));
            }
        }
        if (all(p == Size / 2) && l.noInvSq)  // 0.5.256: debug: the flashlight's terms at the screen centre
        {
            const uint dbg2 = PitchBytes * Size.y + 128;
            Out.Store4(dbg2, asuint(float4(E, D)));
            Out.Store4(dbg2 + 16, asuint(float4(F, vis)));
            Out.Store4(dbg2 + 32, asuint(float4(s, att)));
            Out.Store4(dbg2 + 48, asuint(float4(d, ndl)));
        }
        if (!all(isfinite(d)) || !all(isfinite(s)))
            continue;  // 0.4.4
        // 0.5.259: weighed by what the lamp adds to this pixel (strongest channel, shine included), not the grey brightness of
        // its light: a pure red lamp 19 m away in another room counted 21% and no shine, fell under the 3% cut once the
        // flashlight was on, got no shadow ray and lit glossy desks red through the walls (owner probes 22:11).
        const float3 addW = d * diffuseColour + s;
        const float w = max(addW.r, max(addW.g, addW.b));
        // insert into the top list if stronger than its weakest entry
        uint weakest = 0;
        // 0.4.9: only the first shadowMax slots are used, so the list always holds the strongest shadowMax lamps. 0.4.8 kept
        // 8 and shadow-tested slots 0..3 at High: unsorted, so which lamps got shadows depended on the tile's list order,
        // which differs per 16x16 tile (built in parallel): blocky squares.
        [unroll] for (uint t = 1; t < 8; ++t) if (t < shadowMax && topW[t] < topW[weakest]) weakest = t;
        // 0.5.38: only lamps the game itself shadows get a shadow ray. The others are fill lamps (poster light boxes, room
        // fill) the level designers left unshadowed, often placed inside or behind geometry: shadow-testing them blocked
        // them, and posters and whole rooms went dark with RT lamps on.
        if (shadowMax > 0 && (l.gameShadow || IsCameraLamp(DlType(i), l.pos, l.axis)) && w > topW[weakest])  // 0.5.247: + the flashlight
        {
            sumD += topD[weakest];  // the entry it replaces goes in unshadowed
            sumS += topS[weakest];
            topD[weakest] = d; topS[weakest] = s; topW[weakest] = w; topL[weakest] = L; topRange[weakest] = range;
            topTail[weakest] = g_dlTailEnd;
            // 0.5.250: the flashlight is a small light: grate-sized softness (fRTLampGrateSoftness), not the 0.25 m lamp disc,
            // which blurred a shelf's thin bars out of its shadow (owner probe 21:23).
            topRad[weakest] = (l.noInvSq && DlType(i) == 2u) ? DlAlphaRadius : DlLampRadius;
        }
        else
        {
            sumD += d;
            sumS += s;
        }
    }
    const float3 origin = PerSceneRows[0].xyz + posRel + n * (0.03f + viewDist * 0.001f);
    uint selfInst = 0xFFFFFFFEu;  // 0.5.80: looked up only if a shadow ray is blocked right at the surface
    g_lampPixelOnChar = PixelOnCharacter(posRel);  // 0.5.246
    // 0.5.224: a lamp giving under 3% of this pixel's lamp light gets no shadow ray. Ultra traced up to 8 shadow rays per pixel
    // at full resolution, most for faint lamps whose shadow can't be seen next to the bright ones (lamp pass up to 12 ms).
    const float3 unW = sumD * diffuseColour + sumS;  // 0.5.259: same measure as w
    float wTotal = max(unW.r, max(unW.g, unW.b));
    [unroll] for (uint z2 = 0; z2 < 8; ++z2) wTotal += topW[z2];
    [unroll] for (uint t = 0; t < 8; ++t)
    {
        if (!(topW[t] > 0.0f))
            continue;
        bool lit = true;
        if (t < shadowMax && topRange[t] > 0.1f && topW[t] >= 0.03f * wTotal)
        {
            uint blocker;
            // 0.5.79: soft lamp shadows. The ray aims at a random point on a disc of radius DlLampRadius around the lamp,
            // facing the pixel, different every frame (Frame) and per lamp; Ray Reconstruction averages it into a
            // penumbra. Radius 0 = the old hard shadow at the lamp's centre.
            float3 dirW = rr * topL[t].x + uu * topL[t].y + f * topL[t].z;
            float len = topRange[t];
            if (topRad[t] > 0.0f)
            {
                const float3 tb = normalize(abs(dirW.z) < 0.9f ? cross(dirW, float3(0.0f, 0.0f, 1.0f)) : cross(dirW, float3(1.0f, 0.0f, 0.0f)));
                const float3 bb = cross(dirW, tb);
                const float fr = float(Frame & 63u);
                const float u1 = Ign(float2(p) + 5.588238f * fr + 13.7f * float(t));
                const float u2 = Ign(float2(p.yx) + 3.1754f * fr + 29.3f * float(t) + 7.0f);
                const float rad = topRad[t] * sqrt(u1), phi = 6.2831853f * u2;
                const float3 toLamp = dirW * (len + 0.1f) + (tb * cos(phi) + bb * sin(phi)) * rad;  // range = distance - 0.1
                len = length(toLamp) - 0.1f;
                dirW = toLamp / max(length(toLamp), 1e-4f);
            }
            g_lampRayFlags = RAY_FLAG_CULL_NON_OPAQUE;  // 0.5.232: opaque blockers only (soft); alpha-tested below (hard)
            lit = len <= 0.1f || LampShadowHit(origin, dirW, len, viewDist, n, posRel, selfInst, blocker) < 0.0f;
            g_lampRayFlags = RAY_FLAG_NONE;
            // 0.5.229: grates and fences near the lamp. 0.5.231: aimed at the lamp's centre, not the soft-shadow disc: a grate
            // 0.4 m from its lamp, with the 0.25 m disc, threw a ~1 m penumbra on a wall 2 m away, so its 10 cm grid averaged
            // out to even light (probe: the stretch was BLOCKED for one lamp, yet no grid showed). The game's shadow is sharp.
            // 0.5.232: the whole way (from kLampCoverGap), not only the last stretch: near the ceiling the light crosses the grate
            // further from the lamp, in the soft part of the ray, so the grid's shadow stopped partway up the wall.
            // 0.5.234: a small disc of its own (fRTLampGrateSoftness, 4 cm), so grate shadows are a little soft, not razor sharp.
            if (lit && topRange[t] > 0.1f)
            {
                float3 dirA = rr * topL[t].x + uu * topL[t].y + f * topL[t].z;
                const float lenA = max(topTail[t], topRange[t]);
                if (DlAlphaRadius > 0.0f)
                {
                    const float3 ta = normalize(abs(dirA.z) < 0.9f ? cross(dirA, float3(0.0f, 0.0f, 1.0f)) : cross(dirA, float3(1.0f, 0.0f, 0.0f)));
                    const float3 ba = cross(dirA, ta);
                    const float fa = float(Frame & 63u);
                    const float a1 = Ign(float2(p) + 7.31f * fa + 41.3f * float(t) + 3.0f);
                    const float a2 = Ign(float2(p.yx) + 2.17f * fa + 17.9f * float(t) + 11.0f);
                    const float ra = DlAlphaRadius * sqrt(a1), pa = 6.2831853f * a2;
                    const float3 toA = dirA * (lenA + 0.35f) + (ta * cos(pa) + ba * sin(pa)) * ra;  // a point near the lamp
                    dirA = toA / max(length(toA), 1e-4f);
                }
                lit = !LampTailBlocked(origin, dirA, kLampCoverGap, lenA);
            }
        }
        // 0.5.106: lamp shadows fade in after a load (unshadowed light fades out).
        const float wl = lit ? 1.0f : 1.0f - RtFade();
        sumD += topD[t] * wl;
        sumS += topS[t] * wl;
    }
    const float e = max(Exposure(), 1e-6f);
    float3 addD = diffuseColour * sumD * e * DlScale * LocalLightScale;
    float3 addS = sumS * e * DlScale * LocalLightScale;
    // 0.5.257: 0.5.253's move of the highlights to the diffuse target is undone: the red came from another lamp (see DlAtten).
    const uint addr = p.y * PitchBytes + p.x * 4;
    const float3 rt0Before = UnpackR11G11B10(Out.Load(addr)), rt1Before = UnpackR11G11B10(Rad.Load(addr));
    if (any(addD > 0.0f))
        Out.Store(addr, PackR11G11B10(rt0Before + addD));
    if (any(addS > 0.0f))
        Rad.Store(addr, PackR11G11B10(rt1Before + addS));
    // 0.5.255: debug record at the screen centre, after the image in Out (read back, logged with the Numpad . probe)
    if (all(p == Size / 2))
    {
        const uint dbg = PitchBytes * Size.y;
        Out.Store4(dbg, uint4(0x4C415044u, asuint(addD)));
        Out.Store4(dbg + 16, asuint(float4(addS, rt0Before.x)));
        Out.Store4(dbg + 32, asuint(float4(rt0Before.yz, UnpackR11G11B10(Out.Load(addr)).xy)));
        Out.Store4(dbg + 48, asuint(float4(UnpackR11G11B10(Out.Load(addr)).z, rt1Before)));
        Out.Store4(dbg + 64, asuint(float4(UnpackR11G11B10(Rad.Load(addr)), albedo.x)));
        Out.Store4(dbg + 80, asuint(float4(albedo.yz, f0.xy)));
        Out.Store4(dbg + 96, asuint(float4(f0.z, rough, metal, float(GType[g] & 15u))));
    }
}

// 0.4.3: copies the game's lamp list on the GPU, at the moment its lighting table is bound (the buffers are not
// CPU-reachable): LightRows (b3) and LightCounts (t11 space1) are bound straight at the game's addresses. Out = our slot:
// [0, 65536) lamp records, [65536, 65584) index ranges, [65760, 65808) the same ranges with point/box/spot emptied (the
// game's lighting table is pointed there while RT lamps run; 65760 = 48 x 1370, a whole structure element).
[numthreads(256, 1, 1)]
void LightCopy(uint3 tid : SV_DispatchThreadID)
{
    const uint i = tid.x;
    if (i < 4096)
        Out.Store4(i * 16, asuint(LightRows[i]));
    if (i < 12)
    {
        const uint v = LightCounts.Load(i * 4);
        Out.Store(65536 + i * 4, v);
        Out.Store(65760 + i * 4, i < 6 ? 0u : v);
    }
}

// ---------------------------------------------------------------- 0.5.0: guide images for DLSS Ray Reconstruction
// Writes, per pixel at the DLSS input size, into Out as four texture footprints (copied into textures by the host):
//   region 0: diffuse albedo, RGBA8 (pitch = PitchBytes)           = albedo x (1 - metalness), linear
//   region 1: specular albedo, RGBA8 (pitch = PitchBytes)          = F0 x A + B from the game's split-sum LUT
//   region 2: normal + roughness, RGBA16F (pitch = RrPitch8)       = world normal xyz, linear roughness w
//   region 3: specular hit distance, R32F (pitch = PitchBytes)     = world distance of a mirror ray (1000 if it escapes)
// Region offsets: RrOffset1..3 (bytes, 512-aligned), passed in reused constant fields.
#define RrPitch8  GlassDepthIndex
#define RrOffset1 GlassMomentIndex
#define RrOffset2 SmoothTypes
#define RrOffset3 Mode

uint PackUnorm4(float4 v)
{
    const uint4 q = uint4(saturate(v) * 255.0f + 0.5f);
    return q.x | (q.y << 8) | (q.z << 16) | (q.w << 24);
}

[numthreads(8, 8, 1)]
void RrGuides(uint3 tid : SV_DispatchThreadID)
{
    const uint2 p = tid.xy;
    if (p.x >= Size.x || p.y >= Size.y)
        return;
    const uint a4 = p.y * PitchBytes + p.x * 4;
    const uint a8 = RrOffset2 + p.y * RrPitch8 + p.x * 8;
    uint2 gs;
    GDepth.GetDimensions(gs.x, gs.y);
    const float2 uv = (float2(p) + 0.5f) / float2(Size);
    const uint2 g = min(uint2(uv * float2(gs)), gs - 1);
    const float depth = GDepth[g];
    if (depth <= 0.0f)
    {
        Out.Store(a4, 0u);
        Out.Store(RrOffset1 + a4, 0u);
        Out.Store2(a8, uint2(0u, f32tof16(1.0f) << 16));
        Out.Store(RrOffset3 + a4, asuint(1000.0f));
        return;
    }
    const float3 n = DecodeNormalWorld(GNormal[g].xy);
    float rough, metal;
    GameRoughMetal(g, rough, metal);  // 0.5.108
    const float3 albedo = GAlbedo[g].rgb;
    const float2 ndc = float2(uv.x * 2.0f - 1.0f, 1.0f - uv.y * 2.0f);
    const float4 h = ndc.x * PerSceneRows[13] + ndc.y * PerSceneRows[14] + depth * PerSceneRows[15] + PerSceneRows[16];
    const float3 posRel = h.xyz / h.w;
    const float viewDist = length(posRel);
    const float3 v = -posRel / max(viewDist, 1e-4f);
    const float ndv = saturate(dot(n, v));
    const float3 f0 = lerp(0.04f.xxx, albedo, metal);
    const float2 ab = BrdfLut.SampleLevel(LinearClamp, float2(ndv, clamp(rough, 0.045f, 0.95f)), 0).xy;

    Out.Store(a4, PackUnorm4(float4(albedo * (1.0f - metal), 1.0f)));
    Out.Store(RrOffset1 + a4, PackUnorm4(float4(f0 * ab.x + ab.y, 1.0f)));
    Out.Store2(a8, uint2(f32tof16(n.x) | (f32tof16(n.y) << 16), f32tof16(n.z) | (f32tof16(rough) << 16)));

    // Specular hit distance: one mirror ray (solid geometry, no alpha test: a guide, not an image).
    RayDesc ray;
    ray.Origin = PerSceneRows[0].xyz + posRel + n * (0.05f + viewDist * 0.002f);
    ray.Direction = reflect(-v, n);
    ray.TMin = 0.0f;
    ray.TMax = 1000.0f;
    RayQuery<RAY_FLAG_FORCE_OPAQUE | RAY_FLAG_SKIP_PROCEDURAL_PRIMITIVES | RAY_FLAG_CULL_NON_OPAQUE> q;
    q.TraceRayInline(Scene, RAY_FLAG_NONE, kSolidMask, ray);
    q.Proceed();
    const float hit = q.CommittedStatus() == COMMITTED_TRIANGLE_HIT ? q.CommittedRayT() : 1000.0f;
    Out.Store(RrOffset3 + a4, asuint(hit));
}
