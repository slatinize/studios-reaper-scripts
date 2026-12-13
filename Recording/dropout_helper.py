#!/usr/bin/env python3
# @noindex
"""dropout_helper.py -- Ultra-light background dropout detector for StudiOS Dropout Monitor.

Launched by REAPER with low scheduling priority (`nice -n 19`) ONLY while recording.
- Finds the growing WAV file in --rec-dir using os.scandir (zero lsof overhead).
- Runs a causal 5 kHz treble-gap detector every 0.5s while recording.
- When REAPER writes --stop-file, runs a full-file pass to catch quiet dropouts,
  emits FINAL_DONE, and exits.

Optional Python dependencies for audio-file analysis: numpy, scipy, soundfile.
If not installed, exits cleanly with STATUS no-dsp (REAPER xrun detection still works).

Output protocol (tab-separated lines appended to --out):
  STATUS\t<message>
  HIT\t<source>\t<severity>\t<t_sec>\t<len_ms>\t<fall_db>\t<file_basename>
  FINAL_DONE\t<file_basename>
"""
import argparse
import os
import signal
import struct
import sys
import time

try:
    os.nice(19)
except OSError:
    pass

# Detection thresholds
GAP_FC = 5000.0
GAP_LEN = (2.2, 120.0)
GAP_ASK = 22.0
GAP_SURE = 46.0
GAP_BUF = 30.0
GAP_FLOOR = -62.0
GAP_SAME = 0.85

EVERY = 0.50   # seconds between disk reads
HOLD = 0.30    # seconds to hold before emitting (filters stop-click)
HEAD = 0.50    # ignore first 0.5s of recording
KEEP = 0.40    # seconds of lookback buffer
TAIL = 0.02    # seconds held back for next chunk
LONGEST_LIVE = 22.0  # ms max live gap length


def _db(x):
    import numpy as np
    return 20.0 * np.log10(np.maximum(x, 1e-12))


def _is_buffer_len(ms, sr, bsize=0, max_n=4):
    if bsize and bsize > 0 and sr > 0:
        unit = (bsize / float(sr)) * 1000.0
        return any(n * unit - 0.95 <= ms <= n * unit + 0.15 for n in range(1, max_n + 1))
    # Fallback when device block size is unknown: test common power-of-2 buffers at sr
    for bs in (128, 256, 512, 1024):
        unit = (bs / float(sr)) * 1000.0
        if any(n * unit - 0.95 <= ms <= n * unit + 0.15 for n in range(1, max_n + 1)):
            return True
    return False


def find_digital_zeros(x, sr, min_ms=1.5, max_ms=120.0):
    """Detect pure-digital flat silence dropouts (surrounded by audible audio > -50 dBFS)."""
    import numpy as np
    peak = np.max(np.abs(x), axis=1)
    is_zero = peak < 1e-6
    if not np.any(is_zero):
        return []
    padded = np.r_[False, is_zero, False]
    starts = np.where(padded[1:] & ~padded[:-1])[0]
    ends = np.where(~padded[1:] & padded[:-1])[0]
    min_s = int(round(sr * min_ms / 1000.0))
    max_s = int(round(sr * max_ms / 1000.0))
    win = int(round(sr * 0.015))
    out = []
    n = len(peak)
    for a, b in zip(starts, ends):
        ln = b - a
        if ln < min_s or ln > max_s or a < win or b + win >= n:
            continue
        pre_db = float(_db(peak[a - win : a].max()))
        post_db = float(_db(peak[b : b + win].max()))
        if pre_db > -50.0 and post_db > -50.0:
            out.append({
                "t": a / sr, "t1": b / sr, "len_ms": (ln / sr) * 1000.0,
                "fall": min(pre_db, post_db) + 120.0, "sure": True, "digital": True,
            })
    return out


def treble_env(x, sr, ms):
    import numpy as np
    from scipy.signal import butter, sosfiltfilt
    sos = butter(4, GAP_FC / (sr / 2.0), "highpass", output="sos")
    h = np.abs(sosfiltfilt(sos, x, axis=0))
    k = max(1, int(round(sr * ms / 1000.0)))
    n = len(h) // k
    return _db(h[: n * k].reshape(n, k, 2).max(1)), k / sr


