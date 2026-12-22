"""Re-decode payload.bin per push burst into WAVs at the measured ring sample rate (no samples dropped).
Usage: redecode.py <capture_dir> [rate]. Writes burst-<n>-<rate>hz.wav; rate default = fitted from packets.csv."""
import sys, csv, wave, numpy as np
d = sys.argv[1]
rows = list(csv.DictReader(open(f"{d}/packets.csv")))
pay = open(f"{d}/payload.bin", "rb").read()
steps = [7,8,9,10,11,12,13,14,16,17,19,21,23,25,28,31,34,37,41,45,50,55,60,66,73,80,88,97,107,118,130,143,157,173,190,209,230,253,279,307,337,371,408,449,494,544,598,658,724,796,876,963,1060,1166,1282,1411,1552,1707,1878,2066,2272,2499,2749,3024,3327,3660,4026,4428,4871,5358,5894,6484,7132,7845,8630,9493,10442,11487,12635,13899,15289,16818,18500,20350,22385,24623,27086,29794,32767]
adj = [-1,-1,-1,-1,2,4,6,8]
def dec(b):
    s = i = 0; out = np.empty(len(b) * 2, np.int16); k = 0
    for byte in b:
        for nib in (byte >> 4, byte & 15):
            st = steps[i]; dl = st >> 3
            if nib & 1: dl += st >> 2
            if nib & 2: dl += st >> 1
            if nib & 4: dl += st
            s = max(-32768, min(32767, s - dl if nib & 8 else s + dl)); i = max(0, min(88, i + adj[nib & 7]))
            out[k] = s; k += 1
    return out
off = 0; bursts = {}
for r in rows:
    n = (int(r["frames"])) // 2
    bursts.setdefault(r["burst"], []).append((int(r["seq"]), float(r["arrival_ms"]), pay[off:off + n])); off += n
for b, pk in bursts.items():
    seq = np.array([p[0] for p in pk], float); t = np.array([p[1] for p in pk]) / 1000
    rate = float(sys.argv[2]) if len(sys.argv) > 2 else (200 / np.polyfit(seq, t, 1)[0] if len(pk) > 50 else 8000)
    pcm = dec(b"".join(p[2] for p in pk))
    name = f"{d}/burst-{b}-{int(round(rate))}hz.wav"
    w = wave.open(name, "wb"); w.setnchannels(1); w.setsampwidth(2); w.setframerate(int(round(rate))); w.writeframes(pcm.tobytes()); w.close()
    print(f"{name}: {len(pk)} pkts, {len(pcm)} samples, {len(pcm)/rate:.2f}s, first arrival {t[0]:.3f}s")
