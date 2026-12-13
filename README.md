# StudiOS REAPER Scripts

Official [ReaPack](https://reapack.com) repository for **StudiOS** REAPER tools ([studios.audio](https://studios.audio)).

## 1-Click Install via ReaPack

1. In REAPER, open **Extensions → ReaPack → Import repositories…**
2. Paste this URL and click **OK**:
   ```
   https://raw.githubusercontent.com/slatinize/studios-reaper-scripts/main/index.xml
   ```
3. Open **Extensions → ReaPack → Browse packages**, search **StudiOS**, and install.

> **Requirement:** [ReaImGui](https://reapack.com) (`ReaImGui: ReaScript binding for Dear ImGui`, available in ReaPack).

---

## Included Tools

### 1. StudiOS FX Linker (`FX/StudiOS-FX-Linker/`)
Group-based FX chain, knob, and automation linking for REAPER with a StudiOS ReaImGui interface.
- Smart auto-mode selection (**Mirror**, **Keep FX**, **Knobs Only**) so existing follower plugins are never wiped by surprise.
- Live FX parameter automation envelope sync (**Auto**) and per-group **Pause / Resume**.
- 1-click **↑ Master** swap, **+ Add selected**, click-to-focus track, and 2-step delete confirmation.
- Headless background engine keeps syncing after closing the UI window.
- User Manual: [`FX/StudiOS-FX-Linker/StudiOS_FX_Linker_Manual.pdf`](FX/StudiOS-FX-Linker/StudiOS_FX_Linker_Manual.pdf)

### 2. StudiOS Dropout Monitor (`Recording/StudiOS-Dropout-Monitor/`)
Ultra-low-CPU, zero-JSFX live dropout and audio-underrun monitor for REAPER recording.
- Hidden at ~0% CPU while idle; pops up automatically while recording.
- Auto-closes on Stop when a take is clean; stays open only if dropouts or xruns were detected.
- 1-click **▶ -1s** pre-roll preview, **Erase**, and per-project **Ignore** (saved in `.RPP`).
- Optional Python 3 (`numpy`, `scipy`, `soundfile`) live WAV treble-gap scanner alongside REAPER's native xrun counter.
- User Manual: [`Recording/StudiOS-Dropout-Monitor/StudiOS_Dropout_Monitor_Manual.pdf`](Recording/StudiOS-Dropout-Monitor/StudiOS_Dropout_Monitor_Manual.pdf)

---

Built by **Ruslan Slatin** · [studios.audio](https://studios.audio)
