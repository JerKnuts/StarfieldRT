// 0.5.206: see Overlay.h.

#include <SFSE/SFSE.h>  // CommonLibSF must come before any Windows headers

#include "Overlay.h"

#include <Windows.h>
#include <windowsx.h>

#include <algorithm>
#include <atomic>
#include <chrono>
#include <deque>
#include <format>
#include <map>
#include <mutex>
#include <thread>

namespace rt::overlay
{
    namespace
    {
        using Clock = std::chrono::steady_clock;

        Settings          g_set;
        LiveFn            g_live = nullptr;
        KeysFn            g_keys = nullptr;
        std::atomic<bool> g_started{ false };
        std::atomic<bool> g_running{ false };
        HWND              g_wnd = nullptr;
        bool              g_wantVisible = true;
        int               g_page = 0;  // 0 live, 1 keys & settings
        int               g_scroll[2]{};
        int               g_content[2]{};

        struct Item { Clock::time_point at; std::string time, tag, text; };
        std::mutex                         g_lock;
        std::deque<Item>                   g_items;
        std::map<std::string, std::string, std::less<>> g_states;

        constexpr int kTitleH = 30;
        constexpr int kPad = 10;
        HFONT g_font = nullptr, g_bold = nullptr, g_small = nullptr;

        const COLORREF kBg = RGB(14, 17, 23), kTitle = RGB(28, 33, 43), kText = RGB(222, 226, 232), kMuted = RGB(140, 150, 165),
                       kLine = RGB(45, 52, 66), kAccent = RGB(96, 165, 250), kTabOn = RGB(52, 64, 86);

        COLORREF TagColour(const std::string& tag)
        {
            if (tag == "POP") return RGB(248, 113, 113);
            if (tag == "FLICKER" || tag == "SHIMMER") return RGB(251, 191, 36);
            if (tag == "PROBE" || tag == "SWEEP") return RGB(167, 139, 250);
            if (tag == "HITCH") return RGB(251, 146, 60);
            if (tag == "GPU" || tag == "WARN") return RGB(239, 68, 68);
            if (tag == "RR") return RGB(52, 211, 153);
            if (tag == "LOAD") return RGB(148, 163, 184);
            if (tag == "MARK") return RGB(244, 114, 182);
            return kAccent;  // KEY and the rest
        }

        std::wstring Wide(std::string_view s)
        {
            if (s.empty()) return {};
            const int n = MultiByteToWideChar(CP_UTF8, 0, s.data(), static_cast<int>(s.size()), nullptr, 0);
            std::wstring w(static_cast<std::size_t>(n), L'\0');
            MultiByteToWideChar(CP_UTF8, 0, s.data(), static_cast<int>(s.size()), w.data(), n);
            return w;
        }

        // Draws text wrapped into [x, x + width) at y (scrolled); returns its height.
        int Text(HDC dc, int x, int y, int width, std::string_view s, COLORREF c, HFONT f, int clipTop, int clipBottom)
        {
            const std::wstring w = Wide(s);
            SelectObject(dc, f);
            RECT r{ x, 0, x + width, 0 };
            DrawTextW(dc, w.c_str(), static_cast<int>(w.size()), &r, DT_CALCRECT | DT_WORDBREAK | DT_NOPREFIX | DT_EDITCONTROL);
            const int h = r.bottom - r.top;
            if (y + h >= clipTop && y <= clipBottom) {
                RECT d{ x, y, x + width, y + h };
                SetTextColor(dc, c);
                DrawTextW(dc, w.c_str(), static_cast<int>(w.size()), &d, DT_WORDBREAK | DT_NOPREFIX | DT_EDITCONTROL);
            }
            return h;
        }

        void Fill(HDC dc, int x0, int y0, int x1, int y1, COLORREF c)
        {
            RECT r{ x0, y0, x1, y1 };
            HBRUSH b = CreateSolidBrush(c);
            FillRect(dc, &r, b);
            DeleteObject(b);
        }

        RECT TabRect(int i) { return RECT{ 8 + i * 150, 4, 8 + i * 150 + 142, kTitleH - 3 }; }

