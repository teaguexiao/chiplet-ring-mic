#!/usr/bin/env python3
"""Generate Tests/RingCoreTests/Fixtures/ima-reference.json.

Independent textbook IMA-ADPCM decoder (high nibble first, state carried across packets), run on a
synthetic input: every byte value 0..255 followed by 12 ab 99 77. "stereo" uses the ring's layout:
one ADPCM byte for the left channel, then one for the right, high nibble first.
No recordings and no third-party code are involved.
"""
import json, os, struct

STEPS = [7,8,9,10,11,12,13,14,16,17,19,21,23,25,28,31,34,37,41,45,50,55,60,66,73,80,88,97,107,118,130,143,157,173,190,
         209,230,253,279,307,337,371,408,449,494,544,598,658,724,796,876,963,1060,1166,1282,1411,1552,1707,1878,2066,2272,
         2499,2749,3024,3327,3660,4026,4428,4871,5358,5894,6484,7132,7845,8630,9493,10442,11487,12635,13899,15289,16818,
         18500,20350,22385,24623,27086,29794,32767]
ADJ = [-1, -1, -1, -1, 2, 4, 6, 8]

class State:
    def __init__(self): self.sample, self.index = 0, 0
    def nibble(self, n):
        step = STEPS[self.index]
        diff = step >> 3
        if n & 1: diff += step >> 2
        if n & 2: diff += step >> 1
        if n & 4: diff += step
        self.sample = max(-32768, min(32767, self.sample - diff if n & 8 else self.sample + diff))
        self.index = max(0, min(88, self.index + ADJ[n & 7]))
        return self.sample

def mono(data, st):
    out = []
    for b in data: out += [st.nibble(b >> 4), st.nibble(b & 15)]
    return out

def stereo(data, l, r):
    out = []
    for i in range(0, len(data) - 1, 2):
        a, b = data[i], data[i + 1]
        out += [l.nibble(a >> 4), r.nibble(b >> 4), l.nibble(a & 15), r.nibble(b & 15)]
    return out

inp = bytes(range(256)) + bytes.fromhex("12ab9977")
s = State(); m = mono(inp[:256], s) + mono(inp[256:], s)          # state continues across the two "packets"
l, r = State(), State(); st = stereo(inp[:256], l, r) + stereo(inp[256:], l, r)
pcm = lambda xs: struct.pack("<%dh" % len(xs), *xs).hex()
out = os.path.join(os.path.dirname(__file__), "..", "Tests", "RingCoreTests", "Fixtures", "ima-reference.json")
json.dump({"input": inp.hex(), "mono": pcm(m), "stereo": pcm(st)}, open(out, "w"), indent=1)
print("wrote", os.path.normpath(out))
