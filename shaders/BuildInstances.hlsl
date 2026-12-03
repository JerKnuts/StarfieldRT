// Turns Starfield's instance records into D3D12_RAYTRACING_INSTANCE_DESCs for the TLAS.
// Layouts (RT_FINDINGS.md "Record layouts"):
//   instance record (96 B): +4 firstTransform | bones << 24, +16 quaternion xyzw, +32 translation xyz, +44 uniform scale
//   LOD entry (20 B, 4 per instance): +0 draw bucket (bits 13..27 = material index), +4 mesh index
//     and bits 0..4 = material type (0 = standard -> CommonMaterialEntry, 3 = vegetation)
//   CommonMaterialEntry (288 B): +276 opacity texture heap index (0 = none); vegetation entry (368 B): +272
//   mesh record (52 B): +0 position handle (bit 30 = scale x2), +48 position scale
// BLAS vertices are R16G16B16A16_SNORM (int16 / 32767), so the instance transform re-applies 32767.

ByteAddressBuffer   Instances : register(t0);
ByteAddressBuffer   Lods      : register(t1);
ByteAddressBuffer   Meshes    : register(t2);
ByteAddressBuffer   BlasAddr  : register(t3);  // uint64 BLAS GPU address per mesh index, 0 = none
ByteAddressBuffer   Materials : register(t4);  // 0.1.23: CommonMaterialEntry[MaterialCount]
ByteAddressBuffer   VegMaterials : register(t5);  // 0.1.23: vegetation material entries [VegMaterialCount]
RWByteAddressBuffer Out       : register(u0);  // D3D12_RAYTRACING_INSTANCE_DESC[Limit]
RWByteAddressBuffer Counter   : register(u1);  // 0.2.2: active instance count (compaction)
// 0.2.32: skinned characters. SkinSlots: [slot * 4] = instance record index (0xFFFFFFFF = free),
// [256 + slot * 8] = uint64 BLAS address (that slot's skinned BLAS, built this frame). SkinCands: skinned instances
// near the camera, for the CPU to assign slots: [0] = count, entries at 16 + i * 16 = (instance, mesh, distance, 0).
ByteAddressBuffer   SkinSlots : register(t6);
RWByteAddressBuffer SkinCands : register(u2);
static const uint kSkinCandidates = 2048;  // 0.5.119: was 256 (must match Blas.cpp)

cbuffer Params : register(b0)
{
    uint InstanceCount;  // descriptors to write (= TLAS NumDescs)
    uint InstanceRecords;  // instance records readable in Instances
    uint LodRecords;     // LOD entries readable in Lods
    uint MeshCount;      // mesh records readable in Meshes (and entries in BlasAddr)
    float MaxExtent;     // instances whose max half-extent (world units) exceeds this are left out (sky/planet shells)
    uint MaterialCount;  // 0.1.23: material entries readable in Materials (0 = treat everything as opaque)
    uint AlphaTest;      // 0.1.23: bit 0 = mark instances with an opacity texture non-opaque (alpha tested in the shadow pass)
                         // 0.2.44: bit 1 = glass separation (glass gets InstanceMask 0x02, everything else 0x01)
    uint VegMaterialCount;
    uint Pass;           // 0.2.2: 0 = reset the counter, 1 = compact active instances, 2 = null the unused tail
    uint Limit;          // 0.2.2: TLAS NumDescs (descriptors [0, Limit) are read by the build)
    float CullDistance;  // 0.2.3: leave out instances whose nearest point is farther than this from the camera (0 = off)
    float SkinRadius;    // 0.2.32: skinned instances within this distance become candidates (0 = no skinned instances)
    uint  SkinSlotCount; // 0.2.32: slots in SkinSlots
    float MinAngle;      // 0.6.0 work (0.5.100): leave out rigid objects whose bounding radius / distance is below this (0 = off)
    uint  UseSolidBits;  // 0.5.126: bit 0 = SolidBits is bound; 0.5.172: bits 1+ = watched record + 1 (0 = none)
    uint  UsePhantomBits;  // 0.5.134: 1 = PhantomBits is bound
};
// 0.5.134: 1 bit per record: objects the game doesn't draw (phantom detector in the sun pass).
RWByteAddressBuffer PhantomBits : register(u4);
// 0.5.126: 1 bit per record: glass-tagged objects the game draws as solid surfaces (from the glass pass's scores).
RWByteAddressBuffer SolidBits : register(u3);

cbuffer PerScene : register(b1) { float4 PerSceneRows[1]; };  // 0.2.3: row 0 = camera world position

static const uint kTriangleCullDisable = 0x1;  // D3D12_RAYTRACING_INSTANCE_FLAG_TRIANGLE_CULL_DISABLE
static const uint kForceNonOpaque = 0x8;       // D3D12_RAYTRACING_INSTANCE_FLAG_FORCE_NON_OPAQUE

