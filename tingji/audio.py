"""解码、人声检测（Silero VAD）、编码。全部 16 kHz 单声道 float32。"""
import subprocess

import numpy as np

from .config import MODELS, settings

SR = 16000
FFMPEG = "/opt/homebrew/bin/ffmpeg"
_vad_cfg = None


def decode(path, start_s=None, dur_s=None):
    cmd = [FFMPEG, "-nostdin", "-loglevel", "error"]
    if start_s is not None:
        cmd += ["-ss", f"{start_s:.3f}"]
    if dur_s is not None:
        cmd += ["-t", f"{dur_s:.3f}"]
    cmd += ["-i", str(path), "-ac", "1", "-ar", str(SR), "-f", "f32le", "-"]
    out = subprocess.run(cmd, capture_output=True, check=True).stdout
    return np.frombuffer(out, dtype=np.float32).copy()


def decode_to_file(path, out):
    """整条解成 16 kHz 单声道 float32 裸数据写进文件。长录音（录音豆）用 np.memmap 读，不一次占内存"""
    subprocess.run([FFMPEG, "-nostdin", "-loglevel", "error", "-y", "-i", str(path), "-ac", "1", "-ar", str(SR), "-f", "f32le", str(out)],
                   capture_output=True, check=True)


def encode_mp3(samples, path):
    pcm = np.clip(samples, -1, 1).astype(np.float32).tobytes()
    subprocess.run([FFMPEG, "-nostdin", "-loglevel", "error", "-y", "-f", "f32le", "-ar", str(SR), "-ac", "1", "-i", "-",
                    "-b:a", "32k", str(path)], input=pcm, check=True)


def speech_segments(samples, pad_s=0.3, buffer_s=None):
    """返回 [(开始秒, 结束秒)]，前后各留 pad_s 秒，重叠的合并。
    buffer_s：检测器缓冲多少秒；默认整段那么长，几小时的录音要给个上限（一句最长 30 秒，120 秒够用）"""
    import sherpa_onnx
    global _vad_cfg
    if _vad_cfg is None:
        c = sherpa_onnx.VadModelConfig()
        c.silero_vad.model = str(MODELS / "silero_vad.onnx")
        c.silero_vad.threshold = settings()["vad_threshold"]
        c.silero_vad.min_silence_duration = 0.5
        c.silero_vad.min_speech_duration = 0.25
        c.silero_vad.max_speech_duration = 30
        c.sample_rate = SR
        _vad_cfg = c
    vad = sherpa_onnx.VoiceActivityDetector(_vad_cfg, buffer_size_in_seconds=buffer_s or max(30, len(samples) / SR + 5))
    win = _vad_cfg.silero_vad.window_size
    segs = []

    def drain():
        while not vad.empty():
            f = vad.front
            segs.append((f.start / SR, (f.start + len(f.samples)) / SR))
            vad.pop()

    for i in range(0, len(samples) - win + 1, win):
        vad.accept_waveform(samples[i:i + win])
        drain()
    vad.flush()
    drain()
    total = len(samples) / SR
    merged = []
    for a, b in segs:
        a, b = max(0.0, a - pad_s), min(total, b + pad_s)
        if merged and a <= merged[-1][1]:
            merged[-1] = (merged[-1][0], max(merged[-1][1], b))
        else:
            merged.append((a, b))
    return merged