def treble_gaps(x, sr):
    """Detect sudden dual-channel treble drops that recover quickly (analog-chain dropouts)."""
    import numpy as np
    from scipy.ndimage import maximum_filter1d
    E, st = treble_env(x, sr, 0.125)
    ms = st * 1000.0
    w = int(round(2.0 / ms))
    half = w // 2
    out = []
    for who, e in (("L+R", E.max(1)), ("L", E[:, 0]), ("R", E[:, 1])):
        n = len(e)
        if n <= 2 * w + 6:
            continue
        mx = maximum_filter1d(e, w)
        pre = np.r_[np.full(half + 1, -200.0), mx[: -(half + 1)]]
        near = np.max([np.r_[np.full(d, -200.0), e[:-d]] for d in range(1, 6)], axis=0)
        last = -1
        for i in np.where((pre > -52.0) & (e < pre - GAP_ASK) & (near > pre - 12.0))[0]:
            if i <= last or i < w or i >= n - w:
                continue
            ref = pre[i]
            stop = np.where(e[i : min(n - w, i + int(GAP_LEN[1] / ms) + 2)] >= ref - GAP_ASK + 4.0)[0]
            if not len(stop):
                continue
            j = i + int(stop[0])
            last = j
            length_ms = (j - i) * ms
            if not GAP_LEN[0] <= length_ms <= GAP_LEN[1]:
                continue
            after = e[j : j + w].max()
            floor = float(np.percentile(e[i + 3 : max(i + 4, j - 3)], 90))
            side = float(min(ref, after))
            if e[max(0, i - int(60.0 / ms)) : max(1, i - int(8.0 / ms))].max() < ref - 30.0:
                continue
            if after > max(-52.0, ref - 20.0) and e[j : j + 5].max() > after - 12.0 and side - floor >= GAP_ASK:
                out.append({
                    "t": i * st, "t1": j * st, "len_ms": length_ms,
                    "ch": who, "fall": side - floor, "side": side, "floor": floor,
                })
    merged = []
    for g in sorted(out, key=lambda g: (g["t"], g["ch"] != "L+R")):
        if not merged or g["t"] >= merged[-1]["t1"] + 0.0005:
            merged.append(g)
        elif g["ch"] == "L+R" and merged[-1]["ch"] != "L+R":
            merged[-1] = g
    return merged


def in_the_beat(x, sr, g, cache):
    """Return correlation (0-1) with any similar repeating musical stop elsewhere in the track."""
    import numpy as np
    from scipy.signal import butter, correlate, resample_poly, sosfiltfilt
    if not cache:
        y = sosfiltfilt(
            butter(4, [300.0 / 8000.0, 7000.0 / 8000.0], "bandpass", output="sos"),
            resample_poly(x.mean(1), 16000, sr),
        )
        cache["y"] = y
        cache["c"] = np.r_[0.0, np.cumsum(y ** 2)]
        E, cache["st"] = treble_env(x, sr, 0.25)
        cache["e"] = E.max(1)
    y, c, e, st = cache["y"], cache["c"], cache["e"], cache["st"]
    pad = g.get("pad", 0.06)
    a = max(0, int((g["t"] - pad) * 16000))
    s = y[a : int((g["t1"] + pad) * 16000)]
    if len(s) < 16 or len(y) <= len(s):
        return 0.0
    denom = np.sqrt(np.maximum(c[len(s) :] - c[: -len(s)], 1e-6) * (s ** 2).sum() + 1e-12)
    r = np.abs(correlate(y, s, "valid", method="fft")) / denom
    r[max(0, a - 1600) : a + 1600] = 0.0
    for _ in range(12):
        i = int(r.argmax())
        v = float(r[i])
        if v < GAP_SAME or "fall" not in g:
            return v
        t = g["t"] + (i - a) / 16000.0
        i0, i1 = int(t / st), int((t + g["len_ms"] / 1000.0) / st)
        if i0 > 10 and i1 < len(e):
            if e[i0 - 10 : i0].max() - np.percentile(e[i0 + 1 : max(i0 + 2, i1 - 1)], 75) >= max(15.0, g["fall"] - 14.0):
                return v
        r[max(0, i - 800) : i + 800] = 0.0
    return 0.0