// 0.5.102: duplicate check. Two hash tables after the near-camera dump in Counter: one keyed on place (position and
// rotation), one on place + BLAS. Counts at kDupCounts: same mesh at the same place, and any mesh at a place already taken.
static const uint kHashOff = 4096;
static const uint kHashSlots = 1u << 19;  // per table
static const uint kDupCounts = 4088;
static const uint kWatchOff = 3200;  // 0.5.172: 64 B about one watched record (diagnostic)
// 0.5.183: detail-swap census. Counts at kLodSwapOff: [kind * 16 + family], kind 0 = LOD entry 0 switched down to one of
// entries 1-3, 1 = back up to a mesh that isn't one of them, 2 = another mesh at the same level (re-streamed into a new
// slot). Rigid records within 150 m of the camera, families 0-15. LodPrev: 8 B per record (entry 0 + 1, entry 1 + 1).
static const uint kLodSwapOff = 3264;
// 0.5.227: meshes wanted near the camera that have no BLAS yet: count at kWantOff, then up to kWantMax mesh indices. Read
// back (Blas.cpp kWantOff) so the CPU checks and queues those meshes first, instead of waiting for the 10-frame scan.
static const uint kWantOff = 3456;
static const uint kWantMax = 150;
static const uint kLodRecords = 1u << 19;
// 0.5.205: 16 B per record: +0 census (entry 0 + 1, entry 1 + 1), +8 soak journal state (mesh in the scene + 1 or 0, info).
RWByteAddressBuffer LodPrev : register(u5);
// 0.5.216: LodPrev is 32 B per record; +16: the scene hold (AlphaTest bit 6): last traced mesh + 1, sticky kind (bit 0 effect,
// bit 1 set, bits 8-15 frames the new kind has lasted), place hash, frames held on the old mesh.
static const uint kHoldFrames = 120;   // keep the old mesh at most 2 s while the new one's BLAS is built
// 0.5.244: a switch to another mesh that HAS a BLAS waits until the game has asked for it this many frames in a row.
static const uint kSwapDwell = 30;
static const uint kStickyFrames = 30;  // a change of kind (effect or not) must last 0.5 s

// 0.5.205: soak monitor scene journal (AlphaTest bit 5). Per record (rigid, first 2^19) the last frame's state is kept in
// LodPrev +8: the mesh in the scene + 1 (0 = left out) and info = mask | hit group << 8 | reason left out << 16 | bit 31 seen.
// A change for an object whose nearest point is within 60 m of the camera is counted at kJournalOff + kind * 4 and the
// first kJournalMax are listed: 48 B each at kJournalOff + 32: record, kind, LOD dword, old mesh + 1 | new mesh + 1, old info,
// new info, distance | radius, camera-relative position. Kinds: 1 joined the scene, 2 left it, 3 switched mesh, 4 ray mask
// changed, 5 hit group changed. Reasons: 1 bad record, 3 no BLAS yet, 4 too big, 5 past the cull distance, 6 too small on screen.
static const uint kJournalOff = 4096u + 2u * kHashSlots * 4u;
static const uint kJournalMax = 128u;

void JournalNote(uint id, float3 t, float k, uint cur, uint info)
{
    if (id >= kLodRecords)
        return;
    const uint2 prev = LodPrev.Load2(id * 32u + 8u);  // 0.5.216: 32 B per record
    const uint nowInfo = info | 0x80000000u;
    LodPrev.Store2(id * 32u + 8u, uint2(cur, nowInfo));
    if ((prev.y & 0x80000000u) == 0u)
        return;  // first sighting
    uint kind = 0u;
    if (prev.x == 0u && cur != 0u)
        kind = 1u;
    else if (prev.x != 0u && cur == 0u)
        kind = 2u;
    else if (prev.x != 0u && prev.x != cur)
        kind = 3u;
    else if (prev.x != 0u && (prev.y & 0xFFu) != (info & 0xFFu))
        kind = 4u;
    else if (prev.x != 0u && ((prev.y >> 8) & 0xFFu) != ((info >> 8) & 0xFFu))
        kind = 5u;
    if (kind == 0u || !all(isfinite(t)))
        return;
    const float3 rel = t - PerSceneRows[0].xyz;
    const float dist = length(rel);
    const float radius = k * 1.7320508f;
    if (dist - radius > 60.0f)
        return;
    Counter.InterlockedAdd(kJournalOff + kind * 4u, 1u);
    // 0.5.210: a fixed slot per record (record & 127) instead of a slot from a counter: the 0.5.208/209 logs showed the counter
    // word read back as 0 while the totals next to it counted, and the list stayed empty. Two records that share a slot in
    // the same frame keep the later one; the slots are cleared in pass 0 (kind 0 = empty).
    const uint o = kJournalOff + 32u + (id & (kJournalMax - 1u)) * 48u;
    const uint jb0 = Lods.Load(id * 80u);  // 0.5.213: the traced mesh's bucket, as the classification uses
    const uint jb = jb0;  // 0.5.221: the material the classification uses (entry 0)
    Counter.Store4(o, uint4(id, kind, jb, prev.x));
    Counter.Store4(o + 16u, uint4(cur, prev.y, nowInfo, asuint(dist)));
    Counter.Store4(o + 32u, uint4(asuint(radius), asuint(rel)));
}

uint Pcg(uint v)
{
    const uint s = v * 747796405u + 2891336453u;
    const uint w = ((s >> ((s >> 28u) + 4u)) ^ s) * 277803737u;
    return (w >> 22u) ^ w;
}

// Returns true when the key was already in the table.
bool HashInsert(uint table, uint h)
{
    const uint key = Pcg(h ^ 0x9E3779B9u) | 1u;  // never 0 (empty)
    uint i = h & (kHashSlots - 1u);
    [loop] for (uint n = 0; n < 16u; ++n)
    {
        uint prev;
        Counter.InterlockedCompareExchange(kHashOff + (table * kHashSlots + i) * 4u, 0u, key, prev);
        if (prev == 0u)
            return false;
        if (prev == key)
            return true;
        i = (i + 1u) & (kHashSlots - 1u);
    }
    return false;
}

void WriteNull(uint slot)
{
    const uint o = slot * 64;
    Out.Store4(o + 0, uint4(0, 0, 0, 0));
    Out.Store4(o + 16, uint4(0, 0, 0, 0));
    Out.Store4(o + 32, uint4(0, 0, 0, 0));
    Out.Store4(o + 48, uint4(0, 0, 0, 0));  // mask 0, null BLAS = inactive
}

