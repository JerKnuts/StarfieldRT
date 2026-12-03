set_xmakever("3.0.0")
set_project("Starlight")
set_version("0.5.264")
set_arch("x64")
set_languages("c++23")
add_rules("mode.release")
includes("external/commonlibsf")

target("Starlight")
    add_rules("commonlibsf.plugin", {
        name = "Starlight",
        author = "JerKnuts",
        description = "Ray-traced shadows, reflections, lamps and GI with DLSS Ray Reconstruction"
    })
    add_files("src/*.cpp")
    add_includedirs("external/streamline/include")  -- 0.4.11: NVIDIA Streamline SDK 2.14.16 headers (no linking)
    add_syslinks("d3d12", "dxgi", "dxguid", "version", "gdi32", "user32")  -- 0.5.206: + overlay window
