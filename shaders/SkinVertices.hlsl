// 0.2.32: skinned characters (NPCs, the player) for the ray-traced scene. One dispatch per skinning slot writes the
// instance's current object-space vertex positions (float3, 12 B) for a per-slot BLAS. Decoded from the game's
// StandardMaterial vertex shader (analysis/shaders/StandardMaterial_935_VS.txt):
//   position  = int16 xyz (6 B/vertex) at the LOD position handle (LOD entry +8: bits 0-13 bindless slot,
//               (h >> 6) & 0xFFFF00 byte offset, bit 30 = already skinned and scale x2) x mesh scale (mesh +48)
//   skinning  = sum over j < min(mesh +40, 8) of weight_j x bone_j (3x4 rows) applied to the position, where the
//               weight stream (mesh +28 handle) holds one dword per (vertex, j): low 16 bits bone index (clamped to
//               boneCount - 1), high 16 bits weight / 65535; bone_j = transforms[(instance +4 & 0xFFFFFF) + index]
//   The instance transform (quaternion, translation, uniform scale) is applied by the TLAS instance, as for rigid meshes.

ByteAddressBuffer   Instances  : register(t0);  // global table +2, 96 B
ByteAddressBuffer   Lods       : register(t1);  // +4, 20 B, 4 per instance
ByteAddressBuffer   Meshes     : register(t2);  // +5, 52 B
ByteAddressBuffer   Transforms : register(t3);  // +9, 48 B (3 x float4 rows)
ByteAddressBuffer   IndexPool  : register(t4);  // global table +7 (16-bit indices), 0.2.35
RWByteAddressBuffer Out        : register(u0);  // float3 per vertex
RWByteAddressBuffer OutIndices : register(u1);  // 0.2.35: uint32 per index, clamped to VertexCount - 1
// 0.5.50: per slot (32 B): float3 pose signature, frames frozen while others moved, instance id. The player has two
// bodies (first- and third-person); the game animates only the one in use, the other stays in its bind pose (T-pose) and
// cast a second, T-pose shadow in third person. 0.5.51: a body near the camera is collapsed once it has stayed frozen
// through kFrozenFrames frames in which some other character moved. When the whole game stops (pause, photo mode)
// nothing moves, so nothing new is collapsed; a body already collapsed comes back when its own pose changes.
// At 4096: the last frame in which any character's pose changed.
RWByteAddressBuffer SlotState  : register(u2);

cbuffer Params : register(b0)
{
    uint Instance;
    uint Mesh;          // LOD 0 mesh of the instance
    uint VertexCount;
    uint TransformCount; // entries readable in Transforms
    uint IndexCount;     // 0.2.35
    uint FirstIndex;     // 0.2.35: first 16-bit index in IndexPool
    uint Slot;           // 0.5.50
    uint Frame;          // 0.5.51: frame number (low 32 bits, never 0)
    uint Dump;           // 0.5.53: 1 = copy this instance's records to SlotState 8192 + Slot * 176 (probe)
    // 0.5.215: shadow copy guard. GuardOn = 1: this copy's usual object-space box (learned on the CPU from earlier frames,
    // already widened by a margin). A skinned vertex outside it (a bone palette the game hasn't updated for a distant
    // character, a half-written mesh) is pulled onto the box, and a non-finite one to the box centre, so a 1.5 m character
    // can no longer cast a 30 m blob. The bounds below are still measured on the raw positions, so the soak monitor sees it.
    uint  GuardOn;
    float GuardMinX, GuardMinY, GuardMinZ, GuardMaxX, GuardMaxY, GuardMaxZ;
};
cbuffer PerScene : register(b1) { float4 PerSceneRows[1]; };  // row 0 = camera world position

