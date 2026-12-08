import json
import time
from uuid import uuid4

import httpx
import jwt
import pytest
from cryptography.hazmat.primitives.asymmetric import rsa
from app.studioIdentity import StudioVerifier, StudioIdentityError


def test_studio_signed_token_and_key_cache():
    private = rsa.generate_private_key(public_exponent=65537, key_size=2048)
    key = json.loads(jwt.algorithms.RSAAlgorithm.to_jwk(private.public_key()))
    key.update(kid='studio-key', use='sig', alg='RS256')
    requests = []
    def handler(request):
        requests.append(str(request.url))
        return httpx.Response(200, json={'keys': [key]})
    verifier = StudioVerifier('https://api.integribyte.io', 'sermo-test', transport=httpx.MockTransport(handler))
    now = int(time.time())
    claims = dict(iss='https://api.integribyte.io', aud='urn:integribyte:app-runtime:sermo-test',
                  sub=str(uuid4()), oid=str(uuid4()), sid=str(uuid4()), jti=str(uuid4()),
                  installation_key='sermo-test', token_use='studio_external_access', iat=now, nbf=now, exp=now+300)
    def encode(overrides=None, headers=None, signing_key=private):
        return jwt.encode({**claims, **(overrides or {})}, signing_key, algorithm='RS256',
                          headers={'typ':'studio-external+jwt','kid':'studio-key', **(headers or {})})
    token = encode(headers={'jku':'https://untrusted.example/keys'})
    assert verifier.verify(token)['sub'] == claims['sub']
    assert verifier.verify(token)['oid'] == claims['oid']
    assert requests == ['https://api.integribyte.io/api/v1/app-runtime/.well-known/jwks.json']
    for overrides in [{'aud':'wrong'}, {'installation_key':'other'}, {'iss':'https://other.example'},
                      {'token_use':'other'}, {'exp':now-1}, {'exp':now+301}, {'iat':str(now)}, {'sub':'not-a-uuid'}]:
        with pytest.raises(StudioIdentityError):
            verifier.verify(encode(overrides))
    with pytest.raises(StudioIdentityError):
        verifier.verify(encode(headers={'typ':'JWT'}))
    with pytest.raises(StudioIdentityError):
        verifier.verify(encode(signing_key=rsa.generate_private_key(public_exponent=65537,key_size=2048)))
    assert len(requests) == 1
