#pragma once
// 0.5.205: soak monitor. With [Soak] bSoakMonitor=1 the plugin writes a second log, "Soak <start time>.log" in
// SFSE\Logs\Starfield RT Logs\, read by tools\soak_report.py after a long play session. Tags:
//   HB        once a second: frame times, plugin GPU and CPU time per pass, scene/BLAS counts, character slots, scene
//             changes, detections, VRAM/RAM, RR/DLSS/FG, effect modes, menu/focus, camera.
//   POP / FLICKER / SHIMMER
//             the sun-shadow watcher (48 x 27 tiles of the RT sun mask, every frame).
//   RPOP / RFLICK, GIPOP / GIFLICK, LPOP / LFLICK (0.5.208)
//             the same watcher on the RT reflection output, the GI output and the lamp lighting (from the thumbnails).
//             0.5.208: frames are lined up for camera turns (the previous frame is reprojected), so events count while
//             turning and walking, not only standing still.
//   CHANGE / CHURN
//             the scene journal (objects within 60 m that joined/left the RT scene, switched mesh, changed mask or group).
//   CHAR      (0.5.208) a character's shadow copy exploded (spans far more than usual), collapsed, or has broken vertices.
//   PICTURE   (0.5.208) a picture of an event (before, at, after; the area boxed) saved next to the log.
//   PROBE / SWEEP, HITCH (with the plugin's CPU time that frame), LOAD, RR, KEY, GPU, MARK,
//   PLACE / MENU / FOCUS (0.5.208) where you are (location and cell), menus open, the game in front or not,
//   SETTINGS  (0.5.208) every ini setting at start, and quality changes.

#include <cstddef>
#include <cstdint>
#include <filesystem>
#include <string>
#include <string_view>

namespace rt::soak
{
    struct Settings
    {
        bool  enabled = false;
        int   sweepSeconds = 10;     // [Soak] iSoakSweepSeconds: probe grid sweep interval (0 = off)
        int   probeGapSeconds = 3;   // [Soak] iSoakProbeGapSeconds: at least this long between auto probes of pops
        float popStep = 0.20f;       // [Soak] fSoakPopStep: tile shadow change (0..1 of the tile) that counts as a pop
        float lightStep = 1.0f;      // [Soak] fSoakLightStep (0.5.208): light change in stops (1 = twice / half as bright)
        int   pictureGapSeconds = 2; // [Soak] iSoakPictureGapSeconds (0.5.208): at least this long between event pictures (-1 = none)
        int   maxPictures = 400;     // [Soak] iSoakMaxPictures (0.5.208)
        bool  thumbnails = true;     // [Soak] bSoakThumbnails (0.5.209): the per-frame picture pass (pictures + light watcher)
        bool  characterSizes = true; // [Soak] bSoakCharacterSizes (0.5.209): character copy size checks in the skinning pass
        bool  gameState = true;      // [Soak] bSoakGameState (0.5.209): place and menu polling on the game's main thread
    };

    void Init(const std::filesystem::path& logDir, const Settings& s, const std::wstring& ini);
    bool Enabled();
    void Shutdown();
    std::uint64_t CurrentFrame();  // 0.5.208: the frame number of the last FrameTick
    const Settings& GetSettings();  // 0.5.209

    void Line(std::string_view tag, std::string_view text);
    void Event(std::string_view tag, std::string_view text);

    // Once per frame on the render thread (DeferredComposite). vramUsed/vramBudget in bytes (0 = unknown).
    void FrameTick(std::uint64_t frame, std::uint64_t vramUsed, std::uint64_t vramBudget);

    // Main-view camera of a frame: position and the PerScene rows 13, 14 and 16 (xyz): a screen point (x, y in -1..1,
    // y up) looks along x * right + y * up + forward. 0.5.208: used to line frames up for camera turns.
    void NoteCamera(std::uint64_t frame, const float pos[3], const float right[3], const float up[3], const float fwd[3]);

    struct SceneStats
    {
        std::uint32_t instances = 0, near50 = 0, mid200 = 0, sizeCulled = 0, glass = 0, characters = 0;
        std::uint64_t blasLive = 0, blasBytes = 0, blasBuiltTotal = 0, blasFailedTotal = 0, blasQueued = 0;
    };
    void NoteScene(const SceneStats& s);