def find_gaps_full(x, sr, bsize=0):
    """Full-file dropout scan (digital zero-runs + analog treble gaps) run once after stop."""
    cache = {}
    ev = []
    # 1. Pure-digital silence dropouts
    for z in find_digital_zeros(x, sr):
        ev.append({
            "t": z["t"], "t1": z["t1"], "len_ms": z["len_ms"],
            "fall": z["fall"], "sure": True, "n": 1,
        })
    # 2. Analog-chain treble-gap dropouts
    G = [g for g in treble_gaps(x, sr) if g["ch"] == "L+R"]
    for g in G:
        b = _is_buffer_len(g["len_ms"], sr, bsize, max_n=3) and g["floor"] <= GAP_FLOOR
        sure = g["fall"] >= GAP_SURE
        if not sure and not (b and g["fall"] >= GAP_BUF):
            continue
        if g["len_ms"] > 12.0 and any(
            abs(o["t"] - g["t"]) > 0.05 and abs(o["len_ms"] - g["len_ms"]) < 0.3 and o["fall"] > g["fall"] - 6.0
            for o in G
        ):
            continue
        if len(ev) < 40 and in_the_beat(x, sr, g, cache) >= GAP_SAME:
            continue
        e = {
            "t": g["t"], "t1": g["t1"], "len_ms": g["len_ms"],
            "fall": g["fall"], "sure": sure, "n": 1,
        }
        if ev and e["t"] - ev[-1]["t1"] <= 0.05:
            o = ev[-1]
            o.update(
                t1=e["t1"], n=o["n"] + 1,
                len_ms=max(o["len_ms"], e["len_ms"]),
                fall=max(o["fall"], e["fall"]),
                sure=o["sure"] or e["sure"],
            )
        else:
            ev.append(e)
    ev.sort(key=lambda item: item["t"])
    return ev


