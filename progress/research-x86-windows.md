# 調査: Rosetta 縮小後に x86 Windows を Apple Silicon で動かす道（GLM 5.3、2026-11-17）

要点（原文は下）:

- Rosetta: macOS 27 が全面サポートの最後。macOS 28 からはゲーム向けの一部のみ
- Linux VM 向けの Intel バイナリ変換（`VZLinuxRosettaDirectoryShare`）は macOS 27 で OS に統合された（Apple 文書）。macOS 28 以降の明言は無い
- Prism（Windows 11 ARM 内蔵の x86/x64 エミュレーション）は QEMU/HVF の VM 内でも動く。AVX/AVX2 対応（2025-12）。性能はネイティブの 6〜7 割程度。カーネルモードの x86（ドライバ・アンチチート）は不可
- x86 Windows の OS そのもの: QEMU TCG のみ、ネイティブの 5〜10 倍遅い。x86 ゲストでは MTTCG が無効でマルチコアが伸びない。TCG より速い方法は知られていない
- FEX は 4K ページのカーネルが必要（VM のゲストなら可）。box64 は 16K でも動く
- ゲストへのハードウェア TSO: UTM の QEMU フォークが macOS 15 以降で実現。Hypervisor.framework の公開 API としては文書化されていない
- 注意: Mac 上の Windows 11 ARM VM を Microsoft が正式に認めているのは Parallels 経由のみ（ライセンス上の位置づけが灰色）

---

All research complete. Here is the fact-check report.

---

# x86 Windows on Apple Silicon after Rosetta — Research Report (2026-11-17)

## A.1 Rosetta timeline

**Verdict: Confirmed. macOS 27 (Golden Gate, shipping since Sept 14, 2026) is the last release with general-purpose Rosetta 2. From macOS 28, only a games-only subset remains.**

Apple's own words (< 15 words):

> "…will be available through macOS 27 — as a general-purpose tool for Intel apps."

> "…we will keep a subset of Rosetta functionality aimed at supporting older unmaintained gaming titles."

**Evidence:**
- "About the Rosetta translation environment" — Apple Developer Documentation (page live as of Nov 2026; statement originally from WWDC 2025 Platforms State of the Union, June 9, 2025): https://developer.apple.com/documentation/apple-silicon/about-the-rosetta-translation-environment
- Apple Developer News, "Upcoming changes to Rosetta support for Intel-based macOS apps," Sept 1, 2026: "macOS 27: Final release to support Rosetta. Intel-only apps will no longer run on Mac computers with Apple silicon after this update… Rosetta functionality for older, unmaintained gaming titles that rely on Intel-based frameworks will continue to be supported." https://developer.apple.com/news/?id=w5ngl9k2
- Apple Support HT102527 (live, ~Sept 2026): "Rosetta is available for any Mac with Apple silicon using macOS 27 or earlier. Starting with macOS 28… Rosetta functionality will be available only for certain older, unmaintained games that rely on Intel-based frameworks." https://support.apple.com/en-us/102527
- MacRumors, June 10, 2026 (macOS 27 named "Golden Gate", first Apple-silicon-only release): https://www.macrumors.com/2026/06/10/macos-golden-gate-last-to-support-intel-apps/
- MacObserver, Sept 12, 2026 — documents that one Apple dev-news item (Sept 9, 2026, `hn0w0x9k`) confusingly said "macOS 26 is the final release supporting Intel Mac computers and Rosetta," an uncorrected contradiction with the other two Apple pages. https://www.macobserver.com/news/rosetta-ends-macos-27-apple-pages-disagree/
- Rosetta also caps at AVX/AVX2 — no AVX-512 (same Apple doc above).

