# 調査: Rosetta 縮小後に x86 Windows ゲームを動かす道（GLM 5.3、2026-11-17）

> 注意: 出力が 1b 節の途中で途切れている（2〜4 節は未取得）。以下は原文（英語）。

---

All research complete — no files were written, nothing committed. Here is the report.

A note on conflicting Apple statements: one Apple dev-news item (Sept 9, 2026, per MacObserver, 2026-09-13) says "macOS 26 is the final release supporting Intel Mac computers and Rosetta" — that line concerns Intel *hardware*. For Rosetta on Apple silicon, Apple's own support page and Sept 1 dev news are consistent: full Rosetta through macOS 27 (Golden Gate, released 2026-09-14), games-only subset from macOS 28 (expected fall 2027).

---

# x86 Windows games on Apple Silicon after Rosetta — research report (2026-11-17)

**Baseline:** macOS 27 is the last release with general-purpose Rosetta 2. From macOS 28, "Rosetta functionality will be available only for certain older, unmaintained games that rely on Intel-based frameworks."
- Apple Developer News, 2026-09-01: https://developer.apple.com/news/?id=w5ngl9k2
- Apple support HT102527, 2026-09-21: https://support.apple.com/en-us/102527
- Apple's WWDC25 wording (via MacRumors, 2025-06-10): https://www.macrumors.com/2025/06/10/apple-to-phase-out-rosetta-2/

---

## 1a. Host-side: GPTK/D3DMetal and CrossOver today

**Verdict:** Today's system (GPTK, CrossOver 26.x, Whisky-style setups) is an x86_64 Wine process under Rosetta 2 with Apple's closed D3DMetal translating D3D11/12 to Metal. D3DMetal is x86_64-only Mach-O, so *the entire Wine process must run under Rosetta* — this is not a performance choice but a hard architectural dependency. CodeWeavers has an announced, funded, preview-stage escape hatch: native ARM64 CrossOver with FEX for x86 emulation, landing in CrossOver 27 (early 2027). Apple itself is reported to have contributed the macOS changes that made native ARM64 Wine possible (KUSER_SHARED_DATA at 0x7ffe0000, x18 preservation).