class LiveGap:
    """Causal streaming dropout detector for growing WAV recordings."""

    def __init__(self, sr, bsize=0):
        import numpy as np
        from scipy.signal import butter
        self.sr = sr
        self.bsize = bsize
        self.buf = np.zeros((0, 2))
        self.n = 0
        self.done = -1.0
        self.seen = []
        self.y = np.zeros(0, np.float32)
        self.k = max(1, sr // 16000)
        self.lp = butter(6, min(0.95, 7000.0 / (sr / 2.0)), output="sos")
        self.zl = np.zeros((self.lp.shape[0], 2))
        self.hp = butter(2, min(0.95, 300.0 / (sr / 2.0)), "highpass", output="sos")
        self.zh = np.zeros((self.hp.shape[0], 2))
        self.ph = 0

    def _past(self, x):
        import numpy as np
        from scipy.signal import sosfilt
        m = x.mean(1)
        m, self.zl = sosfilt(self.lp, m, zi=self.zl)
        m, self.zh = sosfilt(self.hp, m, zi=self.zh)
        self.y = np.r_[self.y, m[self.ph :: self.k].astype(np.float32)]
        self.ph = (self.ph - len(m)) % self.k

    def _alike(self, g):
        import numpy as np
        r16 = self.sr / self.k
        w = int(0.06 * r16)
        i = int(g["t"] * r16)
        n = int((g["t1"] - g["t"]) * r16)
        best = 0.0
        q = self.y[max(0, i - w) : i + n + w].astype(np.float64)
        L = i - max(0, i - w)
        if len(q) < 8:
            return 0.0
        for o in self.seen:
            if o["fall"] < g["fall"] - 14.0 or o["fall"] < 15.0 or g["t"] - o["t"] < 0.1:
                continue
            j = int(o["t"] * r16) - L
            p = self.y[max(0, j - 40) : j + len(q) + 40].astype(np.float64)
            if len(p) < len(q):
                continue
            c = np.r_[0.0, np.cumsum(p ** 2)]
            r = np.abs(np.correlate(p, q, "valid")) / np.sqrt(
                np.maximum(c[len(q) :] - c[: -len(q)], 1e-6) * (q ** 2).sum() + 1e-12
            )
            best = max(best, float(r.max()))
        return best

    def feed(self, x):
        import numpy as np
        if x.shape[1] == 1:
            x = np.repeat(x, 2, axis=1)
        x = x[:, :2]
        self.buf = np.vstack([self.buf, x])
        self.n += len(x)
        now = self.n / self.sr
        self._past(x)
        start = now - len(self.buf) / self.sr
        out = []
        # 1. Pure-digital silence dropouts
        for z in find_digital_zeros(self.buf, self.sr) if len(self.buf) > 0.05 * self.sr else []:
            z = dict(z, t=z["t"] + start, t1=z["t1"] + start)
            if z["t1"] > now - TAIL or z["t"] <= self.done:
                continue
            self.done = z["t1"]
            out.append(dict(z, buf=True, alike=0.0, found=now))
        # 2. Analog-chain treble-gap dropouts
        gaps = treble_gaps(self.buf, self.sr) if len(self.buf) > 0.05 * self.sr else []
        for g in gaps:
            if g["ch"] != "L+R":
                continue
            g = dict(g, t=g["t"] + start, t1=g["t1"] + start)
            if g["t1"] > now - TAIL or g["t"] <= self.done:
                continue
            if start > 0 and g["t"] < start + 0.07:
                continue
            self.done = g["t1"]
            max_live = max(LONGEST_LIVE, (self.bsize / float(self.sr) * 1000.0 * 4.0) if self.bsize > 0 else LONGEST_LIVE)
            sure = g["fall"] >= GAP_SURE and g["len_ms"] <= max_live
            b = _is_buffer_len(g["len_ms"], self.sr, self.bsize, max_n=4) and g["floor"] <= GAP_FLOOR
            ok = sure or (b and g["fall"] >= GAP_BUF)
            alike = self._alike(g) if ok else 0.0
            self.seen.append(g)
            if not ok or alike >= GAP_SAME:
                continue
            out.append(dict(g, sure=bool(sure), buf=bool(b), alike=alike, found=now))
        keep = int(KEEP * self.sr)
        self.buf = self.buf[-keep:]
        return out


def parse_wav_header(b):
    if len(b) < 12 or b[:4] not in (b"RIFF", b"RF64") or b[8:12] != b"WAVE":
        return None
    i = 12
    fmt = None
    while i + 8 <= len(b):
        cid = b[i : i + 4]
        n = struct.unpack("<I", b[i + 4 : i + 8])[0]
        if cid == b"fmt ":
            if i + 8 + min(n, 40) > len(b):
                return None
            tag, ch, sr, _, _, bits = struct.unpack("<HHIIHH", b[i + 8 : i + 24])
            if tag == 0xFFFE and n >= 26:
                tag = struct.unpack("<H", b[i + 32 : i + 34])[0]
            fmt = (ch, sr, bits, tag == 3)
        elif cid == b"data":
            return fmt + (i + 8,) if fmt else None
        i += 8 + n + (n & 1)
    return None


def decode_pcm(raw, ch, bits, is_float):
    import numpy as np
    if is_float:
        dtype = "<f4" if bits == 32 else "<f8"
        x = np.frombuffer(raw, dtype).astype(np.float64)
    elif bits == 24:
        a = np.frombuffer(raw, np.uint8).reshape(-1, 3).astype(np.int32)
        x = ((a[:, 0] << 8 | a[:, 1] << 16 | a[:, 2] << 24) >> 8) / 8388608.0
    else:
        x = np.frombuffer(raw, f"<i{bits // 8}") / float(1 << (bits - 1))
    return x.reshape(-1, ch)


def find_newest_wav(rec_dir, since_time):
    """Find the most recently modified WAV file created since recording started (any track name)."""
    if not rec_dir or not os.path.isdir(rec_dir):
        return None
    best = None
    try:
        with os.scandir(rec_dir) as it:
            for entry in it:
                name = entry.name
                if not name.lower().endswith(".wav") or name.startswith("."):
                    continue
                try:
                    st = entry.stat()
                except OSError:
                    continue
                if st.st_mtime < since_time - 2.0:
                    continue
                cand = (st.st_mtime, entry.path)
                if best is None or cand[0] > best[0]:
                    best = cand
    except OSError:
        return None
    return best[1] if best is not None else None


class Emitter:
    def __init__(self, out_path):
        self.f = open(out_path, "a", encoding="utf-8")

    def emit(self, *fields):
        line = "\t".join(str(x).replace("\t", " ").replace("\n", " ") for x in fields)
        self.f.write(line + "\n")
        self.f.flush()

    def close(self):
        try:
            self.f.close()
        except OSError:
            pass


def read_stop_file(stop_file):
    if not os.path.exists(stop_file):
        return None
    try:
        with open(stop_file, "r", encoding="utf-8") as sf:
            return sf.read().strip()
    except OSError:
        return ""


def run_final_scan(wav_path, emit, bsize=0):
    if not wav_path or not os.path.isfile(wav_path):
        return
    try:
        import numpy as np
        import soundfile as sf
        x, sr = sf.read(wav_path, dtype="float64", always_2d=True)
        if len(x) < int(sr * 1.0):
            return
        if x.shape[1] == 1:
            x = np.repeat(x, 2, axis=1)
        x = x[:, :2]
        dur = len(x) / sr
        for g in find_gaps_full(x, sr, bsize=bsize):
            if g["t"] < HEAD or g["t1"] > dur - 0.35:
                continue
            sev = "red" if g.get("sure") else "yellow"
            emit(
                "HIT", "final", sev,
                f"{g['t']:.4f}", f"{g['len_ms']:.1f}", f"{g['fall']:.1f}",
                os.path.basename(wav_path),
            )
    except Exception as exc:
        emit("STATUS", f"final-scan-err: {exc}")


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--rec-dir", required=True)
    ap.add_argument("--out", required=True)
    ap.add_argument("--stop-file", required=True)
    ap.add_argument("--pid-file", default="")
    ap.add_argument("--since", type=float, default=0.0)
    ap.add_argument("--bsize", type=int, default=0)
    ap.add_argument("--final-scan", action="store_true")
    args = ap.parse_args()

    if args.pid_file:
        try:
            with open(args.pid_file, "w", encoding="utf-8") as pf:
                pf.write(str(os.getpid()))
        except OSError:
            pass

    emitter = Emitter(args.out)
    emit = emitter.emit

    # Verify optional DSP libraries
    try:
        import numpy  # noqa: F401
        import scipy.signal  # noqa: F401
        import soundfile  # noqa: F401
    except ImportError:
        emit("STATUS", "xrun-only (install numpy/scipy/soundfile for audio scan)")
        emit("FINAL_DONE", "")
        emitter.close()
        return

    stop_requested = False

    def _on_term(*_):
        nonlocal stop_requested
        stop_requested = True

    signal.signal(signal.SIGTERM, _on_term)
    signal.signal(signal.SIGINT, _on_term)

    since = args.since if args.since > 0 else time.time()
    emit("STATUS", "watching")

    wav_path = None
    f = None
    hdr = None
    live = None
    pos = 0
    fr = 0
    ch = sr = bits = 0
    is_float = False
    off = 0
    held = []
    start_search = time.time()

    try:
        while not stop_requested:
            stopped = read_stop_file(args.stop_file)
            if stopped is not None:
                final_path = stopped if stopped else wav_path
                if f is not None:
                    try:
                        f.close()
                    except OSError:
                        pass
                    f = None
                if args.final_scan and final_path:
                    emit("STATUS", "final-scan")
                    time.sleep(0.25)
                    run_final_scan(final_path, emit, bsize=args.bsize)
                emit("FINAL_DONE", os.path.basename(final_path or ""))
                break

            if wav_path is None:
                wav_path = find_newest_wav(args.rec_dir, since)
                if wav_path is None:
                    time.sleep(0.3)
                    continue
                try:
                    f = open(wav_path, "rb")
                except OSError:
                    wav_path = None
                    time.sleep(0.3)
                    continue

            if hdr is None:
                try:
                    f.seek(0)
                    hdr = parse_wav_header(f.read(65536))
                except OSError:
                    hdr = None
                if hdr is None:
                    time.sleep(0.25)
                    continue
                ch, sr, bits, is_float, off = hdr
                fr = ch * (bits // 8)
                pos = off
                live = LiveGap(sr, bsize=args.bsize)
                emit("STATUS", f"file:{os.path.basename(wav_path)}")

            try:
                size = os.path.getsize(wav_path)
            except OSError:
                time.sleep(EVERY)
                continue

            avail = ((size - pos) // fr) * fr
            if avail > 0:
                f.seek(pos)
                raw = f.read(avail)
                usable = (len(raw) // fr) * fr
                if usable > 0:
                    pos += usable
                    x = decode_pcm(raw[:usable], ch, bits, is_float)
                    for a in range(0, len(x), sr):
                        for e in live.feed(x[a : a + sr]):
                            held.append((time.time(), e))

            done = (pos - off) / fr / sr
            for item in list(held):
                w, e = item
                if time.time() - w < HOLD or done < e["t1"] + 0.2:
                    continue
                held.remove(item)
                if e["t"] < HEAD:
                    continue
                sev = "red" if e.get("sure") else "yellow"
                emit(
                    "HIT", "audio", sev,
                    f"{e['t']:.4f}", f"{e['len_ms']:.1f}", f"{e['fall']:.1f}",
                    os.path.basename(wav_path),
                )

            time.sleep(EVERY)
    finally:
        if f is not None:
            try:
                f.close()
            except OSError:
                pass
        emitter.close()


if __name__ == "__main__":
    main()
