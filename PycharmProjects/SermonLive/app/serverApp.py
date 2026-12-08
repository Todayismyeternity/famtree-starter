"""SermonLive localhost WebSocket bridge. Static data belongs in Studio."""
from __future__ import annotations

import asyncio
import hashlib
import json
import logging
import os
import re
import time
from contextlib import asynccontextmanager
from dataclasses import replace
from ipaddress import ip_address
from pathlib import Path
from typing import Any, Callable

from fastapi import Depends, FastAPI, Header, HTTPException, Request, WebSocket, WebSocketDisconnect
from fastapi.middleware.cors import CORSMiddleware
from pydantic import BaseModel, Field

from .audioTrace import AudioSignalTrace
from .channelStore import Store
from .config import Settings, settings_from_env
from .liveHub import LiveHub
from .openAiStream import TranscriptionStream
from .financialDispatch import FinancialDispatch, FinancialTranscriptionStream
from .meterTestStream import MeterTestStream
from .studioAdapter import StudioAdapter
from .archiveSync import ArchiveSync
from .studioIdentity import StudioIdentityError, StudioVerifier
from .translationService import LANGUAGES, TranslationService
from .usageMeter import UsageMeter
from .roomUsage import RoomUsage
from .usagePricing import AUDIO_RATES, TEXT_RATES
from .studioSettlementClient import StudioSettlementClient
from .usageSettlement import UsageSettlement

from .schemas import ChannelRequest, SegmentRequest, RevisionRequest, StatusRequest
from .features.account.routes import register_account_routes
from .features.donations.routes import register_donation_routes
from .features.listener.routes import register_listener_routes
from .features.speaker.routes import register_speaker_routes
from .features.transcripts.routes import register_transcript_routes
from .features.transcripts.deleteRoutes import register_delete_routes
from .features.live.routes import register_live_routes

logger = logging.getLogger('uvicorn.error')

# Only loopback browser origins are flexible in the localhost pilot. Remote
# origins continue to require an explicit SERMON_ALLOWED_ORIGINS entry.
LOOPBACK_ORIGIN_PATTERN = r'https?://(?:localhost|127\.0\.0\.1|\[::1\])(?::[0-9]{1,5})?'
LOOPBACK_ORIGIN_REGEX = re.compile(rf'^{LOOPBACK_ORIGIN_PATTERN}$')
LOCAL_TEST_SPEAKER_TOKEN = 'sermon-live-local-test-speaker-v1'
LOCAL_TEST_LISTENER_TOKEN = 'sermon-live-local-test-listener-v1'
LOCAL_TEST_SPEAKER_EMAIL = 'speaker@sermon.test'


def is_loopback_address(value: str) -> bool:
    if value == 'localhost':
        return True
    try:
        return ip_address(value).is_loopback
    except ValueError:
        return False