[numthreads(64, 1, 1)]
void main(uint3 tid : SV_DispatchThreadID)
{
    const uint id = tid.x;
    if (Pass == 0)
    {
        if ((AlphaTest & 8u) != 0u && id < 2u * kHashSlots)  // 0.5.201: diagnostics only (audit M3)
            Counter.Store(kHashOff + id * 4u, 0u);  // 0.5.102
        if ((AlphaTest & 32u) != 0u && id < kJournalMax / 2u)  // 0.5.210: empty the journal slots (two per thread)
        {
            Counter.Store(kJournalOff + 32u + (id * 2u) * 48u + 4u, 0u);
            Counter.Store(kJournalOff + 32u + (id * 2u + 1u) * 48u + 4u, 0u);
        }
        if (id == 0)
        {
            Counter.Store4(0, uint4(0u, 0u, 0u, 0u));  // active count, glass count (0.2.44), player instances (0.2.67), size-culled (0.5.100)
            Counter.Store(16, 0u);                  // 0.5.66: near-camera dump count
            Counter.Store3(20, uint3(0u, 0u, 0u));  // 0.5.101: breakdown counters 20..63
            Counter.Store4(32, uint4(0u, 0u, 0u, 0u));
            Counter.Store4(48, uint4(0u, 0u, 0u, 0u));
            Counter.Store2(kDupCounts, uint2(0u, 0u));
            Counter.Store(kWantOff, 0u);  // 0.5.227
            Counter.Store4(kWatchOff, uint4(0u, 0u, 0u, 0u));  // 0.5.172
            Counter.Store4(kWatchOff + 48, uint4(0u, 0u, 0u, 0u));
            [unroll] for (uint z = 0; z < 12u; ++z)
                Counter.Store4(kLodSwapOff + z * 16u, uint4(0u, 0u, 0u, 0u));  // 0.5.183
            if ((AlphaTest & 32u) != 0u)
            {
                Counter.Store4(kJournalOff, uint4(0u, 0u, 0u, 0u));  // 0.5.205: soak journal header
                Counter.Store4(kJournalOff + 16u, uint4(0u, 0u, 0u, 0u));
            }
            SkinCands.Store(0, 0u);
        }
        return;
    }
    if (Pass == 2)
    {
        // Null every descriptor past the compacted ones.
        if (id < Limit && id >= Counter.Load(0))
            WriteNull(id);
        return;
    }
    if (id >= InstanceCount)
        return;

    // 0.5.183: detail-swap census (see kLodSwapOff). 0.5.201: only with diagnostics on (AlphaTest bit 3, bVerboseLog; audit M3).
    if ((AlphaTest & 8u) != 0u && id < kLodRecords && id < InstanceRecords && id * 4 < LodRecords)
    {
        const uint lb = id * 80;
        const uint m0 = Lods.Load(lb + 4), e1 = Lods.Load(lb + 24), e2 = Lods.Load(lb + 44), e3 = Lods.Load(lb + 64);
        const uint2 prev = LodPrev.Load2(id * 32);  // 0.5.205: 16 B per record; 0.5.216: 32 B
        if (prev.x != 0u && prev.y == e1 + 1u && prev.x != m0 + 1u && (Instances.Load(id * 96 + 4) >> 24) == 0u)
        {
            const float3 tp = asfloat(Instances.Load3(id * 96 + 32));
            const uint fam = Lods.Load(lb) & 0x1Fu;
            if (fam < 16u && all(isfinite(tp)) && length(tp - PerSceneRows[0].xyz) < 150.0f)
            {
                const uint pm = prev.x - 1u;
                const bool nowLow = m0 == e1 || m0 == e2 || m0 == e3;
                const bool wasLow = pm == e1 || pm == e2 || pm == e3;
                const uint kind = (nowLow && !wasLow) ? 0u : ((!nowLow && wasLow) ? 1u : 2u);
                Counter.InterlockedAdd(kLodSwapOff + (kind * 16u + fam) * 4u, 1u);
            }
        }
        LodPrev.Store2(id * 32, uint2(m0 + 1u, e1 + 1u));
    }

    bool valid = id < InstanceRecords && id * 4 < LodRecords;
    uint watchMesh = 0xFFFFFFFFu;  // 0.5.172
    float4 q = 0;
    float3 t = 0;
    float s = 0;
    uint2 blas = 0;
    float k = 0;
    bool glass = false;   // 0.2.44
    bool effect = false;  // 0.2.64
    bool glowCard = false, screen = false;  // 0.5.121
    bool window = false;  // 0.5.142
    bool fam12 = false;   // 0.5.153: family 12 (phantom detector mode 2)
    bool water = false;   // 0.5.236: water tiles get mask 0x40 (RT water reflections find the surface with it)
    uint flags = kTriangleCullDisable;
    bool terrain = false;  // 0.5.186
    uint hitGroup = 0;  // 0.2.67: 1 = the player's own (first-person) body: rays ignore it within kHeadRadius of the camera
    bool rigidRec = false;   // 0.5.205: soak journal: a rigid record
    uint jMesh = 0u;         // 0.5.205: the mesh it uses
    uint why = 1u;           // 0.5.205: why it is left out (see JournalNote)
    if (valid)
    {
        const uint ib = id * 96;
        q = asfloat(Instances.Load4(ib + 16));
        t = asfloat(Instances.Load3(ib + 32));
        s = asfloat(Instances.Load(ib + 44));
        const uint bones = Instances.Load(ib + 4) >> 24;
        rigidRec = bones == 0u;
        const uint mesh = Lods.Load(id * 4 * 20 + 4);
        watchMesh = mesh;
        const float qq = dot(q, q);
        // 0.2.12: also reject absurd positions (half-written records during loads): |t| over 1e6 units.
        valid = mesh < MeshCount && abs(qq - 1.0f) < 0.01f && s > 0.0f && s < 1000.0f && all(isfinite(t)) &&
                all(abs(t) < 1.0e6f);
        if (valid && bones != 0)
        {
            // 0.2.32: skinned instance. Near the camera it is a candidate for a skinning slot; if it has one, it uses
            // that slot's BLAS (positions already in object units: the transform carries only the instance scale).
            valid = false;
            if (SkinRadius > 0.0f)
            {
                const float dist = length(t - PerSceneRows[0].xyz);
                if (dist < SkinRadius)
                {
                    uint c;
                    SkinCands.InterlockedAdd(0, 1u, c);
                    // 0.5.197: with stable detail on (AlphaTest bit 2), LOD entry 1's mesh. Entry 0 switched up to 20 times a frame
                    // in a Neon crowd ([chars]: 1,200-13,900 mesh changes per 600 frames), and the CPU reads these candidates
                    // kRing frames late: it posed the old mesh with the new frame's skeleton, and garbled characters cast
                    // dark blobs on empty floors. The ray shaders' RecordMesh already uses entry 1 then.
                    const uint skinMesh = (AlphaTest & 4u) != 0u ? Lods.Load(id * 80 + 24) : mesh;
                    if (c < kSkinCandidates && skinMesh < MeshCount)
                        SkinCands.Store4(16 + c * 16, uint4(id, skinMesh, asuint(dist), 0u));
                }
                for (uint i = 0; i < SkinSlotCount; ++i)
                {
                    if (SkinSlots.Load(i * 4) == id)
                    {
                        blas = SkinSlots.Load2(512 + i * 8);  // 0.5.11: 128 slots, addresses after 128 ids
                        valid = (blas.x | blas.y) != 0;
                        k = s;
                        // 0.5.12: characters (hit group 2) come back as candidates, so rays can ignore them right next to
                        // the ray start. Our skinned copy sits a little off the drawn face (no facial morphs), and rays
                        // leaving a face hit their own copy: splotchy faces and hair.
                        flags |= kForceNonOpaque;
                        hitGroup = 2;
                        // 0.2.67: the player in first person: an actor standing right under the camera (feet within
                        // 0.75 m sideways, 0.3..2.5 m below). The game hides its head in first person, but the RT copy
                        // has it: it showed up in every reflection. Non-opaque + tag, so rays can skip the head.
                        const float3 rel = PerSceneRows[0].xyz - t;
                        // 0.4.5: 1.5 m sideways (was 0.75): running, the body lags or leans and dropped out of the tag
                        // 0.4.6: parts anchored near head height (helmet, head, pack) sit level with the camera: rel.z
                        // down to -0.6 (0.4.5 started at 0.5 and missed them; they showed in windows). 1.2 m sideways.
                        if (length(rel.xy) < 1.2f && rel.z > -0.6f && rel.z < 2.5f)
                        {
                            flags |= kForceNonOpaque;
                            hitGroup = 1;
                        }
                        // 0.5.54: the player's unused first-person body in third person (the T-pose arms in shadows
                        // while moving). Characters stand upright (root rotation is yaw only); the first-person rig is
                        // tilted (quaternion y about -0.17 in both views). The game GPU-skins only what it draws
                        // (LOD position handle bit 30); in third person the first-person body isn't drawn, and our own
                        // skinning of its half-animated skeleton gave the T-pose. Tilted + not drawn + near = dropped.
                        const bool drawnSkinned = (Lods.Load(id * 80 + 8) & 0x40000000u) != 0;
                        if (!drawnSkinned && abs(q.x) + abs(q.y) > 0.03f && length(rel) < 6.0f)
                            valid = false;
                        // 0.5.65: ...and in first person that tilted rig IS drawn: the arms you see. It is anchored away
                        // from "right under the camera", so the 0.2.67 test missed it and the arms showed in reflections.
                        // NPCs stand upright (yaw only), so a drawn tilted rig this close is the player's.
                        if (drawnSkinned && abs(q.x) + abs(q.y) > 0.03f && length(rel) < 2.5f)
                        {
                            flags |= kForceNonOpaque;
                            hitGroup = 1;
                        }
                        break;
                    }
                }
            }
        }
        else if (valid)
        {
            // 0.5.182: vegetation (family 3) uses LOD entry 1, whose mesh doesn't change while the game streams the full
            // mesh in and out (RecordMesh in AlphaTest.hlsli: the ray shaders use the same rule).
            // 0.5.184: AlphaTest bit 2 = every rigid object (RT_RIGID_LOD1 in the ray shaders).
            uint useMesh = ((Lods.Load(id * 80) & 0x1Fu) == 3u || (AlphaTest & 4u) != 0u) ? Lods.Load(id * 80 + 24) : mesh;
            valid = useMesh < MeshCount;
            jMesh = useMesh;
            blas = valid ? BlasAddr.Load2(useMesh * 8) : uint2(0u, 0u);
            // 0.5.216: scene hold. When the object's mesh changed and the new mesh has no BLAS yet, keep tracing the last mesh
            // that had one (at most kHoldFrames, and only while the object hasn't moved: the place hash) instead of dropping the
            // object out of the RT scene. The 0.5.215 soak journal showed objects leaving ("no BLAS yet") and joining again a
            // moment later, each time taking their shadow with them: a pop out and a pop back in.
            if ((AlphaTest & 64u) != 0u && id < kLodRecords)
            {
                const uint4 hs = LodPrev.Load4(id * 32u + 16u);
                const uint place = Pcg(asuint(int(round(t.x * 4.0f))) ^ Pcg(asuint(int(round(t.y * 4.0f))) ^ Pcg(asuint(int(round(t.z * 4.0f))))));
                const bool same = hs.z == place;
                // 0.5.244: detail-swap dwell. An object ~3 m away whose mesh the game swapped back and forth (record 62791,
                // 1019 <-> 614) made a lamp shadow jump between two shapes ("freaking out", probes 20:53). The traced mesh
                // now changes only after the game has asked for the other one kSwapDwell frames in a row (hs.w counts them;
                // a request for the traced mesh again resets it), while the object stays at the same place.
                const bool swapWait = same && hs.x != 0u && hs.x - 1u != useMesh && hs.x - 1u < MeshCount && hs.w + 1u < kSwapDwell;
                const uint2 heldBlas = swapWait ? BlasAddr.Load2((hs.x - 1u) * 8) : uint2(0u, 0u);
                if (valid && (blas.x | blas.y) != 0u && swapWait && (heldBlas.x | heldBlas.y) != 0u)
                {
                    useMesh = hs.x - 1u;
                    blas = heldBlas;
                    jMesh = useMesh;
                    LodPrev.Store4(id * 32u + 16u, uint4(hs.x, hs.y, place, hs.w + 1u));
                }
                else if (valid && (blas.x | blas.y) != 0u)
                {
                    LodPrev.Store4(id * 32u + 16u, uint4(useMesh + 1u, same ? hs.y : 0u, place, 0u));
                }
                else if (same && hs.x != 0u && hs.x - 1u < MeshCount && hs.w < kHoldFrames)
                {
                    const uint2 pb = BlasAddr.Load2((hs.x - 1u) * 8);
                    if ((pb.x | pb.y) != 0u)
                    {
                        useMesh = hs.x - 1u;
                        blas = pb;
                        valid = true;
                        jMesh = useMesh;
                    }
                    LodPrev.Store4(id * 32u + 16u, uint4(hs.x, hs.y, place, hs.w + 1u));
                }
                else if (!same)
                {
                    LodPrev.Store4(id * 32u + 16u, uint4(0u, 0u, place, 0u));
                }
            }
            // 0.5.226: still no BLAS (a new object, or one that moved): trace the record's other detail level (entry 0 or 1)
            // if that one has a BLAS. A new mesh waits ~10 frames to settle and build (kSettleFramesQuiet + the scan); the
            // 0.5.224 soak run had 182 objects joining late ("was out: no BLAS yet", median 19 m away), each a shadow,
            // lamp-shadow and GI pop-in. The transform below follows the chosen mesh's own scale, as for the hold.
            if ((AlphaTest & 64u) != 0u && !(valid && (blas.x | blas.y) != 0u))
            {
                [unroll] for (uint le = 0; le < 2; ++le)
                {
                    const uint alt = Lods.Load(id * 80 + le * 20 + 4);
                    if (alt == useMesh || alt >= MeshCount)
                        continue;
                    const uint2 ab = BlasAddr.Load2(alt * 8);
                    if ((ab.x | ab.y) != 0u)
                    {
                        useMesh = alt;
                        blas = ab;
                        valid = true;
                        jMesh = alt;
                        break;
                    }
                }
            }
            // 0.5.227: still none within 60 m: ask the CPU to build this mesh first.
            if ((blas.x | blas.y) == 0u && useMesh < MeshCount && length(t - PerSceneRows[0].xyz) < 60.0f)
            {
                uint ws;
                Counter.InterlockedAdd(kWantOff, 1u, ws);
                if (ws < kWantMax)
                    Counter.Store(kWantOff + 4u + ws * 4u, useMesh);
            }
            const uint mb = (valid ? useMesh : 0u) * 52;
            const uint handle = Meshes.Load(mb);
            const float meshScale = asfloat(Meshes.Load(mb + 48));
            k = s * meshScale * 32767.0f * (((handle >> 30) & 1u) ? 2.0f : 1.0f);
            // |SNORM| <= 1, so k bounds the instance's half-extent in world units.
            valid = (blas.x | blas.y) != 0 && k > 0.0f && k <= MaxExtent;
            if (!valid)
                why = (blas.x | blas.y) == 0 ? 3u : (k > MaxExtent ? 4u : 1u);
            // 0.5.186: a coarse ground tile: the 288-triangle, 146-vertex landscape grid (16 or 32 m, unrotated). The game draws
            // the near ground through another path (no record matches it), and these tiles sit up to ~1.3 m off it. Akila: one
            // floated above a path, and the sun ray from the path left it through its underside 1.4 m up: a big angular
            // shadow. Tagged hit group 3 below (like giant blocks): sun and lamp shadow rays pass their back faces.
            terrain = valid && Meshes.Load(mb + 32) == 864u && Meshes.Load(mb + 44) == 146u && abs(q.x) + abs(q.y) + abs(q.z) < 1e-4f;
            // 0.5.65: the first-person weapon (rigid, not skinned) showed in reflections. 0.5.68: the near-camera probe
            // showed it is ~50 records (63136..63185 in Neon) right next to the player's own skinned records
            // (63159..63165), and that some parts have a size bound of 2 or 10 m (the bound is loose), so 0.5.65's
            // "under 1.5 m" rule missed them. Now: a rigid object within 1.5 m of the camera whose record index is
            // within 64 of a skinned copy that stands where the player does (same test as 0.2.67). Walls and props are
            // thousands of records away from the player. In third person the camera is metres behind the character,
            // so the test fails and the weapon stays in. Tagged as the player (hit group 1): reflection, GI and glass
            // rays skip it, as do sun and lamp shadows (no first-person shadows, 0.5.49).
            // 0.5.241: 3 m (was 1.5). Va'ruun'kai soak runs: the gun's parts (records 68913-68917) swung out to 1.7-1.9 m in
            // animations, lost the player tag and cast shadows / showed in reflections for a moment: "hit group 0 -> 1" and back
            // next to pops, 10-12 times a run. Still needs a player copy standing at the camera, so third person is unaffected.
            if (valid && SkinRadius > 0.0f && length(t - PerSceneRows[0].xyz) < 3.0f)  // SkinRadius > 0: camera bound
            {
                for (uint i = 0; i < SkinSlotCount; ++i)
                {
                    const uint sid = SkinSlots.Load(i * 4);
                    if (sid >= InstanceRecords || (sid > id ? sid - id : id - sid) > 64u)
                        continue;
                    const float3 srel = PerSceneRows[0].xyz - asfloat(Instances.Load3(sid * 96 + 32));
                    if (length(srel.xy) < 1.2f && srel.z > -0.6f && srel.z < 2.5f)
                    {
                        flags |= kForceNonOpaque;
                        hitGroup = 1;
                        break;
                    }
                }
            }
            // 0.2.3: distance culling (k bounds the half-extent; sqrt(3) k covers the box corners).
            if (valid && CullDistance > 0.0f && length(t - PerSceneRows[0].xyz) - k * 1.7320508f > CullDistance)
            {
                valid = false;
                why = 5u;
            }
            // 0.5.100: size on screen. Outside on the Neon walkways the scene went from 65k to 275k objects (4 km range),
            // most of them small clutter far away covering a pixel or two: the frame time went from 17 to 61 ms. An
            // object whose bounding radius / distance is below MinAngle (about 3-8 px at 1440p) is left out. Buildings
            // and large props stay in to the full range.
            if (valid && MinAngle > 0.0f && hitGroup == 0u && k * 1.7320508f < MinAngle * length(t - PerSceneRows[0].xyz))
            {
                valid = false;
                why = 6u;
                Counter.InterlockedAdd(12, 1u);
            }
            // 0.1.23: alpha-tested materials (leaves, grass, fences) go through the any-hit path.
            // 0.5.213: the bucket of the entry whose mesh is traced (RecordBucket in AlphaTest.hlsli): entry 1's when the mesh is
            // entry 1's and entry 0 points elsewhere. The kind decided below (glass, effect, screen, window, alpha) no longer
            // flips with the game's detail swaps.
            const uint bucket0 = Lods.Load(id * 80);
            const bool entry1 = (bucket0 & 0x1Fu) == 3u || (AlphaTest & 4u) != 0u;
            // 0.5.221: entry 0 again. 0.5.214's entry-1 material hid plain floors from reflection rays and shadows (Neon: floor
            // pieces 32669/32681, material 628, flags 0x11 solid, "hidden from reflection rays": reflections showed the game's
            // bright probe or the room 19 m away through the floor). The flip-flopping 0.5.213-0.5.214 were for is held down by
            // the sticky kind (0.5.216) below.
            const uint bucket = bucket0;
            (void)entry1;
            const uint material = (bucket >> 13) & 0x7FFFu, type = bucket & 0x1Fu;
            const bool alpha = (type == 0 && material < MaterialCount && Materials.Load(material * 288 + 276) != 0) ||
                               (type == 3 && material < VegMaterialCount && VegMaterials.Load(material * 368 + 272) != 0);
            if ((AlphaTest & 1u) && alpha)
                flags |= kForceNonOpaque;
            // 0.2.44: glass. Standard materials whose flags (+108) have bit 0 clear are not drawn as solid surfaces
            // (window panes 0x12, solid geometry 0x11 in the probe data). Shadow and reflection rays skip mask 0x02.
            // 0.5.150: ...or with bit 1 set (0x13: see-through though bit 0 is set). Jemison probe: an odd bright angular shape
            // on a polished floor was the reflection of instance 59917, a moving 46-triangle object ~8 m across just above
            // the floor (material flags 0x13, never drawn: likely a hologram), lit brightly by our lamps. Solid materials in
            // the probes read 0x11, window glass 0x12.
            glass = (AlphaTest & 2u) && type == 0 && material < MaterialCount && ((Materials.Load(material * 288 + 108) & 3u) != 1u);
            // 0.2.64: LOD dword 0 = material 0, the game's blank default entry: smoke sheets, haze volumes and other effect
            // meshes (F8 dump in Neon). Not glass: they get their own mask 0x04, which no reflection or glass ray traces.
            effect = (AlphaTest & 2u) && bucket == 0u;
            // 0.5.138: the game's other built-in standard materials (indices 1..15, made at startup before any content). New
            // Atlantis probes at night: 288-triangle half-spheres 16-32 m across, centred on the floor (instances 5, 6 and
            // 8819, materials 5 and 6, never drawn) cast big curved sun shadows over the spaceport plaza and, seen from below,
            // lit a walkway yellow through GI. Effects too: no ray traces them.
            // 0.5.151: family 12 too. Jemison night window probe: instances 29417/29418 (family 12, materials 10 and 11,
            // 20/48 triangles, never drawn) stand in front of the big window; the floor reflected them lit by our lamps
            // (HDR 1.8) instead of the dark window. Family 12's real screens use content materials (72).
            effect = effect || ((AlphaTest & 2u) && (type == 0u || type == 12u) && material >= 1u && material < 16u);
            // 0.5.199: family 12 up to built-in material 31. The Eye (space station): an invisible 8 m family-12 box (material
            // 17, 1496 tris) around a room. Every reflection ray hit it 0.2-0.4 m out (a noisy ceiling), and it cast sun
            // shadows 0.26 m above the floor. Family 12's real screens use content materials (72 and up).
            effect = effect || ((AlphaTest & 2u) && type == 12u && material >= 1u && material < 32u);
            // 0.5.216: sticky kind. A few family-12 objects' stable detail level itself switches material (7 <-> 84) every few
            // frames; a new kind (effect or not) now has to last kStickyFrames before it counts.
            if ((AlphaTest & 64u) != 0u && id < kLodRecords)
            {
                const uint st = LodPrev.Load(id * 32u + 20u);
                bool keep = (st & 2u) != 0u ? (st & 1u) != 0u : effect;
                uint run = (st >> 8) & 0xFFu;
                if (effect != keep)
                {
                    run = run + 1u;
                    if (run >= kStickyFrames) { keep = effect; run = 0u; }
                }
                else
                {
                    run = 0u;
                }
                LodPrev.Store(id * 32u + 20u, (keep ? 1u : 0u) | 2u | (run << 8));
                effect = keep;
            }
            // 0.5.121: glowing cards and screens. Probe on the Jemison/MAST walkway: a long hard sun shadow came from two
            // invisible 16 m panels 0.4 m above the floor: instance 180 (standard material with emission, not drawn as a
            // solid surface: a light-shaft / hologram card) and instance 173 (family 7, the screen/hologram family).
            glowCard = glass && Materials.Load(material * 288 + 16) != 0u;  // emission flags set
            screen = (AlphaTest & 2u) && type == 7u;
            fam12 = (AlphaTest & 2u) && type == 12u;
            // 0.5.228: water surfaces (family 12 built-in material 38: the 41.6 m water tiles, mesh 1928, on every soak log).
            // The game draws water in its own forward pass (no shadow, not in the G-buffer); as a solid RT object it shadowed
            // and darkened the lake bed's GI and reflections, and the phantom detector kept flipping it in and out (GI pops
            // at Va'ruun'kai, 21:07). Traced by nothing now, like a glow card.
            water = fam12 && material == 38u;  // 0.5.236: own mask 0x40 (was a glow card, 0x10)
            // 0.5.142: material family 13 is window glass (Neon storefront panes, the spaceport's glass roof: 16-triangle
            // panes in the lattice). Not tagged as glass before (the glass rule only reads family 0), so the roof panes
            // cast solid moon shadows and the phantom detector had to remove them, flickering, and taking thin real beams
            // with them. Mask 0x20: no shadow, GI or reflection ray hits a window; the glass pass still finds it with its
            // "anything in front" search (mask 0xEB).
            window = (AlphaTest & 2u) && type == 13u;
        }
    }

    // Rotation matrix of unit quaternion (x, y, z, w), same convention as the game's vertex shader.
    const float x = q.x, y = q.y, z = q.z, w = q.w;
    const float3 r0 = float3(1 - 2 * (y * y + z * z), 2 * (x * y - z * w), 2 * (x * z + y * w));
    const float3 r1 = float3(2 * (x * y + z * w), 1 - 2 * (x * x + z * z), 2 * (y * z - x * w));
    const float3 r2 = float3(2 * (x * z - y * w), 2 * (y * z + x * w), 1 - 2 * (x * x + y * y));

    // 0.2.2: only active instances get a descriptor, packed to the front. InstanceID keeps the record
    // index (the shadow and probe shaders read the game's records through it).
    // 0.5.66: every record whose origin is within 1.5 m of the camera (0.5.67: was 3 m, which filled the list with walls), for the Numpad . probe (the first-person gun still
    // showed in reflections in 0.5.65). 64 B at Counter + 64 + 64 i, at most 48: record, bones, mesh, packed
    // (flags | hit group << 8 | valid << 16 | drawn-skinned << 17 | glass << 18 | effect << 19), k, distance,
    // camera - origin (xyz), quaternion (xyzw).
    if (id < InstanceRecords && SkinRadius > 0.0f && all(isfinite(t)) && length(t - PerSceneRows[0].xyz) < 1.5f)
    {
        uint n;
        Counter.InterlockedAdd(16, 1u, n);
        if (n < 48u)
        {
            const uint o = 64 + n * 64;
            const uint drawnBit = (Lods.Load(id * 80 + 8) & 0x40000000u) != 0 ? 1u : 0u;
            Counter.Store4(o, uint4(id, Instances.Load(id * 96 + 4) >> 24, Lods.Load(id * 80 + 4),
                (flags & 0xFFu) | (hitGroup << 8) | ((valid ? 1u : 0u) << 16) | (drawnBit << 17) | ((glass ? 1u : 0u) << 18) |
                ((effect ? 1u : 0u) << 19)));
            const float3 rel = PerSceneRows[0].xyz - t;
            Counter.Store4(o + 16, asuint(float4(k, length(rel), rel.x, rel.y)));
            Counter.Store4(o + 32, asuint(float4(rel.z, q.x, q.y, q.z)));
            Counter.Store(o + 48, asuint(q.w));
        }
    }
    // 0.5.172 diagnostic: the watched record (the probe's last sun blocker): seen, accepted, mesh, hit group, BLAS,
    // size, flags, position and scale. The final ray mask is added below for accepted instances.
    const bool watched = (UseSolidBits >> 1) != 0u && id == (UseSolidBits >> 1) - 1u;
    if (watched)
    {
        Counter.Store4(kWatchOff, uint4(1u, valid ? 1u : 0u, watchMesh, hitGroup));
        Counter.Store4(kWatchOff + 16, uint4(blas.x, blas.y, asuint(k), flags));
        Counter.Store4(kWatchOff + 32, asuint(float4(t, s)));
    }
    if (!valid)
    {
        if ((AlphaTest & 32u) != 0u && rigidRec)
            JournalNote(id, t, k, 0u, why << 16);  // 0.5.205
        return;
    }
    // 0.5.132: hit group 3 = a giant rigid object (over 150 m across): the city's distant-detail blocks (a 512 m block
    // at round coordinates under Jemison, never drawn up close). Sun rays pass their back faces at any distance: up
    // close, our copy of such a block sits up to 0.4 m off the real floor and shadowed it in big curved patches.
    if (hitGroup == 0u && (k * 1.7320508f > 150.0f || terrain))  // 0.5.186: + ground tiles
        hitGroup = 3u;
    // 0.5.121: 0x10 = glowing card (traced by nothing: invisible in the game), 0x08 = family 7 screen (reflections, GI and
    // glass reflections only: no sun or lamp shadows).
    // 0.5.126: a glass-tagged object the game draws solid (Jemison Mercantile wall panel, material flags 0x12 like a window
    // pane) also gets the solid mask: reflection rays went through it and picked up the far hall or the game's cubemap.
    // It keeps the glass bit, so the glass pass goes on scoring it.
    // 0.5.225: or its material is known to be drawn solid (bit per family << 15 | material index after the record bits,
    // kept by GlassScoreUpdate): a new copy is solid from its first frame instead of turning solid a moment later.
    const uint mb = glass ? Lods.Load(id * 80) : 0u;  // entry 0's bucket, as the classification (0.5.221)
    const uint mkey = ((mb & 0x1Fu) << 15) | ((mb >> 13) & 0x7FFFu);
    const bool drawnSolid = glass && (UseSolidBits & 1u) != 0u && id < (1u << 19) &&
        ((((SolidBits.Load((id >> 5) * 4u) >> (id & 31u)) & 1u) != 0u) ||
         ((((SolidBits.Load((1u << 19) / 8u + (mkey >> 5) * 4u) >> (mkey & 31u)) & 1u) != 0u) &&
          (((SolidBits.Load((1u << 19) / 8u + 131072u + (id >> 5) * 4u) >> (id & 31u)) & 1u) == 0u)));  // 0.5.227: not a known see-through copy
    // 0.5.134: an object the game doesn't draw (phantom bit) gets mask 0x10: no shadow, reflection or GI ray traces it,
    // only the sun pass's phantom detector (mask 0x11), which clears the bit once the game draws it again.
    // 0.5.153: UsePhantomBits 2 = only family 12 objects (never-drawn panes in front of the Jemison window, materials 10,
    // 11 and 22: the floor reflected them lit white). Family 12 screens are drawn, so they keep their mask.
    // 0.5.227: and coarse ground tiles (terrain, 0.5.186). In a sunken plaza (Akila-like pillars, probes 20:47) a 32 m tile
    // ran up to 2.8 m above the real floor, which the game draws through another path: the camera met it in front of the
    // floor everywhere (visible 0, blocking 57-69 sun samples per probe grid), its front faces shadowed the floor in big
    // angular patches, and the floor's reflection rays hit it (HDR 0.08-0.10 vs the game's 0.6-0.7). The detector marks a
    // tile only where the camera keeps seeing it in front of what the game draws; tiles lying on the real ground stay.
    const bool phantom = (UsePhantomBits == 1u || (UsePhantomBits == 2u && (fam12 || terrain))) && (hitGroup == 0u || hitGroup == 3u) && id < (1u << 19) &&
                         ((PhantomBits.Load((id >> 5) * 4u) >> (id & 31u)) & 1u) != 0u;
    const uint mask = (AlphaTest & 2u) ? (effect ? 0x04u : water ? 0x40u : glowCard ? 0x10u : phantom ? 0x10u : window ? 0x20u : drawnSolid ? 0x03u : glass ? 0x02u : screen ? 0x08u : 0x01u) : 0xFFu;  // 0.2.44, 0.2.64 effects
    if ((AlphaTest & 32u) != 0u && rigidRec)
        JournalNote(id, t, k, jMesh + 1u, mask | (hitGroup << 8));  // 0.5.205: soak journal
    uint slot;
    Counter.InterlockedAdd(0, 1u, slot);
    if (slot >= Limit)
        return;  // over this frame's limit; the CPU raises it from the read-back count
    const uint o = slot * 64;
    Out.Store4(o + 0, asuint(float4(r0 * k, t.x)));
    Out.Store4(o + 16, asuint(float4(r1 * k, t.y)));
    Out.Store4(o + 32, asuint(float4(r2 * k, t.z)));
    if (glass && !effect && !glowCard)
        Counter.InterlockedAdd(4, 1u);
    // 0.5.101: breakdown of what stays in (the 0.5.100 size cut left 265k of 269k on the Neon walkways). Distance from
    // the camera to the origin (m): < 50, < 200, < 1000, more. Bounding radius k (m): < 0.5, < 2, < 10, more. Then
    // alpha-tested (any-hit), effect meshes and characters.
    {
        const float d = length(t - PerSceneRows[0].xyz);
        Counter.InterlockedAdd(d < 50.0f ? 20 : d < 200.0f ? 24 : d < 1000.0f ? 28 : 32, 1u);
        Counter.InterlockedAdd(k < 0.5f ? 36 : k < 2.0f ? 40 : k < 10.0f ? 44 : 48, 1u);
        if (flags & kForceNonOpaque)
            Counter.InterlockedAdd(52, 1u);
        if (effect || glowCard)
            Counter.InterlockedAdd(56, 1u);  // 0.5.121: + glowing cards
        if (hitGroup == 2u)
            Counter.InterlockedAdd(60, 1u);
        // 0.5.102: position to 1 cm, rotation to 1/1000. 0.5.201: diagnostics only (two hash inserts per instance).
        if ((AlphaTest & 8u) != 0u)
        {
        const int3 tp = int3(round(t * 100.0f));
        const int4 qp = int4(round(q * 1000.0f));
        uint h = Pcg(asuint(tp.x));
        h = Pcg(h ^ asuint(tp.y)); h = Pcg(h ^ asuint(tp.z));
        h = Pcg(h ^ asuint(qp.x)); h = Pcg(h ^ asuint(qp.y)); h = Pcg(h ^ asuint(qp.z)); h = Pcg(h ^ asuint(qp.w));
        h = Pcg(h ^ asuint(int(round(k * 1000.0f))));
        const bool samePlace = HashInsert(0u, h);
        const bool sameMesh = HashInsert(1u, Pcg(Pcg(h ^ blas.x) ^ blas.y));
        if (sameMesh)
            Counter.InterlockedAdd(kDupCounts, 1u);
        if (samePlace)
            Counter.InterlockedAdd(kDupCounts + 4u, 1u);
        }
    }
    if (hitGroup == 1u)
        Counter.InterlockedAdd(8, 1u);
    Out.Store(o + 48, (id & 0xFFFFFFu) | (mask << 24));  // InstanceID = record index | InstanceMask
    if (watched)
        Counter.Store4(kWatchOff + 48, uint4(mask, slot, hitGroup, 1u));  // 0.5.172
    Out.Store(o + 52, hitGroup | (flags << 24));          // hit group offset (0.2.67: 1 = player) | flags
    Out.Store2(o + 56, blas);
}