    enum ChangeKind : std::uint32_t { kAppear = 1, kVanish = 2, kMesh = 3, kMask = 4, kGroup = 5, kChangeKinds = 6 };
    struct Change
    {
        std::uint32_t record = 0, kind = 0, why = 0, prevWhy = 0, family = 0, material = 0;
        std::uint32_t oldMesh = 0, newMesh = 0;
        std::uint32_t oldMask = 0, newMask = 0, oldGroup = 0, newGroup = 0;
        float         dist = 0, radius = 0, rel[3]{};
    };
    void NoteChanges(std::uint64_t frame, const Change* c, std::uint32_t n, const std::uint32_t totals[kChangeKinds]);

    enum Counter : std::uint32_t
    {
        kGpuSkip = 0, kDarkFrame, kCharGain, kCharHandover, kCharDrop, kCharMesh, kCharBad, kCharAlloc, kCounterCount
    };
    void Count(Counter c, std::uint32_t n = 1);
    void CharEvent(Counter c, float dist, std::uint32_t instance = ~0u, std::uint32_t oldMesh = 0, std::uint32_t newMesh = 0);  // 0.5.210: + who
    void CharsNow(std::uint32_t candidates, std::uint32_t active, std::uint32_t slots, std::uint32_t over);

    enum GpuChannel : std::uint32_t
    {
        kGpuBlas = 0, kGpuTlas, kGpuSun, kGpuSoft, kGpuReflections, kGpuGi, kGpuLamps, kGpuGlass, kGpuCapture, kGpuGuides, kGpuChannels
    };
    void GpuMs(GpuChannel ch, double ms);

    // 0.5.208: the plugin's CPU time per section, for the heartbeat and hitches. CpuScope times a block.
    enum CpuSection : std::uint32_t { kCpuScene = 0, kCpuSkin, kCpuTlas, kCpuSun, kCpuRefl, kCpuGi, kCpuLamps, kCpuGlass, kCpuSoak, kCpuSections };
    void CpuMs(CpuSection s, double ms);
    class CpuScope
    {
    public:
        explicit CpuScope(CpuSection s);
        ~CpuScope();
        CpuScope(const CpuScope&) = delete;
        CpuScope& operator=(const CpuScope&) = delete;
    private:
        CpuSection   m_s;
        std::int64_t m_t0 = 0;
    };

    constexpr int kTilesX = 48, kTilesY = 27;
    constexpr int kFineW = 192, kFineH = 108;  // 0.5.208: the sun mask at 4 x 4 cells per tile
    // The RT sun mask of a frame, kFineW x kFineH, lit fraction 0..255.
    void NoteShadowFine(std::uint64_t frame, const std::uint8_t* fine);

    // 0.5.208: a frame's thumbnail (SoakThumb.hlsl, 12 B per pixel: final R11G11B10, reflection | GI luminance halves,
    // lamp luminance half). flags: bit 0 reflections, bit 1 GI, bit 2 lamps valid. srcW/srcH: the frame's render size.
    void NoteThumb(std::uint64_t frame, const std::uint8_t* data, int tw, int th, int srcW, int srcH, std::uint32_t flags);

    // 0.5.208: a character shadow copy's object-space size this frame (from SkinVertices.hlsl).
    void NoteCharacterBounds(std::uint64_t frame, std::uint32_t instance, std::uint32_t mesh, std::uint32_t slot, float dist,
        const float ext[3], std::uint32_t nonFinite);

    // 0.5.208: where the player is and which menus are open (read on the game's main thread).
    struct GameState
    {
        std::string location, cell;
        bool        interior = false;
        std::string menus;  // open menus, comma separated ("" = none)
    };
    void NoteGameState(const GameState& g);

    // 0.5.208: every ini setting into the log (at start), or one line about a change.
    void SettingsSnapshot(std::string_view why);

    enum ProbeKind : std::uint32_t { kProbeUser = 0, kProbePop = 1, kProbeSweep = 2, kProbeMark = 3 };
    struct ProbeRequest { float u = 0.5f, v = 0.5f; std::uint32_t kind = 0, id = 0; };
    bool TakeProbeRequest(ProbeRequest& out);
    void OnProbeResult(const ProbeRequest& req, const std::uint8_t* data, std::size_t sampleBytes, std::uint32_t gridX, std::uint32_t gridY);

    void UserMark();

    double GpuMsRecent(GpuChannel ch);
    struct Summary
    {
        bool          on = false;
        std::uint64_t pops = 0, flickers = 0, shimmers = 0, hitches = 0, probes = 0, lightEvents = 0, charAnomalies = 0, pictures = 0;
        SceneStats    scene{};
        std::uint32_t charActive = 0, charSlots = 0, charCands = 0, charOver = 0;
        std::string   file, place;
    };
    Summary GetSummary();
    std::string PluginVersion();
}
