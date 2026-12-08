"""Explicit offline provider fixture: accepts real PCM, emits labeled synthetic text."""
from uuid import uuid4

from .openAiStream import TranscriptionStream, logger


class MeterTestStream(TranscriptionStream):
    async def start(self) -> None:
        self.active = True
        self.test_stream_id = uuid4().hex
        logger.warning('[sermo-meter-test] simulated provider started; no OpenAI connection')

    async def push(self, chunk: bytes) -> None:
        if not self.active or len(chunk) < 2 or len(chunk) > 19200 or len(chunk) % 2:
            raise ValueError('Expected nonempty <=19200-byte even-length PCM16 frames')
        self.buffered_bytes += len(chunk)
        self.frames_sent += 1

    async def commit(self) -> None:
        if not self.active:
            return
        count = self.buffered_bytes
        self.buffered_bytes = 0
        if count < 4800:
            return
        self.commits_sent += 1
        self.final_events += 1
        text = f'[METER TEST — simulated speech {self.commits_sent}]'
        await self._meter_turn({'type': 'conversation.item.input_audio_transcription.completed',
                                'item_id': f'test-{self.test_stream_id}-{self.commits_sent}',
                                'usage': {'type': 'duration', 'seconds': count / 48000}})
        await self.on_complete(text)

    async def stop(self) -> None:
        if self.active:
            try:
                await self.commit()
            finally:
                self.active = False
        logger.info('[sermo-meter-test] simulated provider stopped frames=%s turns=%s', self.frames_sent, self.commits_sent)