def create_app(settings: Settings | None = None, store: Store | None = None,
               hub: LiveHub | None = None, studio: StudioAdapter | None = None,
               studio_verifier: Callable[[str], dict[str, Any]] | None = None,
               transcriber_factory: Callable[..., TranscriptionStream] | None = None) -> FastAPI:
    config = settings or settings_from_env()
    room_key = os.getenv('SERMO_ROOM_KEY', '')
    meter_test_mode = os.getenv('SERMON_METER_TEST_MODE', 'false').strip().lower() == 'true'
    journal_dir = Path(os.getenv('SERMON_USAGE_DIAGNOSTICS_DIR') or Path(__file__).resolve().parent.parent / 'usageDiagnostics')
    if meter_test_mode:
        # Preserve Studio identity verification, but do not archive synthetic captions.
        config = replace(config, studio_sync=False)
        journal_dir = journal_dir.with_name(journal_dir.name + 'Test')
        logger.warning('[sermo-meter-test] OFFLINE TEST MODE: simulated provider, no Studio archive writes, journal=%s', journal_dir)
    financial_room = os.getenv('SERMO_FINANCIAL_ROOM', 'false') == 'true'
    credit_enabled = os.getenv('SERMON_CREDIT_SETTLEMENT_ENABLED', 'false').strip().lower() == 'true'
    if credit_enabled and (meter_test_mode or not config.studio_sync or config.transcribe_model not in AUDIO_RATES):
        raise ValueError('Credit settlement requires real provider, Studio persistence and supported transcription model')
    if financial_room and (not room_key or credit_enabled or meter_test_mode or not config.studio_sync or not config.openai_api_key or transcriber_factory is not None):
        raise ValueError('Financial room requires real providers, Studio persistence and the dedicated runtime')
    financial = FinancialDispatch() if financial_room else None
    credit_translation = os.getenv('SERMON_CREDIT_TRANSLATION_ENABLED', 'false').strip().lower() == 'true'
    if credit_enabled and not credit_translation:
        config = replace(config, translate_enabled=False)
    if credit_enabled and config.translate_enabled and config.translate_model not in TEXT_RATES:
        raise ValueError('Credit translation requires a supported priced model')
    state = store or Store()
    broadcaster = hub or LiveHub(config.redis_url, config.require_redis)
    studio_adapter = studio or StudioAdapter(config.studio_api_url, config.studio_installation_key, config.studio_sync)
    archive_sync = ArchiveSync(studio_adapter, state)
    usage = UsageMeter(broadcaster, audio_model=config.transcribe_model, text_model=config.translate_model,
                       show_provider_costs=os.getenv('SERMON_SHOW_PROVIDER_COSTS', 'false').lower() == 'true',
                       journal_dir=None if room_key and not credit_enabled else journal_dir, simulated=meter_test_mode,
                       capture_evidence=bool(room_key) and not credit_enabled,
                       installation_key=config.studio_installation_key,
                       recording_ref=lambda key: archive_sync.channels[key].channel_ref if key in archive_sync.channels else None)
    credits = (UsageSettlement(usage, StudioSettlementClient(config.studio_api_url, config.studio_installation_key,
                    os.getenv('SERMON_STUDIO_SERVER_KEY', '').strip()), config.transcribe_model,
                    AUDIO_RATES[config.transcribe_model]) if credit_enabled else None)
    room_usage = RoomUsage(usage, room_key) if room_key else None
    if room_usage is not None:
        broadcaster.usage = room_usage
    translations = TranslationService(state, broadcaster, config.openai_api_key, config.translate_model,
                                      config.translate_enabled, config.max_translation_languages, usage=usage, simulated=meter_test_mode, credits=credits, financial=financial)
    verify_identity = studio_verifier or StudioVerifier(config.studio_api_url, config.studio_installation_key).verify
    make_transcriber = MeterTestStream if meter_test_mode else (transcriber_factory or TranscriptionStream)
    if financial is not None:
        def make_transcriber(*args, **kwargs):
            return FinancialTranscriptionStream(*args, financial=financial, **kwargs)

    @asynccontextmanager
    async def lifespan(app: FastAPI):
        await broadcaster.start()
        archive_task = asyncio.create_task(archive_sync.run()) if config.studio_sync else None
        usage_task = asyncio.create_task(usage.run())
        credit_task = asyncio.create_task(credits.run()) if credits else None
        try:
            yield
        finally:
            if archive_task is not None:
                archive_task.cancel()
                await asyncio.gather(archive_task, return_exceptions=True)
            tasks = list(translations.tasks)
            for task in tasks:
                task.cancel()
            await asyncio.gather(*tasks, return_exceptions=True)
            await translations.close()
            if financial is not None:
                await financial.close()
            usage_task.cancel()
            await asyncio.gather(usage_task, return_exceptions=True)
            await usage.retry()
            if credit_task is not None:
                credit_task.cancel()
                await asyncio.gather(credit_task, return_exceptions=True)
            await broadcaster.close()

    app = FastAPI(title='SermonLive localhost runtime', version='0.1.0', lifespan=lifespan)
    app.add_middleware(CORSMiddleware, allow_origins=list(config.allowed_origins),
                       allow_origin_regex=None if room_key else rf'^{LOOPBACK_ORIGIN_PATTERN}$',
                       allow_credentials=False, allow_methods=['GET', 'POST'],
                       allow_headers=['Authorization', 'Content-Type'])
    app.state.store = state
    app.state.hub = broadcaster
    app.state.studio = studio_adapter
    app.state.archive_sync = archive_sync
    app.state.usage = usage
    app.state.credits = credits

    # A short in-process cache limits certificate lookups and repeat signature
    # checks. Cache is bounded by token expiration; no password or token is stored
    # in the cache key. Tokens remain subject to expiry and tenant checks.
    verified_cache: dict[str, tuple[float, dict[str, Any]]] = {}
    session_leases: dict[tuple[str, str], float] = {}

    def local_test_access(remote: str, host: str, origin: str | None) -> bool:
        # Explicit test flag only. Never accept hardcoded speaker identities on
        # a public hostname or non-local browser origin.
        test_server = remote == 'testclient' and host == 'testserver'
        direct_local = is_loopback_address(remote) and is_loopback_address(host)
        # Docker Desktop maps host-loopback traffic through a private bridge IP.
        # This exception is opt-in via compose.local.yaml and requires a loopback
        # Host and Origin plus a private peer. The Compose port is bound to
        # 127.0.0.1 only. NEVER use the override in a public deployment.
        docker_proxy = False
        if os.getenv('SERMON_DOCKER_LOCAL_TEST_PROXY', 'false').lower() == 'true':
            try:
                peer = ip_address(remote)
                docker_proxy = (peer.is_private and not peer.is_loopback
                    and not peer.is_link_local and not peer.is_multicast
                    and is_loopback_address(host)
                    and origin is not None and bool(LOOPBACK_ORIGIN_REGEX.fullmatch(origin)))
            except ValueError:
                pass
        return (config.local_test_mode and (test_server or direct_local or docker_proxy)
                and (origin is None or bool(LOOPBACK_ORIGIN_REGEX.fullmatch(origin))))

    async def verified_speaker(token: str, local_allowed: bool = False) -> str | None:
        if token == LOCAL_TEST_SPEAKER_TOKEN:
            if not local_allowed:
                return None
            state.ensure_verified_speaker(LOCAL_TEST_SPEAKER_EMAIL, 'Test Speaker')
            return LOCAL_TEST_SPEAKER_EMAIL
        if token == LOCAL_TEST_LISTENER_TOKEN:
            return None  # A listener can never act as a speaker.
        if not token or len(token) > 8192:
            return None
        digest = hashlib.sha256(token.encode('utf-8')).hexdigest()
        cached = verified_cache.get(digest)
        now = time.time()
        if cached is not None and cached[0] > now:
            claims = cached[1]
        else:
            try:
                claims = await asyncio.to_thread(verify_identity, token)
            except StudioIdentityError as exc:
                logger.warning('[studio-auth] rejected reason=%s', str(exc))
                return None
            except Exception as exc:
                logger.warning('[studio-auth] rejected error_type=%s', type(exc).__name__)
                return None
            if not isinstance(claims, dict) or not all(isinstance(claims.get(k), str) for k in ('sub','oid','sid')):
                return None
            expires_at = claims.get('exp')
            if type(expires_at) is not int or expires_at <= now:
                return None
            if len(verified_cache) >= 256:
                verified_cache.clear()
            verified_cache[digest] = (min(now + 30, expires_at), claims)
        owner = f"{claims['oid']}:{claims['sub']}"
        state.ensure_studio_speaker(owner)
        lease_key = (owner, claims['sid'])
        for key, expiry in list(session_leases.items()):
            if expiry <= now:
                session_leases.pop(key, None)
        session_leases[lease_key] = max(session_leases.get(lease_key, 0), claims['exp'])
        return owner

    def speaker_lease(token: str, owner: str):
        if token == LOCAL_TEST_SPEAKER_TOKEN and owner == LOCAL_TEST_SPEAKER_EMAIL:
            return lambda: True
        cached = verified_cache.get(hashlib.sha256(token.encode('utf-8')).hexdigest())
        if cached is None:
            return lambda: False
        key = (owner, cached[1]['sid'])
        return lambda: session_leases.get(key, 0) > time.time()

    async def require_speaker(request: Request, authorization: str | None = Header(default=None)) -> str:
        if not authorization or not authorization.startswith('Bearer '):
            raise HTTPException(401, 'Studio speaker token required')
        email = await verified_speaker(authorization[len('Bearer '):].strip(),
            local_test_access(request.client.host if request.client else '',
                              request.url.hostname or '', request.headers.get('origin')))
        if email is None:
            raise HTTPException(401, 'Studio speaker token invalid or expired')
        return email

    def require_owner(channel_id: str, speaker_email: str) -> None:
        if not state.owned_by(channel_id, speaker_email):
            raise HTTPException(403, 'Not a channel owner')

    async def broadcast_segment(channel_id: str, segment: dict[str, Any]) -> None:
        channel = state.channel(channel_id)
        if channel is None:
            return
        logger.info('[sermon-asr] caption.broadcast channel=%s sequence=%s chars=%s speakers=%s listeners=%s',
                    channel_id, segment['sequence'], len(segment['source_text']),
                    len(broadcaster.speakers[channel_id]), broadcaster.listener_count(channel_id))
        await translations.publish_source(channel_id, segment, channel['source_language'])

    def origin_allowed(origin: str | None) -> bool:
        # Origin-less requests are permitted by FastAPI's existing test-client
        # contract. Browser requests must present a matching allowed origin.
        return origin is None or origin in config.allowed_origins or (not room_key and bool(LOOPBACK_ORIGIN_REGEX.fullmatch(origin)))

    @app.websocket('/ws/diagnostics')
    async def diagnostic_websocket(socket: WebSocket) -> None:
        origin = socket.headers.get('origin')
        if not origin_allowed(origin):
            logger.warning('SermonLive diagnostics WebSocket rejected origin=%s', origin)
            await socket.close(code=1008, reason='Origin not permitted')
            return
        await socket.accept()
        try:
            await socket.send_json({'type': 'socket_ready', 'service': 'sermon-live',
                                    'fanout': broadcaster.mode})
        finally:
            await socket.close(code=1000)

    @app.get('/health')
    async def health() -> dict[str, Any]:
        return {'status': 'ok', 'service': 'sermon-live', 'mode': 'cloudflare-room' if room_key else 'localhost-test',
                'fanout': broadcaster.mode, 'studio_sync': config.studio_sync,
                'openai_enabled': bool(config.openai_api_key) and not meter_test_mode, 'meter_test_mode': meter_test_mode, 'storage': 'ephemeral',
                'local_test_mode': config.local_test_mode, 'credit_settlement_enabled': credit_enabled,
                'financial_dispatch_ready': financial is not None,
                'studio_archive_writes_available': config.studio_sync, 'studio_auth_mode': 'studio_rs256'}

    @app.get('/internal/room-runtime')
    async def room_runtime() -> dict[str, Any]:
        if not room_key or room_usage is None:
            raise HTTPException(404, 'Not a dedicated runtime')
        channel = state.channel(room_key)
        archive = archive_sync.status(room_key)
        complete = bool(channel and channel['status'] == 'ended' and archive['state'] in {'saved', 'empty'})
        snapshot = await room_usage.snapshot(final=complete)
        return {'channel_key': room_key, 'status': channel['status'] if channel else 'creating',
                'archive': archive, 'usage': snapshot,
                # Validated frontend intent stays private; use the existing room
                # checkpoint for durable retention before container destruction.
                'frontend_recording_lifecycle': state.frontend_lifecycle(room_key),
                'shadow_evidence_checkpoint': room_usage.evidence_checkpoint,
                'cost_summary': room_usage.cost_summary if complete and not credit_enabled else None,
                'speaker_connections': len(broadcaster.speakers[room_key]),
                'active_audio': room_key in state.active_audio,
                'source_language': channel['source_language'] if channel else None}

    @app.get('/internal/room-shadow-evidence')
    async def room_shadow_evidence(epoch: str, offset: int, end: int) -> dict[str, Any]:
        if not room_key or room_usage is None:
            raise HTTPException(404, 'Not a dedicated runtime')
        try:
            return await room_usage.evidence_page(epoch, offset, end)
        except ValueError:
            raise HTTPException(409, 'Evidence checkpoint unavailable')

    # Feature routers share the existing in-process state, auth and broadcast
    # helpers. Their public endpoint URLs and payloads are unchanged.
    register_account_routes(app, state=state, require_speaker=require_speaker, usage=usage, credits=credits)
    register_speaker_routes(app, state=state, config=config, studio_adapter=studio_adapter, archive_sync=archive_sync,
                            require_speaker=require_speaker, require_owner=require_owner, broadcaster=broadcaster,
                            local_test_speaker_email=LOCAL_TEST_SPEAKER_EMAIL, translations=translations)
    register_listener_routes(app, state=state, broadcaster=broadcaster, translations=translations)
    register_transcript_routes(app, state=state, broadcaster=broadcaster,
                               require_speaker=require_speaker, require_owner=require_owner,
                               broadcast_segment=broadcast_segment)
    register_delete_routes(app, state=state, archive_sync=archive_sync, studio_adapter=studio_adapter,
                           usage=usage, translations=translations, broadcaster=broadcaster, require_speaker=require_speaker)
    register_donation_routes(app)
    register_live_routes(app, state=state, broadcaster=broadcaster, translations=translations,
                         config=config, verified_speaker=verified_speaker, speaker_lease=speaker_lease,
                         local_test_access=local_test_access, origin_allowed=origin_allowed,
                         broadcast_segment=broadcast_segment, make_transcriber=make_transcriber,
                         is_loopback_address=is_loopback_address, usage=usage, meter_test_mode=meter_test_mode, credits=credits)

    return app


app = create_app()
