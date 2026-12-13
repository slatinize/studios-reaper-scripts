<p align="center">
  <img src="assets/banner.png" alt="StudiOS REAPER Scripts" width="100%">
</p>

<p align="center">
  <a href="https://reapack.com"><img src="https://img.shields.io/badge/ReaPack-Compatible-F2603E?style=flat-square&labelColor=1A1A1E" alt="ReaPack Compatible"></a>
  <img src="https://img.shields.io/badge/REAPER-7%2B-F9F9F9?style=flat-square&labelColor=1A1A1E" alt="REAPER 7+">
  <img src="https://img.shields.io/badge/UI-ReaImGui%200.9%2B-8A8A93?style=flat-square&labelColor=1A1A1E" alt="ReaImGui 0.9+">
  <a href="LICENSE"><img src="https://img.shields.io/badge/License-MIT-42BA6A?style=flat-square&labelColor=1A1A1E" alt="MIT License"></a>
  <a href="https://studios.audio"><img src="https://img.shields.io/badge/Website-studios.audio-F2603E?style=flat-square&labelColor=1A1A1E" alt="studios.audio"></a>
</p>

---

## 1-Click Install via ReaPack

1. In REAPER, open **Extensions → ReaPack → Import repositories…**
2. Paste this URL and click **OK**:
   ```
   https://raw.githubusercontent.com/slatinize/studios-reaper-scripts/main/index.xml
   ```
3. Open **Extensions → ReaPack → Browse packages**, search **StudiOS**, and install.

> **Requirement:** Install **ReaImGui** (`ReaImGui: ReaScript binding for Dear ImGui`) via ReaPack if you don't already have it.

---

## 1. StudiOS FX Linker `v2.2`

Group-based FX chain, knob, and automation linking for REAPER. Link one Master track to any number of followers with smart auto-mode safety, live automation envelope sync, and a headless background engine that keeps running after you close the window.

<p align="center">
  <img src="assets/fx-linker-demo.gif" alt="StudiOS FX Linker live Pro-Q 4 sync demo" width="100%">
</p>

<p align="center">
  <img src="assets/fx-linker-cla76-demo.gif" alt="StudiOS FX Linker synced CLA-76 compressors demo" width="100%">
</p>

### Highlights
- **Smart Auto-Mode on Link:** Inspects existing FX before linking so follower plugins are never wiped by surprise.
- **3 Independent Per-Group Modes:**
  | Mode | Syncs Knobs | Copies New FX | Matches Order | Deletes Removed FX | Keeps Follower FX |
  |------|:-----------:|:-------------:|:-------------:|:------------------:|:-----------------:|
  | **Mirror** | Yes | Yes | Yes | Yes | No |
  | **Keep FX** | Yes | Yes (append) | No | No | Yes |
  | **Knobs Only** | Yes (shared) | No | No | No | Yes |
- **Auto (Envelope Sync):** Copies drawn FX automation lanes/curves sample-accurately onto followers (auto-enabled on clean Mirror groups).
- **Session Speed:** Per-group **Pause / Resume**, 1-click **↑ Master** swap, **+ Add selected**, click-to-focus track, and 2-step delete confirmation.
- **Last Touched FX Preservation:** Writing to followers never steals REAPER's Last Touched FX Parameter.

**Documentation:** [Download StudiOS FX Linker User Manual (PDF)](FX/StudiOS_FX_Linker_Manual.pdf)

---

## 2. StudiOS Dropout Monitor `v1.1`

Ultra-low-CPU, zero-JSFX live dropout and audio-underrun monitor for REAPER recording. Works with **any track name**, **any sample rate** (`44.1–192 kHz`), **any buffer size**, and **both pure-digital and analog-chain setups**.

<p align="center">
  <img src="assets/dropout-monitor-demo.gif" alt="StudiOS Dropout Monitor live detection and -1s preview demo" width="100%">
</p>

### Highlights
- **Zero Audio-Thread Load:** No JSFX plugin on any track. Hidden at ~0% CPU while idle; pops up only while recording.
- **Auto-Closes on Clean Takes:** Disappears automatically on Stop if 0 dropouts were detected; stays open only when a spot needs your ears.
- **Dual-Layer Detection:**
  - **REAPER Xrun Counter** (built-in, works out of the box on macOS / Windows / Linux with zero dependencies).
  - **Low-Priority Live WAV Scanner** (optional Python 3 + `numpy`/`scipy`/`soundfile`): catches both **pure-digital silence runs** and **5 kHz analog treble-gap dropouts**, adapting automatically to REAPER's live buffer size (`BSIZE`).
- **1-Click Triage:** **`▶ -1s`** jumps 1 second before the hit and plays immediately, **`Erase`** clears a false alarm, and **`Ignore`** remembers musical stops per `.RPP` project so they never fire again on future passes.

**Documentation:** [Download StudiOS Dropout Monitor User Manual (PDF)](Recording/StudiOS_Dropout_Monitor_Manual.pdf)

---

<p align="center">
  Built by <strong>Ruslan Slatin</strong> · <a href="https://studios.audio">studios.audio</a>
</p>
