"""Localhost live runtime settings. IntegriByte Studio owns durable records."""
from __future__ import annotations

import os
from dataclasses import dataclass
from pathlib import Path

from dotenv import load_dotenv

ROOT = Path(__file__).resolve().parent.parent
load_dotenv(ROOT / '.env')


@dataclass(frozen=True)
class Settings:
    redis_url: str
    require_redis: bool
    allowed_origins: tuple[str, ...]
    openai_api_key: str
    transcribe_model: str
    translate_model: str
    translate_enabled: bool
    max_translation_languages: int
    studio_api_url: str
    studio_installation_key: str
    studio_sync: bool
    local_test_mode: bool = False


def settings_from_env() -> Settings:
    return Settings(
        redis_url=os.getenv('SERMON_REDIS_URL', '').strip(),
        require_redis=os.getenv('SERMON_REQUIRE_REDIS', 'false').lower() == 'true',
        allowed_origins=tuple(x.strip() for x in os.getenv(
            'SERMON_ALLOWED_ORIGINS',
            'http://localhost:5377,http://127.0.0.1:5377').split(',') if x.strip()),
        openai_api_key=os.getenv('OPENAI_API_KEY', '').strip(),
        transcribe_model=os.getenv('SERMON_TRANSCRIBE_MODEL', 'gpt-live-transcribe'),
        translate_model=os.getenv('SERMON_TRANSLATE_MODEL', 'gpt-5-mini'),
        translate_enabled=os.getenv('SERMON_TRANSLATE_ENABLED', 'true').lower() == 'true',
        max_translation_languages=int(os.getenv('SERMON_MAX_TRANSLATION_LANGUAGES', '4')),
        studio_api_url=os.getenv('SERMON_STUDIO_API_URL', 'https://api.integribyte.io').rstrip('/'),
        studio_installation_key=os.getenv('SERMON_STUDIO_INSTALLATION_KEY', '').strip(),
        studio_sync=os.getenv('SERMON_STUDIO_SYNC', 'false').lower() == 'true',
        local_test_mode=os.getenv('SERMON_LOCAL_TEST_MODE', 'false').lower() == 'true',
    )