        void Paint(HWND wnd, HDC target)
        {
            RECT cr{};
            GetClientRect(wnd, &cr);
            const int W = cr.right, H = cr.bottom;
            HDC dc = CreateCompatibleDC(target);
            HBITMAP bmp = CreateCompatibleBitmap(target, W, H);
            HGDIOBJ oldBmp = SelectObject(dc, bmp);
            SetBkMode(dc, TRANSPARENT);
            Fill(dc, 0, 0, W, H, kBg);

            // title bar with tabs
            Fill(dc, 0, 0, W, kTitleH, kTitle);
            static const char* const kTabs[2] = { "Live", "Keys & settings" };
            for (int i = 0; i < 2; ++i) {
                const RECT t = TabRect(i);
                if (i == g_page) Fill(dc, t.left, t.top, t.right, t.bottom, kTabOn);
                SelectObject(dc, i == g_page ? g_bold : g_font);
                SetTextColor(dc, i == g_page ? kText : kMuted);
                const std::wstring w = Wide(kTabs[i]);
                RECT tr = t;
                DrawTextW(dc, w.c_str(), -1, &tr, DT_CENTER | DT_VCENTER | DT_SINGLELINE | DT_NOPREFIX);
            }
            {
                SelectObject(dc, g_small);
                SetTextColor(dc, kMuted);
                const std::wstring key = g_set.key >= VK_F1 && g_set.key <= VK_F24 ? std::format(L"F{}", g_set.key - VK_F1 + 1) : std::wstring(L"the overlay key");
                const std::wstring hint = std::format(L"{} hide  |  Ctrl+{} page", key, key);
                RECT hr{ 8 + 2 * 150, 0, W - 8, kTitleH };
                DrawTextW(dc, hint.c_str(), -1, &hr, DT_RIGHT | DT_VCENTER | DT_SINGLELINE | DT_NOPREFIX | DT_END_ELLIPSIS);
            }

            const int top = kTitleH + 4, bottom = H - 4;
            HRGN clip = CreateRectRgn(0, top, W, bottom);
            SelectClipRgn(dc, clip);
            int y = top + kPad - g_scroll[g_page];
            const int x = kPad, width = W - 2 * kPad - 8;

            if (g_page == 0) {
                const auto rows = g_live ? g_live() : std::vector<std::pair<std::string, std::string>>{};
                const int labelW = 120;
                for (const auto& [k, v] : rows) {
                    if (k.empty() && v.empty()) { y += 6; continue; }
                    const int h1 = Text(dc, x, y, labelW, k, kMuted, g_font, top, bottom);
                    const int h2 = Text(dc, x + labelW, y, width - labelW, v, kText, g_font, top, bottom);
                    y += (std::max)(h1, h2) + 2;
                }
                y += 8;
                Fill(dc, x, y, x + width, y + 1, kLine);
                y += 8;
                y += Text(dc, x, y, width, "Found and notifications (newest first)", kText, g_bold, top, bottom) + 6;
                std::vector<Item> items;
                {
                    std::lock_guard lock(g_lock);
                    items.assign(g_items.rbegin(), g_items.rend());
                }
                const auto now = Clock::now();
                if (items.empty()) y += Text(dc, x, y, width, "Nothing yet.", kMuted, g_font, top, bottom);
                for (const auto& it : items) {
                    const bool fresh = now - it.at < std::chrono::seconds(5);
                    if (fresh) Fill(dc, x - 4, y - 1, x - 1, y + 16, TagColour(it.tag));
                    Text(dc, x, y, 62, it.time, kMuted, g_small, top, bottom);
                    Text(dc, x + 62, y, 70, it.tag, TagColour(it.tag), g_bold, top, bottom);
                    const int h = Text(dc, x + 134, y, width - 134, it.text, fresh ? kText : RGB(200, 205, 212), g_font, top, bottom);
                    y += (std::max)(h, 16) + 4;
                }
            } else {
                const auto rows = g_keys ? g_keys() : std::vector<Row>{};
                const int keyW = 120, whatW = (width - keyW) * 48 / 100;
                for (const auto& r : rows) {
                    if (r.header) {
                        y += 6;
                        y += Text(dc, x, y, width, r.what, kAccent, g_bold, top, bottom) + 2;
                        Fill(dc, x, y, x + width, y + 1, kLine);
                        y += 4;
                        continue;
                    }
                    const int h1 = Text(dc, x, y, keyW - 6, r.key, kText, g_bold, top, bottom);
                    const int h2 = Text(dc, x + keyW, y, whatW - 8, r.what, kMuted, g_font, top, bottom);
                    const int h3 = Text(dc, x + keyW + whatW, y, width - keyW - whatW, r.state, kText, g_font, top, bottom);
                    y += (std::max)({ h1, h2, h3 }) + 3;
                }
            }
            g_content[g_page] = y + g_scroll[g_page] - top + kPad;
            SelectClipRgn(dc, nullptr);
            DeleteObject(clip);

            // scroll bar
            const int view = bottom - top;
            if (g_content[g_page] > view) {
                const int barH = (std::max)(24, view * view / g_content[g_page]);
                const int barY = top + (view - barH) * g_scroll[g_page] / (std::max)(1, g_content[g_page] - view);
                Fill(dc, W - 6, barY, W - 2, barY + barH, kLine);
            }
            // resize grip
            Fill(dc, W - 12, H - 3, W - 2, H - 2, kLine);
            Fill(dc, W - 3, H - 12, W - 2, H - 2, kLine);

            BitBlt(target, 0, 0, W, H, dc, 0, 0, SRCCOPY);
            SelectObject(dc, oldBmp);
            DeleteObject(bmp);
            DeleteDC(dc);
        }