**Evidence:**
- GPTK evaluation environment architecture (PE shims `d3d10/11/12.dll`, `dxgi.dll`, `libd3dshared.dylib`; x86_64-only): https://github.com/Benehiko/protium/blob/main/docs/d3dmetal.md (2026); same conclusion in https://github.com/playportdev/playport/blob/main/docs/evidence/2026-09-26-d3d-backends.md (2026-09-26): "D3DMetal is a closed macOS framework that ships as x86_64 only, and its licence covers evaluation, not redistribution."
- GPTK 2.1 README: "The evaluation environment for Windows games runs under Rosetta 2. Ensure that Rosetta 2 is installed": https://gist.github.com/lynkos/3999f629560219a81d4e2c083a4bf5b1
- GPTK 4 (WWDC26, June 2026): evaluation environment gains Metal 4; still evaluation-only, Apple-silicon + Rosetta: https://developer.apple.com/games/game-porting-toolkit/ ; Endfield_FineWine notes (2026-11): "Apple Silicon only; Rosetta 2 required": https://github.com/stoicswe/Endfield_FineWine/blob/main/docs/graphics-performance.md
- UTM's Triton writeup (2026-07-24): "since D3DMetal only has an x86_64 slice... we have to run the entire virgl_render_server process in Rosetta. Even then it still outperforms DXMT running on native ARM64"; also documents that CrossOver bundles D3DMetal under a special agreement with Apple while the licence otherwise forbids it: https://blog.getutm.app/2026/introducing-triton-directx-11-driver-for-qemu
- CrossOver 26 graphics options (D3DMetal/DXMT/DXVK/wined3d per-game DB): https://support.codeweavers.com/en_US/advanced-settings-in-crossover-mac-26
- CrossOver 27 plan: Apple-silicon-only, 32-bit bottles dropped, ARM64 native build "will run without Rosetta 2": https://www.codeweavers.com/blog/mjohnson/2026/6/11/whats-in-and-out-for-crossover-27 (2026-06-11)
- First ARM64 CrossOver Preview: https://www.codeweavers.com/blog/mjohnson/2026/7/31/crossover-preview-the-right-to-bear-arm64-on-mac (2026-07-31). Known limits at preview time: no D3DMetal/DX12, launchers broken, ARM64 DXMT included and recommended; ARM64 slice needs macOS 26.5+; all limits "resolved in time for CrossOver 27 early next year". Milestones: Linux ARM64+FEX Nov 2025; custom macOS-compatible FEX July 2026.
- PortJump (CodeWeavers' commercialization arm) explicitly commits to the post-Rosetta plan: "How are we emulating Intel code without Rosetta? Wine 10 included full support for ARM64EC... We then integrated the FEX emulator into CrossOver": https://www.codeweavers.com/blog/orudge/2026/6/19/portjump-update-upcoming-changes-to-macos-support-for-intel-based-applications (2026-06-19)
- Wine 10.0 release notes (2025-01-21): ARM64EC fully supported; x86-64 emulation interface with pluggable library via `HKLM\Software\Microsoft\Wow64\amd64`; "The FEX emulator implements this interface when built as ARM64EC": https://gitlab.winehq.org/wine/wine/-/releases/wine-10.0
- Wine 11 on macOS was still x86_64-under-Rosetta: https://www.theregister.com/software/2026/01/15/wine-11-runs-windows-apps-in-linux-macos-better-than-ever/ (2026-01-15); but by 2026-08-07 CodeWeavers' Brendan Shanks announced on wine-devel: "all the pieces are now present in macOS to natively run ARM64 Wine. Thanks to all the teams at Apple and CodeWeavers": https://list.winehq.org/hyperkitty/list/wine-devel@winehq.org/thread/CKG5CEN2BE5VRXZ7O7NX4YUSBH3247WH (the fix follows bug 58567, 2025-08, which listed the Apple-side blockers: https://list.winehq.org/hyperkitty/list/wine-bugs@list.winehq.org/thread/AIEGB45LZWRUP7UAVUWQPPRXFVZU5I7L)

**Implications for Intersect Desktop:**
- The post-Rosetta host path is real and commercially backed; the winning architecture is already decided: **native ARM64 Wine + FEX ARM64EC/WoW64 in-process + a Metal-native D3D layer (DXMT; D3DMetal cannot be part of it)**.
- Apple's "subset of Rosetta for older unmaintained games" reads as if designed to keep GPTK/D3DMetal-style stacks alive — but Apple has never named D3DMetal/GPTK as covered. **Unverified.** Do not build a roadmap that assumes GPTK survives macOS 28.
- D3DMetal ironically outperforms native DXMT today (UTM's benchmark) — losing it to Rosetta EOL is a probable performance regression for the Mac gaming ecosystem that DXMT must claw back.

## 1b. Native ARM64 Wine on macOS with in-process x86 emulation (WoW64 / ARM64EC, FEX): status on macOS specifically

**Verdict:** This is now demonstrably working on macOS and is the center of gravity of the post-Rosetta ecosystem. Who ships it: **CodeWeavers** (CrossOver Preview ARM64, universal builds, custom macOS FEX — July 2026 onward; CrossOver 27 in early 2027) and third parties — notably **MetalSharp-Wine** (native arm64 Wine 11.20 + FEX-2610 fork + "Mullion" DXMT fork + optional DXVK-on-MoltenVK, signed with the needed entitlements, 99.995% conformance, real games running, e.g. Hollow Knight: Silksong at 144 fps), and community builds (athei/wine-build on M5 Max/macOS 27, wine-11.20 + FEX macos-patched, 2026-10). **box64/box32 does not run on macOS at all** — it targets Linux (ARM64/RV64/LoongArch) and Android; its 2024 "16K page for Apple Silicon" work was for Asahi *Linux*, not macOS. So on macOS the only in-process model is Wine's WoW64/ARM64EC + FEX. D3D games: D3D9/10/11 yes (DXMT lane is the workhorse; DXVK→MoltenVK as opt-in lane; CrossOver's Nov 2026 preview even runs the online Unity game Endfield via Vulkan→MoltenVK with no Rosetta); D3D12 still experimental in third-party stacks (MetalSharp's vkd3d-proton + Apple's Metal Shader Converter bridge; CrossOver's ARM64 DX12 "coming soon").

**Evidence:**
- CrossOver Preview ARM64 announced 2026-07-31 (above); real-game testing on the ARM64/FEX build: https://blendlogic.com/posts/crossover-arm64-fex-mac-gaming.html (2026-08) — "already matches Apple's own translator, and in one game it beat it outright"; Endfield on ARM64 preview 20261111 without Rosetta: https://github.com/stoicswe/Endfield_FineWine/blob/main/docs/graphics-performance.md (2026-11-11, also documents that D3DMetal is unavailable on ARM bottles and DXMT stalls on that title).
- MetalSharp-Wine status (extensive, with conformance numbers, graphics backends, entitlements, and explicit Mac constraints): https://github.com/metalsharp/MetalSharp-Wine/blob/main/docs/STATUS.md (updated 2026-10-23). Companion conformance issue: https://github.com/athei/wine-build/issues/12 (2026-10-16/23, M5 Max, macOS 27.0.1).
- Madeira (same architecture on iOS — FEX + Wine ARM64EC + DXMT + custom D3D12 via Metal Shader Converter, GPL-3.0 research project, real AAA titles at low fps): https://github.com/willfaust/madeira ; coverage: https://www.notebookcheck.net/Developer-shows-off-Red-Dead-Redemption-2-GTA-V-Fallout-4-and-other-AAA-PC-games-running-natively-on-iPhone-18-Pro.1405762.0.html (2026). Madeira's own analysis reportedly "ruled out a Linux VM or full-system emulation as far too slow": https://github.com/playportdev/playport/blob/main/docs/research/2026-09-26-d3d-backends.md (2026-09-26).
- FEX official WoW64/ARM64EC packaging for Wine (Linux first, 2025-01-07): https://fex-emu.com/FEX-2501 ; FEX wiki ARM64EC: https://wiki.fex-emu.com/index.php/Development:ARM64EC ("native ARM64 variants can be used for all .so libraries... dropping the need for an x86 rootfs" — i.e., Wine runs native, only game code is emulated).
- box64 platform scope (Linux/Android only; no macOS): https://github.com/ptitSeb/box64 and https://box86.org/ ; the 16K-page work is Asahi Linux, not macOS: https://www.phoronix.com/news/Box64-0.2.8-Released (2024-05-22).
- Vulkan-on-Metal options for the DXVK/vkd3d lanes: MoltenVK (community-maintained, not fully conformant, reports gaps via `VK_KHR_portability_subset`) vs KosmicKrisp (LunarG's conformant Vulkan 1.4 Mesa driver on Metal 4, macOS 26+): https://www.lunarg.com/kosmickrisp-achieves-vulkan-1-4-conformance-on-apple-silicon (2026-09-25); state-of-play: https://www.lunarg.com/the-state-of-vulkan-on-apple-oct-2026/ (2026-10-15). UTM still calls KosmicKrisp's current build "incomplete... MoltenVK is the recommended driver" (v5.0.5 release notes, 2026-09-02: https://github.com/utmapp/UTM/discussions/7847). A third-party adapted KosmicKrisp build ("MacLauncher KosmicKrisp") claims vkd3d-proton reaching D3D FL 12_1: https://github.com/procrastinine/maclauncher/blob/master/docs/runtimes/KOSMICKRISP.md — **unverified** how that exits research status.
- Perf ballpark for CPU: Madeira-architecture estimates put DX11 games at ~38–52% of native x86 with software TSO, 52–67% with hardware TSO; Rosetta achieves ~80%: https://linlog.top/article/1523 (2026-09-28, secondary summarizing Madeira's architecture doc). FEX can't use Apple's hardware TSO on macOS processes (Rosetta-only), so FEX-on-macOS pays software memory-ordering cost — CrossOver/MetalSharp compensate with LRCPC/LSE emulation (MetalSharp STATUS: "No Rosetta / no hardware TSO... Memory ordering is software-emulated").

**Implications for Intersect Desktop:**
- Do *not* plan around box64/box32 on macOS; it doesn't exist there. On the host, ARM64EC/WoW64+FEX is the only game in town.
- The graphics backend decision matrix for a host-side launcher is real and per-game: DXMT (D3D9/10/11→Metal) vs DXVK→MoltenVK vs (emerging) vkd3d-proton→MoltenVK/KosmicKrisp for D3D12; D3DMetal exits the ARM story entirely.
- Perf headroom vs Rosetta is roughly parity today (week-one testing) with a plausible gap on TSO-heavy titles; expect it to improve through
