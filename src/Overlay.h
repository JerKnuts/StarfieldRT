#pragma once
// 0.5.206: the Starfield RT overlay. A separate always-on-top, see-through window the plugin opens over the game (on its
// own thread, plain Win32/GDI: it never touches the game's rendering or present path). Two pages:
//   Live            RT on/off, quality, fps, frame time, VRAM, RAM, the plugin's GPU time per pass, DLSS/RR/FG, scene and
//                   soak-monitor numbers, then everything found and every notification, newest first.
//   Keys & settings every hotkey with what it does and its current state.
// [Overlay] bOverlay, iOverlayKey (F7: show/hide; Ctrl+key: next page), fOverlayOpacity, bOverlayStartVisible, the window
// rectangle (saved when you move or resize it). It never takes focus from the game; drag its title bar to move it, its
// bottom-right corner to resize, click the tabs, scroll with the mouse wheel. Needs the game in borderless or windowed mode.

#include <cstdint>
#include <string>
#include <string_view>
#include <utility>
#include <vector>

namespace rt::overlay
{
    struct Settings
    {
        bool         enabled = true;
        int          key = 0x76;  // VK_F7
        float        opacity = 0.88f;
        bool         startVisible = true;
        bool         hideWhenGameInactive = true;
        int          x = -1, y = -1, w = 620, h = 820;  // -1 = top right of the game's monitor
        std::wstring ini;  // where the window rectangle is saved
    };

    struct Row
    {
        std::string key, what, state;
        bool        header = false;  // a group title spanning the row
    };

    using LiveFn = std::vector<std::pair<std::string, std::string>> (*)();
    using KeysFn = std::vector<Row> (*)();

    // Opens the window (once). The callbacks run on the overlay thread a few times a second.
    void Start(const Settings& s, LiveFn live, KeysFn keys);
    bool Running();

    // A line in the found/notification list (tag: KEY, POP, FLICKER, SHIMMER, PROBE, SWEEP, HITCH, GPU, RR, LOAD, MARK, WARN...).
    void Notify(std::string_view tag, std::string_view text);
    // The last state announced for a toggle (from the on-screen message), for the keys page.
    void NoteState(std::string_view what, std::string_view state);
    std::string LastState(std::string_view what);
}