        void ClampScroll(HWND wnd)
        {
            RECT cr{};
            GetClientRect(wnd, &cr);
            const int view = cr.bottom - kTitleH - 8;
            g_scroll[g_page] = std::clamp(g_scroll[g_page], 0, (std::max)(0, g_content[g_page] - view));
        }

        void SaveRect(HWND wnd)
        {
            if (g_set.ini.empty()) return;
            RECT r{};
            GetWindowRect(wnd, &r);
            const auto put = [](const wchar_t* k, long v) {
                WritePrivateProfileStringW(L"Overlay", k, std::to_wstring(v).c_str(), g_set.ini.c_str());
            };
            put(L"iOverlayX", r.left);
            put(L"iOverlayY", r.top);
            put(L"iOverlayWidth", r.right - r.left);
            put(L"iOverlayHeight", r.bottom - r.top);
        }

        bool GameIsForeground()
        {
            DWORD pid = 0;
            GetWindowThreadProcessId(GetForegroundWindow(), &pid);
            return pid == GetCurrentProcessId();
        }

        LRESULT CALLBACK WndProc(HWND wnd, UINT msg, WPARAM wp, LPARAM lp)
        {
            switch (msg) {
            case WM_MOUSEACTIVATE:
                return MA_NOACTIVATE;  // never take focus (or the mouse) from the game
            case WM_NCHITTEST: {
                POINT p{ GET_X_LPARAM(lp), GET_Y_LPARAM(lp) };
                ScreenToClient(wnd, &p);
                RECT cr{};
                GetClientRect(wnd, &cr);
                if (p.x >= cr.right - 14 && p.y >= cr.bottom - 14) return HTBOTTOMRIGHT;
                if (p.y < kTitleH) {
                    for (int i = 0; i < 2; ++i) {
                        const RECT t = TabRect(i);
                        if (PtInRect(&t, p)) return HTCLIENT;
                    }
                    return HTCAPTION;
                }
                return HTCLIENT;
            }
            case WM_LBUTTONDOWN: {
                const POINT p{ GET_X_LPARAM(lp), GET_Y_LPARAM(lp) };
                for (int i = 0; i < 2; ++i) {
                    const RECT t = TabRect(i);
                    if (PtInRect(&t, p)) { g_page = i; InvalidateRect(wnd, nullptr, FALSE); }
                }
                return 0;
            }
            case WM_MOUSEWHEEL:
                g_scroll[g_page] -= GET_WHEEL_DELTA_WPARAM(wp) / 120 * 60;
                ClampScroll(wnd);
                InvalidateRect(wnd, nullptr, FALSE);
                return 0;
            case WM_GETMINMAXINFO: {
                auto* mm = reinterpret_cast<MINMAXINFO*>(lp);
                mm->ptMinTrackSize = { 360, 240 };
                return 0;
            }
            case WM_EXITSIZEMOVE:
                SaveRect(wnd);
                return 0;
            case WM_SIZE:
                InvalidateRect(wnd, nullptr, FALSE);
                return 0;
            case WM_ERASEBKGND:
                return 1;
            case WM_PAINT: {
                PAINTSTRUCT ps;
                HDC dc = BeginPaint(wnd, &ps);
                Paint(wnd, dc);
                EndPaint(wnd, &ps);
                return 0;
            }
            case WM_TIMER: {
                // the toggle key (only while the game has focus), auto-hide while another program is in front
                static bool wasDown = false;
                const bool down = g_set.key && (GetAsyncKeyState(g_set.key) & 0x8000) != 0;
                const bool game = GameIsForeground();
                if (down && !wasDown && game) {
                    if (GetAsyncKeyState(VK_CONTROL) & 0x8000) {
                        g_page = (g_page + 1) % 2;
                        g_wantVisible = true;
                    } else {
                        g_wantVisible = !g_wantVisible;
                    }
                }
                wasDown = down;
                const bool show = g_wantVisible && (game || !g_set.hideWhenGameInactive);
                if (show != (IsWindowVisible(wnd) != FALSE)) ShowWindow(wnd, show ? SW_SHOWNOACTIVATE : SW_HIDE);
                static int tick = 0;
                if (show && ++tick % 5 == 0) InvalidateRect(wnd, nullptr, FALSE);  // repaint 4 times a second
                return 0;
            }
            case WM_DESTROY:
                PostQuitMessage(0);
                return 0;
            }
            return DefWindowProcW(wnd, msg, wp, lp);
        }

