"""Provider-independent Studio RS256 validation; no Google requests."""
from __future__ import annotations

import json
import threading
import time
from uuid import UUID
from typing import Any

import httpx
import jwt


class StudioIdentityError(ValueError):
    pass


class StudioVerifier:
    def __init__(self, issuer: str, installation_key: str, *, transport=None):
        self.issuer = issuer.rstrip('/')
        self.installation_key = installation_key
        self.audience = f'urn:integribyte:app-runtime:{installation_key}'
        self.jwks_url = f'{self.issuer}/api/v1/app-runtime/.well-known/jwks.json'
        self.transport = transport
        self.keys: dict[str, Any] = {}
        self.cache_until = 0.0
        self.last_fetch = -60.0
        self.lock = threading.Lock()

    def _key(self, kid: str):
        with self.lock:
            now = time.monotonic()
            if now >= self.cache_until or kid not in self.keys:
                # Bound unknown-kid traffic; legitimate rotation retries after 5 seconds.
                if now - self.last_fetch >= 5:
                    self.last_fetch = now
                    try:
                        with httpx.Client(timeout=8, transport=self.transport, follow_redirects=False) as client:
                            response = client.get(self.jwks_url)
                            response.raise_for_status()
                            data = response.json()
                        keys = {}
                        for item in data['keys']:
                            if item.get('kty') == 'RSA' and item.get('alg') == 'RS256' and item.get('use') == 'sig':
                                if item['kid'] in keys:
                                    raise ValueError('duplicate kid')
                                key = jwt.algorithms.RSAAlgorithm.from_jwk(json.dumps(item))
                                if key.key_size < 2048:
                                    raise ValueError('weak signing key')
                                keys[item['kid']] = key
                        self.keys = keys
                        self.cache_until = time.monotonic() + 300
                    except Exception as exc:
                        raise StudioIdentityError('studio_jwks_unavailable') from exc
            if time.monotonic() >= self.cache_until or kid not in self.keys:
                raise StudioIdentityError('studio_signing_key_unavailable')
            return self.keys[kid]

    def verify(self, token: str) -> dict[str, Any]:
        if not self.issuer.startswith('https://') or not self.installation_key:
            raise StudioIdentityError('studio_identity_not_configured')
        try:
            header = jwt.get_unverified_header(token)
            kid = header.get('kid')
            if header.get('alg') != 'RS256' or header.get('typ') != 'studio-external+jwt' or not isinstance(kid, str) or not kid or len(kid) > 128:
                raise StudioIdentityError('studio_token_header_invalid')
            claims = jwt.decode(token, self._key(kid), algorithms=['RS256'], issuer=self.issuer,
                audience=self.audience, leeway=30, options={'require': ['iss','aud','sub','oid','sid','jti','installation_key','token_use','iat','nbf','exp'], 'strict_aud': True})
            for key in ('sub','oid','sid','jti'):
                if not isinstance(claims[key], str):
                    raise ValueError('invalid identity')
                claims[key] = str(UUID(claims[key]))
            for key in ('iat','nbf','exp'):
                if type(claims[key]) is not int:
                    raise ValueError('invalid time')
            if (claims['installation_key'] != self.installation_key or claims['token_use'] != 'studio_external_access'
                    or claims['exp'] <= time.time() or claims['exp'] <= claims['iat'] or claims['exp'] - claims['iat'] > 300
                    or claims['nbf'] > claims['exp']):
                raise StudioIdentityError('studio_token_scope_or_expiry_invalid')
            return claims
        except StudioIdentityError:
            raise
        except (jwt.PyJWTError, ValueError, TypeError, KeyError) as exc:
            raise StudioIdentityError('studio_token_invalid') from exc
