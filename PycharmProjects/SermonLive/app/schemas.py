"""Sermo runtime request schemas. API payloads stay snake_case."""
from pydantic import BaseModel, Field
from typing import Any, Literal


class ChannelRequest(BaseModel):
    channel_key: str | None = Field(default=None, pattern=r'^[A-Za-z0-9_-]{20,64}$')
    capabilities: Any = None
    title: str = Field(min_length=1, max_length=250)
    passage: str = Field(default='', max_length=500)
    speaker: str = Field(default='', max_length=120)
    source_language: str = Field(default='en', max_length=5)
    sermon_series: str | None = Field(default=None, max_length=250)
    sermon_category: Literal['sermon', 'bible_study', 'devotional', 'evangelistic', 'teaching', 'other'] | None = None
    description: str | None = Field(default=None, max_length=4000)
    church_name: str | None = Field(default=None, max_length=250)
    location_name: str | None = Field(default=None, max_length=250)

    def recording_metadata(self) -> dict[str, str]:
        keys = ('sermon_series', 'sermon_category', 'description', 'church_name', 'location_name')
        return {key: value.strip() for key in keys if (value := getattr(self, key)) and value.strip()}


class SegmentRequest(BaseModel):
    source_text: str = Field(min_length=1, max_length=6000)


class RevisionRequest(BaseModel):
    language: str
    text: str = Field(min_length=1, max_length=6000)
    reason: str = Field(default='Speaker correction', max_length=500)


class StatusRequest(BaseModel):
    status: str
    # Optional untrusted library metadata; validate separately so malformed timing
    # cannot prevent previously authorized work from finalizing.
    recording_lifecycle: Any = None