        void Thread()
        {
            HMODULE self = nullptr;
            GetModuleHandleExW(GET_MODULE_HANDLE_EX_FLAG_FROM_ADDRESS | GET_MODULE_HANDLE_EX_FLAG_UNCHANGED_REFCOUNT,
                reinterpret_cast<LPCWSTR>(&WndProc), &self);
            WNDCLASSEXW wc{ sizeof(wc) };
            wc.lpfnWndProc = WndProc;
            wc.hInstance = self;
            wc.hCursor = LoadCursorW(nullptr, MAKEINTRESOURCEW(32512));  // IDC_ARROW
            wc.lpszClassName = L"StarfieldRTOverlay";
            RegisterClassExW(&wc);
            g_font = CreateFontW(-14, 0, 0, 0, FW_NORMAL, 0, 0, 0, DEFAULT_CHARSET, 0, 0, CLEARTYPE_QUALITY, 0, L"Segoe UI");
            g_bold = CreateFontW(-14, 0, 0, 0, FW_SEMIBOLD, 0, 0, 0, DEFAULT_CHARSET, 0, 0, CLEARTYPE_QUALITY, 0, L"Segoe UI");
            g_small = CreateFontW(-12, 0, 0, 0, FW_NORMAL, 0, 0, 0, DEFAULT_CHARSET, 0, 0, CLEARTYPE_QUALITY, 0, L"Consolas");
            int x = g_set.x, y = g_set.y, w = (std::max)(g_set.w, 360), h = (std::max)(g_set.h, 240);
            HWND fg = GetForegroundWindow();
            HMONITOR mon = GameIsForeground() && fg ? MonitorFromWindow(fg, MONITOR_DEFAULTTOPRIMARY) : MonitorFromPoint({ 0, 0 }, MONITOR_DEFAULTTOPRIMARY);
            MONITORINFO mi{ sizeof(mi) };
            GetMonitorInfoW(mon, &mi);
            if (x < -30000 || y < -30000 || x == -1 || y == -1) {
                x = mi.rcWork.right - w - 24;
                y = mi.rcWork.top + 24;
            }
            h = (std::min)(h, static_cast<int>(mi.rcWork.bottom - mi.rcWork.top));
            g_wnd = CreateWindowExW(WS_EX_TOPMOST | WS_EX_LAYERED | WS_EX_TOOLWINDOW | WS_EX_NOACTIVATE, wc.lpszClassName, L"Starfield RT overlay",
                WS_POPUP, x, y, w, h, nullptr, nullptr, self, nullptr);
            if (!g_wnd) {
                REX::WARN("Starfield RT: [overlay] window could not be created ({})", GetLastError());
                return;
            }
            SetLayeredWindowAttributes(g_wnd, 0, static_cast<BYTE>(std::clamp(g_set.opacity, 0.2f, 1.0f) * 255.0f), LWA_ALPHA);
            g_wantVisible = g_set.startVisible;
            SetTimer(g_wnd, 1, 50, nullptr);
            g_running = true;
            REX::INFO("Starfield RT: [overlay] window open at ({}, {}) {}x{}; key {:#x} shows/hides it, Ctrl+key switches pages", x, y, w, h, g_set.key);
            MSG m;
            while (GetMessageW(&m, nullptr, 0, 0) > 0) {
                TranslateMessage(&m);
                DispatchMessageW(&m);
            }
            g_running = false;
        }
    }

    void Start(const Settings& s, LiveFn live, KeysFn keys)
    {
        if (!s.enabled || g_started.exchange(true)) return;
        g_set = s;
        g_live = live;
        g_keys = keys;
        std::thread(Thread).detach();
    }

    bool Running() { return g_running.load(); }

    void Notify(std::string_view tag, std::string_view text)
    {
        SYSTEMTIME st{};
        GetLocalTime(&st);
        std::lock_guard lock(g_lock);
        g_items.push_back({ Clock::now(), std::format("{:02}:{:02}:{:02}", st.wHour, st.wMinute, st.wSecond), std::string(tag),
            std::string(text.substr(0, 600)) });
        while (g_items.size() > 300) g_items.pop_front();
    }

    void NoteState(std::string_view what, std::string_view state)
    {
        std::lock_guard lock(g_lock);
        g_states[std::string(what)] = std::string(state);
    }

    std::string LastState(std::string_view what)
    {
        std::lock_guard lock(g_lock);
        const auto it = g_states.find(what);
        return it == g_states.end() ? std::string() : it->second;
    }
}