static const uint  kFrozenFrames = 60;
// 0.5.208: soak monitor: each slot's object-space bounds (cm, int) in two banks by frame parity, 32 B per slot:
// stamp (Frame), min xyz, max xyz, count of non-finite positions. Thread 0 resets the other bank's entry for next frame.
static const uint  kBoundsOff = 8192u + 128u * 176u + 128u * 32u;
static const float kFrozenRadius = 6.0f;

static const uint kBindlessBase = 32768;

uint LoadU16(ByteAddressBuffer b, uint byteAddr)
{
    const uint w = b.Load(byteAddr & ~3u);
    return (byteAddr & 2u) ? (w >> 16) : (w & 0xFFFFu);
}

float3 SkinVertex(uint v);

[numthreads(64, 1, 1)]
void main(uint3 tid : SV_DispatchThreadID)
{
    const uint v = tid.x;
    // 0.2.35: copy this slot's indices out of the shared pool, clamped to the vertex count. An index past the
    // vertices is undefined behaviour for a BLAS build and hung the GPU (the pool range can change under a
    // character whose mesh streams while it holds a slot).
    if (v < IndexCount)
        OutIndices.Store(v * 4, min(LoadU16(IndexPool, (FirstIndex + v) * 2), VertexCount - 1));
    // 0.5.50: frozen-pose check. 0.5.200: double-buffered by frame parity (audit H2): every thread reads last frame's copy
    // and thread 0 writes the next one into the other copy. Before, thread 0 updated the state other thread groups were
    // still reading, so on a freeze transition one BLAS mixed live vertices with zeroed ones (collapsed to the
    // character's origin): stretched triangles, blob shadows. Copy B starts at kStateB (after the probe dumps).
    const uint kStateB = 8192 + 128 * 176;  // must match kSkinStateB in Blas.cpp
    const uint so = ((Frame & 1u) != 0u ? kStateB : 0u) + Slot * 32;  // read: written last frame
    const uint sw = ((Frame & 1u) != 0u ? 0u : kStateB) + Slot * 32;  // write: read next frame
    const uint4 st = SlotState.Load4(so + 12);  // frames unchanged, instance id, 0.5.204: frame written
    // 0.5.204 (re-audit): the history counts only if it was written last frame for this instance. After a skipped update
    // (a skipped scene build, a slot not dispatched) the read bank is older: start over instead of carrying a stale count.
    const bool history = st.y == Instance && st.z + 1u == Frame;
    const float3 t = asfloat(Instances.Load3(Instance * 96 + 32));
    // 0.5.120: never a body the game skinned this frame (LOD +8 bit 30): the game only skins what it draws, and the
    // player's unused body never has the bit (RT_FINDINGS). Mannequins are drawn but never move, so while NPCs walked
    // around them they were collapsed after 60 frames: no mannequin in reflections or shadows (soak test, Neon).
    const bool gameSkinned = (Lods.Load(Instance * 80 + 8) & 0x40000000u) != 0;
    const bool frozen = !gameSkinned && history && st.x >= kFrozenFrames && length(t - PerSceneRows[0].xyz) < kFrozenRadius;
    if (Dump != 0 && v < 44)  // 0.5.53: instance record (24 dwords) then LOD record (20 dwords)
    {
        const uint src = v < 24 ? Instances.Load(Instance * 96 + v * 4) : Lods.Load(Instance * 80 + (v - 24) * 4);
        SlotState.Store(8192 + Slot * 176 + v * 4, src);
    }
    if (v == 0)
    {
        float3 sig = 0;
        [unroll] for (uint k = 0; k < 4; ++k)
            sig += SkinVertex(min(VertexCount - 1, VertexCount * k / 4)) * float(k + 1);
        const float3 prev = asfloat(SlotState.Load3(so));
        const bool same = history && all(sig == prev);
        uint count = 0;
        if (same)
        {
            // frozen: count this frame only if some other character moved in this or the previous frame
            const uint lastMove = SlotState.Load(4096);
            count = st.x + ((lastMove + 1u >= Frame && lastMove != 0u) ? 1u : 0u);
            count = min(count, 100000u);
        }
        else
        {
            uint dummy;
            SlotState.InterlockedMax(4096, Frame, dummy);
        }
        SlotState.Store3(sw, asuint(sig));
        SlotState.Store3(sw + 12, uint3(count, Instance, Frame));  // 0.5.204: + frame written
    }
    if (v == 0)
    {
        const uint nb = kBoundsOff + ((Frame + 1u) & 1u) * 4096u + Slot * 32u;
        SlotState.Store4(nb, uint4(Frame + 1u, 0x7FFFFFFFu, 0x7FFFFFFFu, 0x7FFFFFFFu));
        SlotState.Store4(nb + 16u, uint4(0x80000000u, 0x80000000u, 0x80000000u, 0u));
    }
    if (v >= VertexCount)
        return;
    const float3 p = frozen ? 0.0f.xxx : SkinVertex(v);
    float3 o = p;
    bool guarded = false;
    if (!frozen && GuardOn != 0u)  // 0.5.215
    {
        // 0.5.217: the box is the mesh's own bind-pose extent (every bind position fits in +-scale * 32767), widened by half
        // plus 0.5 m, instead of a size learned on the CPU: that learning also took in frames where a copy had collapsed,
        // learned "usually 0.1 m" for whole bodies, and then squeezed normal characters into it (shadows missing limbs).
        const uint gh = Lods.Load(Instance * 80 + 4) == Mesh ? Lods.Load(Instance * 80 + 8) : Meshes.Load(Mesh * 52);  // 0.5.219: as SkinVertex
        float bs = abs(asfloat(Meshes.Load(Mesh * 52 + 48))) * (((gh & 0x40000000u) != 0u) ? 2.0f : 1.0f) * 32767.0f;
        if (!isfinite(bs) || bs > 1.0e3f)
            bs = 1.0e3f;
        const float lim = bs * 1.5f + 0.5f;
        const float3 gmin = -lim.xxx, gmax = lim.xxx;
        if (any(!isfinite(p)))
            o = (gmin + gmax) * 0.5f;
        else
            o = clamp(p, gmin, gmax);
        guarded = any(o != p);
    }
    else if (!frozen && any(!isfinite(p)))
    {
        o = 0.0f.xxx;  // 0.5.215: never a NaN into a BLAS build
    }
    Out.Store3(v * 12, asuint(o));
    if (!frozen)  // 0.5.208
    {
        const uint b = kBoundsOff + (Frame & 1u) * 4096u + Slot * 32u;
        if (guarded)
            SlotState.InterlockedAdd(b + 28u, 0x10000u);  // 0.5.215: high half = vertices the guard pulled in
        if (any(!isfinite(p)))
        {
            SlotState.InterlockedAdd(b + 28u, 1u);
        }
        else
        {
            const int3 q = int3(clamp(p * 100.0f, -2.0e9f, 2.0e9f));
            SlotState.InterlockedMin(b + 4u, q.x);
            SlotState.InterlockedMin(b + 8u, q.y);
            SlotState.InterlockedMin(b + 12u, q.z);
            SlotState.InterlockedMax(b + 16u, q.x);
            SlotState.InterlockedMax(b + 20u, q.y);
            SlotState.InterlockedMax(b + 24u, q.z);
        }
    }
}

