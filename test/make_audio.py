"""產生測試音檔：喇叭放音樂與影片人聲，經過模擬的房間後和說話聲混在一起。"""
import wave
from pathlib import Path

import numpy as np

DATA, SR = Path(__file__).parent / "data", 48000
rng = np.random.default_rng(0)

def load(name):
    with wave.open(str(DATA / name)) as w:
        return np.frombuffer(w.readframes(w.getnframes()), np.int16).astype(np.float32) / 32768

def save(name, x):
    with wave.open(str(DATA / name), "wb") as w:
        w.setnchannels(1); w.setsampwidth(2); w.setframerate(SR)
        w.writeframes((np.clip(x, -1, 1) * 32767).astype(np.int16).tobytes())

def music(n):
    out, beat = np.zeros(n), SR // 2
    for i in range(0, n, beat):
        root = [220, 174.6, 261.6, 196][(i // (beat * 4)) % 4]
        k = np.arange(min(beat, n - i)) / SR
        for ratio in (0.5, 1, 1.25, 1.5, 2):
            for h in range(1, 6):
                out[i:i + len(k)] += np.sin(2 * np.pi * root * ratio * h * k) * np.exp(-3 * k) / h / 5
        out[i:i + len(k)] += 1.5 * np.sin(2 * np.pi * 60 * k) * np.exp(-25 * k)
        out[i:i + len(k)] += 0.5 * rng.standard_normal(len(k)) * np.exp(-40 * k)
    return out / np.abs(out).max() * 0.5

def room(ref, delay_ms=60):
    n = SR // 4
    ir = rng.standard_normal(n) * np.exp(-6.9 * np.arange(n) / n) * 0.12
    ir[0] = 1
    echo = np.convolve(np.tanh(1.5 * ref) / 1.5, ir)      # tanh：小喇叭的非線性失真
    return np.concatenate([np.zeros(delay_ms * SR // 1000), echo])[:len(ref)]

near, far = load("near.wav"), load("far.wav")
quiet = 8 * SR                                            # 前 8 秒只有音樂
n = max(quiet + len(near) + SR, 16 * SR)
speech = np.zeros(n)
speech[quiet:quiet + len(near)] = near * 0.5
ref = music(n)
for i in range(SR, n - len(far), len(far) + SR):
    ref[i:i + len(far)] += far * 0.6
ref *= 0.8 / np.abs(ref).max()
echo, talk = room(ref), slice(quiet, quiet + len(near))
echo *= np.sqrt(np.mean(speech[talk] ** 2) / np.mean(echo[talk] ** 2))   # 音樂和人聲一樣大聲
save("mic48.wav", speech + echo + 1e-4 * rng.standard_normal(n))
save("ref48.wav", ref)
save("voice48.wav", speech)
save("other48.wav", np.tile(room(load("other.wav")) * 0.3, 3))
