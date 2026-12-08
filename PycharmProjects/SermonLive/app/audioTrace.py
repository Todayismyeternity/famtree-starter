"""Local-only PCM16 signal diagnostics for SermonLive microphone debugging.

No speech audio is persisted unless SERMON_ASR_CAPTURE_WAV=true AND
SERMON_LOCAL_TEST_MODE=true on a loopback WebSocket connection.
"""
from __future__ import annotations

import math
import re
import sys
import time
import wave
from array import array
from pathlib import Path


class AudioSignalTrace:
    max_capture_bytes = 24000 * 2 * 15

    def __init__(self, enabled_capture: bool = False):
        self.enabled_capture = enabled_capture
        self.frames = 0
        self.bytes = 0
        self.total_samples = 0
        self.total_squares = 0.0
        self.total_peak = 0.0
        self.phrase_samples = 0
        self.phrase_squares = 0.0
        self.phrase_peak = 0.0
        self.capture = bytearray()

    def add(self, pcm16: bytes) -> None:
        if not pcm16 or len(pcm16) % 2:
            raise ValueError('PCM16 audio must contain an even number of bytes')
        samples = array('h')
        samples.frombytes(pcm16)
        if sys.byteorder != 'little':
            samples.byteswap()
        squares = sum(float(sample) * sample for sample in samples)
        peak = max(abs(int(sample)) for sample in samples) / 32768.0
        self.frames += 1
        self.bytes += len(pcm16)
        self.total_samples += len(samples)
        self.total_squares += squares
        self.total_peak = max(self.total_peak, peak)
        self.phrase_samples += len(samples)
        self.phrase_squares += squares
        self.phrase_peak = max(self.phrase_peak, peak)
        if self.enabled_capture and len(self.capture) < self.max_capture_bytes:
            take = min(self.max_capture_bytes - len(self.capture), len(pcm16))
            self.capture.extend(pcm16[:take])

    @staticmethod
    def _summary(samples: int, squares: float, peak: float) -> dict:
        rms = math.sqrt(squares / samples) / 32768 if samples else 0.0
        return {'seconds': round(samples / 24000.0, 2), 'rms': round(rms, 5),
                'peak': round(peak, 5), 'speech_level': 'low' if rms < 0.003 else 'present'}

    def total(self) -> dict:
        return self._summary(self.total_samples, self.total_squares, self.total_peak)

    def finish_phrase(self) -> dict:
        result = self._summary(self.phrase_samples, self.phrase_squares, self.phrase_peak)
        self.phrase_samples = 0
        self.phrase_squares = 0.0
        self.phrase_peak = 0.0
        return result

    def save_capture(self, socket_label: str) -> Path | None:
        if not self.enabled_capture or not self.capture:
            return None
        directory = Path(__file__).resolve().parent.parent / 'debugAudio'
        directory.mkdir(mode=0o700, exist_ok=True)
        suffix = re.sub('[^a-zA-Z0-9]', '', socket_label)[:24]
        path = directory / f'microphone-{int(time.time())}-{suffix}.wav'
        with wave.open(str(path), 'wb') as audio_file:
            audio_file.setnchannels(1)
            audio_file.setsampwidth(2)
            audio_file.setframerate(24000)
            audio_file.writeframes(self.capture)
        self.capture.clear()
        return path