float3 SkinVertex(uint v)
{
    const uint mb = Mesh * 52;
    // 0.5.219: positions from the same mesh as the triangles. Since 0.5.197 a copy uses LOD entry 1's mesh (its index list,
    // vertex count and weights), but the positions still came from entry 0's handle: the level the game draws, which up
    // close is a different, more detailed mesh. Far away both are the same level and the shadow looked right; up close the
    // body came apart (owner: shadows lose arms and legs as you get closer). Entry 0's handle is still used when the copy's
    // mesh is entry 0's (it may be the game's own skinned output, bit 30); otherwise the mesh record's own handle (bind
    // pose, skinned here; its bit 30 means scale x2 only).
    const bool fromLod = Lods.Load(Instance * 80 + 4) == Mesh;
    const uint posHandle = fromLod ? Lods.Load(Instance * 80 + 8) : Meshes.Load(mb);
    const bool x2 = (posHandle & 0x40000000u) != 0;
    const bool preSkinned = fromLod && x2;
    float scale = asfloat(Meshes.Load(mb + 48)) * (x2 ? 2.0f : 1.0f);
    if (!isfinite(scale) || abs(scale) > 1.0e3f)
        scale = 0.0f;  // 0.2.35: garbage mesh record -> collapse to a point instead of NaN
    ByteAddressBuffer vb = ResourceDescriptorHeap[kBindlessBase + (posHandle & 0x3FFFu)];
    const uint a = ((posHandle >> 6) & 0xFFFF00u) + v * 6;
    const float3 p = float3(int(LoadU16(vb, a) << 16) >> 16, int(LoadU16(vb, a + 2) << 16) >> 16, int(LoadU16(vb, a + 4) << 16) >> 16) * scale;

    float3 o = p;
    const uint bpv = min(Meshes.Load(mb + 40), 8u);
    const uint weights = Meshes.Load(mb + 28);
    const uint ib = Instance * 96;
    const uint packed = Instances.Load(ib + 4);
    const uint first = packed & 0xFFFFFFu, bones = packed >> 24;
    if (!preSkinned && bpv != 0 && bones != 0 && (weights & 0x3FFFu) >= 8)
    {
        ByteAddressBuffer wb = ResourceDescriptorHeap[kBindlessBase + (weights & 0x3FFFu)];
        const uint wbase = (weights >> 6) & 0xFFFF00u;
        float4 r0 = 0, r1 = 0, r2 = 0;
        float wsum = 0;
        for (uint j = 0; j < bpv; ++j)
        {
            const uint d = wb.Load(wbase + (bpv * v + j) * 4);
            const float w = float(d >> 16) / 65535.0f;
            const uint bone = first + min(d & 0xFFFFu, bones - 1);
            if (bone >= TransformCount)
                continue;
            const uint tb = bone * 48;
            r0 += w * asfloat(Transforms.Load4(tb));
            r1 += w * asfloat(Transforms.Load4(tb + 16));
            r2 += w * asfloat(Transforms.Load4(tb + 32));
            wsum += w;
        }
        if (wsum > 0.0f)
            o = float3(dot(r0.xyz, p) + r0.w, dot(r1.xyz, p) + r1.w, dot(r2.xyz, p) + r2.w);
    }
    else if (!preSkinned && bones != 0 && first < TransformCount)
    {
        // 0.5.220: a rigid attachment (cups, briefcases, gear): bones but no weight list. The game moves it with its one bone;
        // here it stayed in its rest position at the character's feet, so its shadow (and its reflection) was missing
        // (probes: the camera ray passed through a carried cup and hit the wall behind; record with 1 bone, no weights).
        const uint tb = first * 48;
        const float4 r0 = asfloat(Transforms.Load4(tb)), r1 = asfloat(Transforms.Load4(tb + 16)), r2 = asfloat(Transforms.Load4(tb + 32));
        o = float3(dot(r0.xyz, p) + r0.w, dot(r1.xyz, p) + r1.w, dot(r2.xyz, p) + r2.w);
    }
    // Garbage guard (a degenerate triangle is harmless; NaN/huge positions are not). 0.3.2: was 10 km. Right after a load
    // the bone data can be garbage for a few frames; vertices skinned tens of metres away made triangles spanning the
    // scene, every ray then met thousands of them, and the GPU hung. No actor (big creatures included) is 50 m across.
    if (!all(isfinite(o)) || dot(o, o) > 50.0f * 50.0f)
        o = 0.0f;
    return o;
}