Details worth noting: macOS 27 initially auto-removed Rosetta on upgrade; macOS 27.2 (Oct 2026) stopped doing so (MacRumors, Oct 26, 2026: https://www.macrumors.com/2026/10/26/macos-27-2-stops-removing-rosetta/). Codeminders: an Apple page explicitly noting macOS 28+ behavior *of the games-only subset* exists only for macOS apps; see A.2 for the Linux story.

**Implication:** the experimental track's premise (PLAN.md §7) is correct: the window is "macOS 27 last full, 28 subset." Since Apple's phase-out is explicitly about *Intel Mac apps*, everything below that is Apple-controlled (Rosetta for Linux) needs separate verification — which I did in A.2.

---

## A.2 Rosetta for Linux in VZ (`VZLinuxRosettaDirectoryShare`)

**Verdict: Yes — Apple has made a statement, and it is good news. "Intel binary translation" for Linux VMs was decoupled from Rosetta and built directly into macOS 27. The API surface (`VZLinuxRosettaDirectoryShare`) survives, and availability checks now always report installed.**

Apple's words (current doc, live Nov 2026):

> "macOS 27 directly integrates support for Intel binary translation, without needing to install Rosetta."

> "Starting in macOS 27, support for Intel binary translation for Linux apps is included in macOS. Testing for [VZLinuxRosettaDirectoryShare.availability] starting in macOS 27 always returns [VZLinuxRosettaAvailability.installed] and installRosetta(completionHandler:) always returns immediately."

**Evidence:**
- "Running Intel Binaries in Linux VMs" — Apple Developer Documentation (live, © 2026): https://developer.apple.com/documentation/Virtualization/running-intel-binaries-in-linux-vms — also notes the capability still "doesn't support the bootstrapping or installation of Intel Linux distributions"; guest must mount the virtiofs share and register via `update-binfmts`; AOT caching options remain.
- Apple/container discussion #1679 ("What happen after rosetta2?", June 10–14, 2026) — community confirmation that the VZ Linux path is considered integrated from macOS 27: https://github.com/apple/container/discussions/1679
- The companion doc "Accelerating the performance of Rosetta" (ACTLR.TSOEN / `prctl(PR_SET_MEM_MODEL, PR_SET_MEM_MODEL_TSO)`, kernel patch against Linux 6.10) is still published: https://developer.apple.com/documentation/Virtualization/accelerating-the-performance-of-rosetta

**Caveat (be precise in PLAN.md):** Apple's "games-only subset from macOS 28" language covers *Mac apps*; the Linux-VM doc's "starting in macOS 27" phrasing implies the Linux Intel-translation feature is now part of the OS rather than the phased-out add-on, but **Apple has not published an explicit sentence about macOS 28+ for the Linux path**. The reasonable reading (integration ≠ removable Rosetta asset) is supported by the macOS 27 change but is inference, not a quotation — treat any macOS 28+ claim as unverified until it ships.

**Implication for Intersect:** on VZ, x86_64 *Linux ELF* translation is the safest, longest-lived Apple-blessed path that exists after the Rosetta phase-out, but note its hard boundaries from Apple's own doc: x86_64 Linux user binaries only (not x86-32 ELF binaries, not a Windows OS, not x86 Linux installs/boot).

## B.1 Prism on Windows 11 on Arm today

**Verdict: Confirmed. Prism (Windows 11 24H2+) JIT-translates x86 and x64 user-mode code; as of the December 2025 update it emulates AVX and AVX2 (plus BMI, FMA, F16C). It cannot run kernel-mode code, so x86 drivers, anti-cheat drivers, and similar never work; x64 apps run without WOW64 redirection via Arm64X; 32-bit x86 runs via WOW64.**

**Evidence:**
- Microsoft Learn, "How emulation works on Arm" (live 2026): emulation is user-mode only, "any kernel mode components must be compiled as Arm64"; Prism JIT-compiles blocks with a cross-app cached code service; x86 on WOW64, x64 with no filesystem/registry redirection, using Arm64X system binaries. https://learn.microsoft.com/en-us/windows/arm/apps-on-arm-x86-emulation
- Microsoft Community Hub blog, "Windows on Arm runs more apps and games with new Prism update," Dec 5, 2025: AVX, AVX2, BMI, FMA, F16C; enabled by default for 64-bit x86 apps, opt-in per-app for 32-bit; rolled out to all Win on Arm devices on 24H2 or later; example: Ableton Live 12 now installs and runs. https://techcommunity.microsoft.com/blog/windowsosplatform/windows-on-arm-runs-more-apps-and-games-with-new-prism-update/4475631
- Feature visibility/toggles: Microsoft Learn, "Adjust Emulation Settings on Arm" (live 2026), documents "Hide newer emulated CPU features" and the 32-bit opt-in. https://learn.microsoft.com/en-us/windows/arm/apps-on-arm-program-compat-troubleshooter
- Specific build gate (secondary source): the AVX/AVX2 support arrived with October 2025 cumulative update KB5066835, builds 26100.6725 (24H2) / 26200.6725 (25H2) — TechPowerUp, Oct 21, 2025: https://www.techpowerup.com/342089/microsoft-readies-windows-on-arm-for-gaming-with-avx-avx2-support
- Anti-cheat/driver limitation confirmed by Microsoft support staff on MS Q&A (2025/2026): "apps that require custom drivers or kernel access still need native Arm64 components." https://learn.microsoft.com/en-us/answers/questions/5564633/prism-emulation-software-for-arm-does-not-work-wit
- 16-bit x86: not supported — same as x64 Windows on x86 hardware (no 16-bit subsystem exists on 64-bit Windows). (Consistent with Microsoft Learn's general x64 Windows docs; I found no Prism-specific page — treat the "16-bit excluded" phrasing as inherited from x64 Windows, not a Prism statement.)

**Implication:** for the *apps* goal, Prism is the functional replacement for Rosetta in the Windows domain, with Microsoft actively expanding it (Dec 2025 AVX update). The unfixable residue is kernel-mode: VPN clients, endpoint agents, and driver-based anti-cheat.

---

## B.2 Prism inside a VM on Apple Silicon (QEMU/HVF, UTM, Parallels)

**Verdict: Confirmed working — Prism operates normally inside Windows 11 ARM guests on Apple Silicon under QEMU/HVF (UTM, Intersect-style setups) and Parallels, because Prism is just user-mode code inside the guest; it does not require virtualization-specific hardware detection. I found no documented case where Microsoft blocks emulation in a VM, and no published official "VM ID-register checklist" for Prism. The practical requirement observed in the field is: a vCPU profile exposing modern ARMv8 features (Apple's `-cpu host` under HVF does this).**

**Evidence that it works:**
- Matched measurement on the exact Intersect configuration (Windows 11 ARM guest on QEMU + HVF, Apple silicon host): vitrine `docs/benchmarks.md` (GitHub, updated Oct 2026) runs the 7-Zip x64 build under Prism inside its QEMU/HVF VM: "x64 apps on Windows on Arm (Prism emulation), same VM… 7-Zip 26.04 x64 rates 4 107 (1 thread) / 17 165 (4 threads) against 5 573 / 25 959 for Arm64… about 70% of native guest speed." https://github.com/cioufong/vitrine/blob/main/docs/benchmarks.md
- Architectural argument (engineering blog, 2026): all Apple-silicon Windows VM apps execute the same ARM64 instructions on the same CPUs; "The genuinely slow path is UTM's x86 emulation mode" (TCG) — Prism performance is independent of which VM app you use. https://deland.hashnode.dev/two-translation-layers-and-a-tpm-you-have-to-fake-windows-on-apple-silicon
- Microsoft explicitly authorizes Parallels for Windows 11 on Arm on Apple Silicon and mentions x64/x86 emulation as part of that supported experience: "you can also use apps in x64 or x86 emulation on Mac M1, M2, and M3 computers" — Microsoft Support, "Options for using Windows 11 with Mac computers…" (page live 2026): https://support.microsoft.com/en-us/windows/experience/platform-variants/options-for-using-windows-11-with-mac-computers-with-apple-m1-m2-and-m3-chips
- UTM ships an official Windows 11 ARM guide (QEMU backend, HVF, swtpm) — docs.getutm.app/guides/windows/ (live).

**VM CPU requirements (partly unverified):**
- Windows 11 on Arm boots on QEMU/HVF with `-cpu host` (UTM default; also in the UTM issue #7850 command line: `-accel hvf -cpu host`, M4/M4 Max hosts).
- I did **not** find a Microsoft statement enumerating required guest ID registers (e.g., LSE atomics, FP/SIMD features) for Prism in a VM. **Unverified** — field practice is that `-cpu host` on M-series provides everything Windows 11 ARM needs. A data point for the general (not Prism-specific) CPU requirements discussion: on ARM servers without matching features people must run recent QEMU/ATF (`SCR_HXEN` mention) — Vogtinator's "Run Win11 on ARM in QEMU" gist (Dec 2024–Feb 2025 comments): https://gist.github.com/Vogtinator/293c4f90c5e92838f7e72610725905fd
- No evidence anywhere that Prism phones home or refuses to run under a hypervisor; the AVX-feature announcement applies "to all Windows on Arm devices running Windows 11, version 24H2 or later" (Microsoft blog, Dec 5, 2025), with no VM exclusion.

**Implication:** your Phase A architecture already gets x86 Windows *apps* "for free" through Prism — including AVX-gated ones after the Dec 2025 update — with no extra work beyond what UTM/others do (`-cpu host`, TPM, modern HVF).

---

## B.3 Performance of x64 apps under Prism in Apple Silicon VMs

**Verdict: Roughly 60–70% of the hardware's native ARM64 speed on compute workloads, per the only controlled measurement I found; anecdotal user reports range from "faster than expected" to "wildly varying" for games.**

**Evidence:**
- Best data (matched benchmark, same VM as B.2): vitrine `docs/benchmarks.md` (Oct 2026): 7-Zip 26.04 x64 under Prism = 4 107 MIPS single / 17 165 four-thread = "**65% / 61% of the Mac, about 70% of native guest speed**" vs the ARM64 build in the same VM. (The page also notes the x64 build's hand-written x86 assembly makes this a "what an x64 app gets" number.) https://github.com/cioufong/vitrine/blob/main/docs/benchmarks.md
- Games are more hit-or-miss: after the AVX/AVX2 rollout, Windows Latest testing found "most of the PC games in their Steam collection" launched, "wildly varying performance" — TechRadar, Oct 22, 2025: https://www.techradar.com/computing/windows/it-took-nearly-a-year-but-microsoft-has-finally-improved-windows-11-to-run-more-pc-games-on-arm-laptops
- Older anecdote (M1 era): "performance for x86 programs is decent, I think similar to an i7-10700" — MacRumors forums, Aug 2023: https://forums.macrumors.com/threads/qemu-performance-emulating-x86-on-m2-for-those-who-are-curious.2398143/

**Implication:** x64 app emulation in the ARM VM is genuinely usable for productivity software. Prism + AVX + per-app compat toggles make it the best "x86 Windows apps on Apple Silicon" answer available today.

---

## C.1 x86 Windows OS via QEMU TCG on Apple Silicon

**Verdict: Works, with Hyper-V enlightenments tuned guests are light-duty usable, but ~5–10× slower than native and multi-CPU scaling is crippled because MTTCG stays off for x86-on-ARM64 guests (memory-model mismatch). Some 2025–26 improvements exist but none change the order of magnitude.**

**Evidence:**
- Measured on Apple silicon (matched tooling, Oct 2026, vitrine): Windows 11 26H2 x64 on QEMU TCG (`Westmere-v2`) = 7-Zip **1 097 / 4 255 MIPS = 17% / 15% of the Mac** — "a quarter of what the same x64 build gets under Prism on Windows on Arm." Tuning table: Hyper-V enlightenments (`hv-relaxed,hv-vapic,hv-spinlocks,hv-vpindex,hv-time`) ≈ +10–18%; 8 vCPUs nearly doubles multi-thread (up to ~30% of host) but keeps 3–4 host cores busy at idle; first hour is dominated by Windows Update/`TiWorker`, cutting multi-thread results by up to 40%. Conclusion in that doc: "Use Windows on Arm for x64 apps; a full x64 VM is only for software that needs x64 drivers or kernel code." https://github.com/cioufong/vitrine/blob/main/docs/benchmarks.md
- MTTCG status: upstream QEMU doc "Multi-threaded TCG" (v11.1.90, 2026) — MTTCG is only enabled where the *host* memory model can accommodate the *guest's* ordering (TCGCPUOps::guest_default_memory_order check); otherwise round-robin single-thread fallback. A weakly-ordered ARM64 host cannot safely run a strongly-ordered x86 guest multi-threaded without per-access barriers. https://www.qemu.org/docs/master/devel/multi-thread-tcg.html
- UTM issue #257 ("Multithreaded TCG of x86_64/i386") quotes QEMU developers on why it is disabled for this combination (ARM64 weaker ordering vs x86 guest), and why forcing `-accel tcg,thread=multi` is unsafe: https://github.com/utmapp/UTM/issues/257
- UTM's own Windows guide notes the practical consequence (multi-core x86 emulation forces single-core behavior; core-count warnings): https://docs.getutm.app/guides/windows/
- Boot times: Windows XP-era images ~20–55 s to desktop depending on config, single vCPU fastest (UTM issue #5468, with QEMU contributors weighing in; files at 2024): https://github.com/utmapp/UTM/issues/5468 — Windows 10/11 x64 in Parallels' comparable emulator: "Windows boot time is about 2–7 minutes; responsiveness is low; only 1 vCPU supported" — Parallels KB 130217 (live 2026): https://kb.parallels.com/en/130217
- 2025–26 QEMU TCG improvements touching this case: QEMU 10.0 (Apr 2025) "x86: faster emulation of string instructions" (`rep movs/stos` — heavy in Windows) https://www.qemu.org/2025/04/23/qemu-10-0-0/; QEMU 10.2 (Dec 2025) io_uring main loop "can improve performance" https://www.qemu.org/2025/12/24/qemu-10-2-0/; QEMU 11.0 (Apr 2026) mostly ARM/SME/plugins, nothing x86-TCG-transformative https://www.qemu.org/2026/04/22/qemu-11-0-0/
- Practical tuning from the field (vitrine, UTM issue #4914 discussion of enlightenments, 2023, still the standard recipe): HPET off + Hyper-V enlightenments ≈ +20% in early measurements: https://github.com/utmapp/UTM/issues/4914

**Implication:** Track X1 (TCG x86 Windows) is a compatibility tool for software that *must* see a real x86 Windows OS (x86-only installers, kernel/driver work), not a daily driver. Bake in the enlightenments + 8-vCPU defaults that vitrine measured. The 5–15× handicap is intrinsic (software emulation of every instruction, degraded multi-core) and the 2025–26 release notes show no change of that order coming.

---

## C.2 Anything faster than plain TCG for an x86 OS on Apple Silicon?

**Verdict: No known path runs the x86 Windows OS itself meaningfully faster than TCG on Apple Silicon. What exists: (a) Parallels" emulator — a shipped, repackaged x86 emulation mode with the same microarchitecture-class penalties and tighter limits than vanilla QEMU; (b) hybrid user-mode translation approaches — but those replace the *OS*, not translate it (see D); (c) hardware TSO enables a possible QEMU/HVF experiment that would only apply to ARM64 guests, not to x86-TCG.**

**Evidence:**
- Parallels Desktop's "Emulator" mode for Intel VMs on Apple silicon — official limitations: Windows boot "2–7 minutes", "only 1 vCPU", 8 GB RAM cap, no nested virt, Windows 11 x64 (26100+) "may encounter issues due to requirements of more than 1 vCPU or TPM", heavy first-boot cost. Parallels KB 130217 (live 2026): https://kb.parallels.com/en/130217
- The "translation layers" long-form (2026) walks the space and lands on the same division: virtualized Windows 11 ARM + Prism for apps, TCG-class emulation when only actual x86 Windows will do: https://deland.hashnode.dev/two-translation-layers-and-a-tpm-you-have-to-fake-windows-on-apple-silicon
- Rosetta in a VM: Apple's own supported form is user-mode Linux ELF-only (A.2) — it cannot host a Windows kernel. Any "Rosetta-in-VM tricks" in the wild (e.g., patched Rosetta run under UTM's iOS/TrollStore build with the TSO toggle) are for user-mode Linux binaries, not a Windows OS: UTM v4.1 release notes explicitly frame Rosetta-for-Linux/FEX as the use case, "TSO… can now be used on M1 iPads with QEMU to improve performance of FEX-Emu or a patched Rosetta" — https://docs.getutm.app/updates/v4.1/ (Feb 2023)
- Hybrid user/system translation for a *Windows OS* specifically: none found in 2025–26 sources. The functional equivalents are the D-path (Wine + user-mode translator, no Windows kernel) and Prism (x86 user-mode over an ARM64 kernel).

**Implication:** there is no credible shortcut for the x86 *OS* itself; C-track reality is TCG (slow, complete) vs Prism/FEX/Wine (fast, user-mode only). If Intersect cares about the x86 OS itself (drivers, kernel-level requirements), QEMU TCG — already on your roadmap as X1 — remains the only game in town.

---

## D.1 FEX-Emu on 4K/16K Apple Silicon kernels, and TSO

**Verdict: FEX requires a 4K-page kernel — it does not run on 16K kernels; on Apple Silicon that means a small VM with a 4K kernel (muvm) today, including in your VZ/HVF guests (a 4K guest kernel boots fine under VZ/HVF). FEX uses Apple's hardware TSO when the kernel exposes `PR_SET_MEM_MODEL` (Asahi patch); inside VMs on Apple Silicon this works and is auto-detected — including under VZ (macOS's Rosetta Linux patch supplies the same prctl) and under QEMU/HVF when the VMM enables TSO for the vCPU.**

**Evidence — page size:**
- FEX issue #3496: "This is because FEX only supports 4kb page size systems… To get FEX running on Asahi and 16kb page size systems you will need to use their forthcoming microVM solution." (Maintainer-closed; also issue #2730 — FEX requires 4K.) https://github.com/FEX-Emu/FEX/issues/3496, https://github.com/FEX-Emu/FEX/issues/2730
- Asahi progress report, Aug 7, 2025: "muvm… spins up a micro VM… using a kernel configured with 4K memory pages. **FEX as it ships today requires this**; the x86 architecture only supports 4K pages and we cannot 'split' a memory page…" https://asahilinux.org/2025/08/progress-report-6-16/
- Fedora Asahi x86 support docs (live 2026): "To bridge this gap, we are using a microVM to run an entirely separate guest Linux kernel in 4K page size mode… **On startup, FEX will detect that TSO support is available on the Apple Silicon platform (even within the VM), and automatically enable it for faster accurate emulation.**" https://docs.fedoraproject.org/en-US/fedora-asahi-remix/x86-support/
- 4K guest kernels boot under VZ (needed for Intersect Linux VMs; kernel must be built for 4K) — field note: vkhitrin, "Booting Arch with Virtualization Framework," kernel file type "Linux ARM64 boot executable, 4K pages": https://blog.vkhitrin.com/booting-arch-linux-using-apple-virtualization-framework-with-utm/

**Evidence — TSO:**
- FEX 2306 release blog, June 8, 2023: "Adds support for hardware TSO memory emulation prctl… Apple Silicon supports this memory model in hardware which is why Rosetta on macOS can get amazing performance… If the kernel reports back that hardware TSO memory is enabled, FEX can take a more lax approach… Additionally not only is this a speed-up, it's required for correct emulation." https://fex-emu.com/FEX-2306/
- FEX "The scourge of x86 emulation" blog post (2026): deep dive into the x86-TSO memory-model problem; "we think a TSO mode is the best path forward for ensuring high performance x86 emulation on the platform"; Apple's TSO is nearly free for aligned accesses; remaining gaps are split-locks (about ~458× slower than native) and unaligned atomics crossing 16-byte granules: https://fex-emu.com/Scourge-of-emulation/
- Apple's own Linux kernel patch enabling `prctl(PR_SET_MEM_MODEL, PR_SET_MEM_MODEL_TSO)` and ACTLR.TSOEN save/restore — "Accelerating the performance of Rosetta," Apple Developer doc + downloadable RosettaPatch.zip, Linux 6.10 reference base. https://developer.apple.com/documentation/Virtualization/accelerating-the-performance-of-rosetta
- LWN, "Support for the TSO memory model on Arm CPUs," Apr 26, 2024: Asahi ships it downstream; Apple's Zayd Qumsieh submitted a patch implementing it "for Linux running in virtual machines on Apple CPUs"; arm64 maintainers (Will Deacon) strongly objected → still not upstream. https://lwn.net/Articles/970907/
- Hector Martin's patch set cover letter (Apr 2024): ACTLR_EL1.TSOEN, per-thread; "The Apple support works on bare metal and *should* work exactly the same way on macOS VMs… though I haven't personally verified this." https://patchew.org/linux/20240411-tso-v1-0-754f11abfbff@marcan.st/

**Implication:** for X2 (FEX integration in Intersect), plan on a 4K-guest-kernel VM under your VZ backend; the Apple kernel patch is now supported enough to be referenced as Apple's own ["Beta/in-development"] approach, and hardware TSO within the guest is not just possible but auto-detected by FEX. AVX/AVX2 emulation on FEX is still maturing (FEX notes 2024–2026); for a fresh evaluation this should be re-checked against FEX's release notes at integration time.

## D.2 box64 on 4K/16K Apple Silicon kernels, and TSO

**Verdict: box64 runs natively on 16K kernels (explicit design goal since v0.2.8), it can consume hardware TSO via a kernel patch/prctl on Apple Silicon (discussion with the maintainer supports this; there is an open request, suggesting it was not automatic), and it supports a Wine/WoW64 mode – alpha-quality for mixed 32-bit content.**

**Evidence:**
- 16K pages: box86.org "New version of Box64 v0.2.8…" (May 2024) — 16K support "allowing games on Apple Silicon" and an early WoW64 note: "Wine can run, but 32bits games using OpenGL will be slow on Wine/WoW64." https://box86.org/2024/05/new-version-of-box64-v0-2-8-and-box86-v0-3-6/ and Phoronix coverage of 0.2.8 (May 2024).
- Further non-4K handling: box86.org "Preview of next Box64: Improved non-4k pagesize handling," Aug 2026: "on a 16k pagesize system, just using box64 now allow you to run more program and games than before," explicitly Apple-Silicon/Asahi-focused. https://box86.org/2026/08/preview-of-next-box64-improved-non-4k-pagesize-handling/
- TSO: box64 discussion #2420 (Mar 2025) — "you can tell Apple silicon to use a TSO memory model… Here's a suggested linux kernel patch to enable it," about wiring hardware TSO into Asahi/box64. https://github.com/ptitSeb/box64/discussions/2420; an open feature issue "use the Apple hardware TSO mode on Asahi Linux…" https://github.com/ptitSeb/box64/issues/4683 — together these support "works/wired-in on Asahi with the patch, not automatic elsewhere" — hardware-TSO usage status outside Asahi kernels: partially verified only.
- Wine/WoW64: box64 discussion #863: "box64 can now recompile 32 bit code in 64 bit programs and is able to take advantage of WINE's WOW64 mode… however it's alpha-quality." https://github.com/ptitSeb/box64/discussions/863 — no controlled performance data available for this mode in 2025–26 literature I found.

**Implication:** the one strong box64 advantage over FEX for your purposes is the 16K-kernel constraint: box64 is the only one of the two that runs directly on a default-kernel ARM64 guest. For everything else (Wine/WoW64 maturity, hardware-TSO maturity ecosystem-wide), the sources suggest FEX is the more tested path with Wine, 32-bit via FEX's WoW64 being the reference path for Asahi (D.3 next).

## D.3 Wine (ARM64) + FEX/box64 as the "x86 Windows without Windows" path

**Verdict: This path has advanced sharply in 2025–26. Confirmed state: AArch64 Wine with FEX as the WoW64 CPU-emulation backend runs 32-bit x86 Windows apps well (without muvm since mid-2025); x64 Windows apps via ARM64EC are being actively built but not yet endorsed ("…Yet.", Aug 2025); Wine 11.22 added AVX support to its ARM64 x86-emulation interface (July 2026 preview → Wine 11.22, Nov 13, 2026), closing the biggest gap. Hangover 11.0 packages the same thing with FEX or box64.**

**Evidence:**
- Asahi Linux progress report (Aug 7, 2025) — the definitive status article: "Since WINE implements WoW64 and FEX implements the WoW64 binary translator API, AArch64 WINE is capable of running 32-bit x86 applications… AArch64 WINE can now run 32-bit Windows applications and games *without* muvm"; on x64: "there are some challenges unique to amd64… so we don't support this style of emulation for amd64 Windows applications… Yet." (Screenshot: AMD64 Notepad++ running in Wine's ARM64EC mode.) https://asahilinux.org/2025/08/progress-report-6-16/
- Wine 11.22 (Nov 13, 2026): "AVX support in x86 emulation on ARM64" — via ARM64EC/WoW64; Phoronix: https://www.phoronix.com/news/Wine-11.22-Released; merge request trail confirms FEX remains the reference implementation for the 64-bit x86 emulation interface (introduced in Wine 10.0). Secondary write-up with the AVX-gap context: https://www.howtogeek.com/your-x86-windows-apps-may-now-run-on-arm64-thanks-to-wines-avx-support/ (Nov 2026).
- Hangover 11.0 (Jan 13, 2026) release coverage: "pairs Wine with either the FEX-Emu or Box64 emulators for enabling x86 32-bit and 64-bit Windows games/apps… on native ARM64 Linux"; QEMU-backend support was dropped because FEX/Box64 are faster; now ~10 patch delta over upstream Wine; also notes Valve's Steam Frame VR uses the same Proton+FEX approach on Snapdragon. https://www.phoronix.com/news/Hangover-11.0-Released (repo: https://github.com/andrerh/hangover).
- The WoW64 backend naming detail from Asahi above matches Hangover's FEX usage documented in D.1/D.2 (libwow64fex.dll as xtajit.dll).

**Implication:** in plan terms, "no-Windows x86 apps" is no longer hypothetical — 32-bit x86 Windows apps for practical purposes work on a 4K ARM64 Linux guest with Wine-FEX today, 64-bit x86 Windows apps are on the borderline with real momentum. One flag: this stack pairs with GUI acceleration (needed for games); on Apple Silicon guests that remains separate (muvm on bare-metal Asahi uses a paravirtualized native-driver path that does not translate to a macOS guest — see Asahi's own description of muvm+"whole graphics stack," which depends on Asahi/Linux host-side drivers). For a macOS-host VM (your case), any DirectX/Vulkan content still needs the usual guest-side GPU story (virgl/Vulkan via emulated GPU), i.e., the app-compatibility story is ahead of the *graphics* story. Unverified in this pass: no 2025–26 benchmark was found for the *macOS-host guest* variant specifically.

---

## E. Hardware TSO for guests via Hypervisor.framework

**Verdict: Yes, a VMM on Apple Silicon can give a guest vCPU hardware TSO — demonstrated in shipping software (UTM's QEMU backend, macOS 15+), but there is no documented public API in Hypervisor.framework for it; Apple documents the *guest-side* (kernel prctl) contract rather than the hypervisor-side mechanism, and upstream-QEMU does not have this feature.**

**Evidence:**
- The hardware bit exists and is switchable per thread: Apple "Accelerating the performance of Rosetta" — ACTLR.TSOEN toggles the core between standard ARM64 and x86-64 TSO ordering; per-thread via kernel prctl; patch downloadable from Apple (Linux 6.10 baseline). https://developer.apple.com/documentation/Virtualization/accelerating-the-performance-of-rosetta (© 2026 page).
- Academic measurement of Apple M1 TSO mode: Wrenger et al., "Analyzing the memory ordering models of the Apple M1" (Univ. Hannover, 2024) — measurable per-process ordering guarantees; ~8.94% native slowdown when enabled. https://www.sra.uni-hannover.de/Publications/2024/wrenger_24_jsa.pdf
- Hypervisor-level exposure for QEMU guests: UTM v4.1 release notes (Feb 2023, iOS/tvOS builds): "TSO is used by Rosetta on the Mac… It can now be used on M1 iPads with QEMU to improve performance of FEX-Emu or a patched Rosetta." https://docs.getutm.app/updates/v4.1/ — UTM v4.6.0 (Oct 4, 2024): "**Total Store Ordering for QEMU** VMs using QEMU backend on macOS 15 can now enable TSO (in QEMU settings). When TSO is enabled on a guest operating system that is aware of the system register (i.e. Rosetta for Linux), performance of Intel emulation within the guest can be greatly improved." https://github.com/utmapp/UTM/discussions/6715
- UTM documentation (live 2026) frames it as an Apple-Silicon hardware feature surfaced by UTM's QEMU (HVF) build, macOS 15+, only with Hypervisor enabled, "enhances performance of x86 emulators such as FEX-Emu": https://docs.getutm.app/settings-qemu/qemu/#use-tso
- Not upstream: I could not find the TSO change in QEMU upstream release notes/changelog (10.0/10.2/11.0 checked) — the feature appears to live in UTM's QEMU fork. Mechanism/API surface: **unverified** from public sources (no Apple Hypervisor.framework doc, header, or WWDC session found that admits a TSO knob; searching `hv_vcpu`/HVF docs for "TSO" yields nothing). Given UTM ships this on the App Store without a special entitlement being documented, it is presumably accessible to third-party VMMs on macOS 15+, but that inference is unverified; the safest concrete reference for Intersect Track V is to read UTM's QEMU fork (github.com/utmapp/qemu) for how the toggle reaches the vCPU.
- Guest-side contract: with TSO available, the guest kernel does not need full per-access software barriers. Asahi's bits/220-tso tree ships this to users and FEX auto-detects it; arm64 maintainers still block mainlining, so on Linux 4K-guest-VMs with Asahi-derived kernels this is squarely production-tested for years now. LWN, "Support for the TSO memory model on Arm CPUs," Apr 26, 2024 (rejection + per-process semantics discussed, including that VMs may be started with TSO enabled — a route Apple/Catalin Interestingly note keeps the kernel out of the picture): https://lwn.net/Articles/970907/
- On VZ guests, the Apple-blessed route to the same bit is the kernel patch in Apple's RosettaPatch (guest enables TSO per-thread; VZ guests use Rosetta's Linux runtime through the share).

**Implication:** Track V could plausibly replicate UTM's result — expose TSO for ARM64 guests to accelerate user-mode x86 emulation inside the guest (FEX and/or Rosetta-for-Linux). Worth verifying directly against Apple's Hypervisor.framework headers/SDK before designing, since the public API confirmation is missing; the code path used by UTM's QEMU fork is the strongest available reference today.

---

# Ranked: most promising paths to "x86 Windows on Apple Silicon after Rosetta"

1. **Windows 11 ARM VM (QEMU+HVF now; VZ later via Track V) + Prism for x64/x86 apps** — best measured performance (~70% of native guest, ~61–65% of host on 7-Zip; vitrine, Oct 2026), actively backed by Microsoft (AVX/AVX2 Dec 5, 2025), and completely insulated from Rosetta's phase-out. **Main risk: kernel-mode x86 code doesn't work (drivers, driver-based anti-cheat) — inherent to the architecture — and Microsoft's authorization for Windows 11 ARM guests is currently via Parallels, leaving licensing/legitimacy grey for an independent launcher like Intersect.**
2. **ARM64 Linux VM (4K kernel) + Wine WoW64/ARM64EC with FEX (Hangover-style) — x86 Windows apps *without* Windows.** 32-bit x86 Windows apps: works on Asahi today; x64 progressing steadily (Wine 11.22's AVX support landed Nov 13, 2026; Steam Frame VR uses the same Proton+FEX approach). **Main risk: the x64-Windows app story is not "done" — ARM64EC support matured gradually into 2026–27 — and GPU acceleration inside a macOS-hosted guest (needed for DirectX/Vulkan games) is still thin.**
3. **Rosetta for Linux via VZ (`VZLinuxRosettaDirectoryShare`) + x86_64 Wine inside the Linux guest** — uniquely Apple-sanctioned, cheaply integrated on your existing VZ backend, and Apple explicitly rolled it into the base OS in macOS 27 (removal risk now decoupled from the "games-only" phase-out of Rosetta-for-Mac-apps). **Main risk: Apple hasn't explicitly committed to macOS 28+ for this; x86_64 ELF only (no 32-bit Windows-in-Wine directory, no AVX-512), and Wine-in-guest adds a second emulation layer that shows.**
4. **QEMU TCG for a true x86 Windows OS (Track X1)** — the only path that runs the *real* x86 Windows OS/drivers — X1 is a compatibility tool, not a daily driver (~5–10× off native, MTTCG's weak-vs-strong memory-model asymmetry caps multi-core scaling; 2025–26 QEMU gains are incremental only). **Main risk: performance ceiling is intrinsic to software emulation; useful mainly as a rarely-needed fallback, not a strategic answer.**
5. **Own VMM with hardware TSO exposure + wine/FEX inside (Track V ✓ X2)** — TSO makes user-mode x86 translation dramatically faster (Apple's ACTLR.TSOEN prctl patch and UTM's live QEMU/HVF TSO toggle prove feasibility on macOS 15+), and you'd get native-similar performance for the user-mode trace. **Main risk: enabling TSO has no documented public Hypervisor.framework API (must reverse-engineer UTM's fork / Apple's private surface, with macOS-breakage risk), and Apple's endgame for Rosetta-for-Linux rights on macOS 28+ remains unstated.**

**Bottom line for PLAN.md §7:** Prism-in-VM (1) and FEX/Wine-in-Linux-VM (2) are the two routes with multi-year institutional backing (Microsoft, WineHQ/Asahi community); both are available to Intersect without waiting on unproven tech, and both are compatible with your existing VZ/QEMU architecture, differing mainly in which VM plays host. Route (3) is what you already half-have via VZ; Route (4) is rightly experimental-only. Track V's TSO exposure (5) is the one genuinely novel lever, and it de-risks nothing about drivers or the OS — it only accelerates user-mode translation that routes (2) and (3) already provide.
