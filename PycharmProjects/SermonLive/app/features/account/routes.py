"""Sermo feature routes. Existing endpoints and payloads are preserved."""
from __future__ import annotations

import os
import logging
from ipaddress import ip_address
from fastapi import Depends, Header, HTTPException, Request
from pydantic import BaseModel, Field

from ...creditService import validate_balance
from ...studioSettlementClient import SettlementError
from ...testCreditTopUp import TestCreditTopUp
from typing import Any, Callable

logger = logging.getLogger('uvicorn.error')


class TestCreditRequest(BaseModel):
    amount: str = Field(max_length=16)
    request_id: str = Field(min_length=32, max_length=32)


def local_request(request: Request) -> bool:
    try:
        return (request.client is not None and ip_address(request.client.host).is_loopback
                and (request.url.hostname == 'localhost' or ip_address(request.url.hostname or '').is_loopback))
    except ValueError:
        return False


def register_account_routes(app: Any, *, state: Any, require_speaker: Callable[..., Any], usage: Any, credits: Any = None) -> None:
    topups = TestCreditTopUp(credits) if credits and os.getenv('SERMON_TEST_CREDIT_TOPUPS', 'false').strip().lower() == 'true' else None

    @app.post('/api/auth/signup', status_code=410)
    async def removed_local_signup() -> None:
        raise HTTPException(410, 'Speaker registration is handled by IntegriByte Studio')

    @app.post('/api/auth/login', status_code=410)
    async def removed_local_login() -> None:
        raise HTTPException(410, 'Speaker login is handled by IntegriByte Studio')

    @app.get('/api/me')
    async def me(email: str = Depends(require_speaker)) -> dict[str, Any]:
        return {'display_name': state.users[email]['display_name'], 'email': state.users[email].get('email'), 'temporary': True, 'identity_provider': 'studio'}

    @app.get('/api/account/usage')
    async def account_usage(request: Request, email: str = Depends(require_speaker), authorization: str | None = Header(default=None)) -> dict[str, Any]:
        result = await usage.snapshot(email)
        if credits:
            result['credit_settlement_enabled'] = True
            result['test_credit_topups_enabled'] = bool(topups and local_request(request) and ':' in email)
            stage = 'studio_query'
            try:
                balance = await credits.client.find_balance(authorization[len('Bearer '):].strip())
                stage = 'balance_validation'
                result['credit_balance_missing'] = balance is None
                if balance is not None:
                    balance = validate_balance(balance)
                    result['credit_balance'] = {key: value for key, value in balance.items() if key not in ('revision', 'last_settlement_key')}
                result['credit_balance_available'] = balance is not None
                logger.info('[sermo-credit-read] stage=account_response available=%s missing=%s amount_type=%s consumed_type=%s',
                            result['credit_balance_available'], result['credit_balance_missing'],
                            type(balance['available_credits']).__name__ if balance is not None else None,
                            type(balance['total_credits_consumed']).__name__ if balance is not None else None)
            except Exception as exc:
                result.pop('credit_balance', None)
                result['credit_balance_available'] = False
                result['credit_balance_missing'] = False
                # Only our own fixed validation messages (never raw HTTP bodies or credentials).
                reason = str(exc) if stage == 'balance_validation' and isinstance(exc, ValueError) else type(exc).__name__
                logger.warning('[sermo-credit-read] stage=%s available=false reason=%s http=%s',
                               stage, reason, getattr(exc, 'status', None))
                result['credit_balance_error'] = stage
            if result['test_credit_topups_enabled']:
                result['pending_test_credit'] = topups.pending(email)
        return result

    @app.post('/api/account/credits/test-add')
    async def test_add_credits(body: TestCreditRequest, request: Request, email: str = Depends(require_speaker),
                               authorization: str | None = Header(default=None)) -> dict[str, Any]:
        if not topups or not local_request(request) or ':' not in email:
            raise HTTPException(403, 'Test credit grants are disabled outside the local speaker pilot')
        try:
            return await topups.add(email, authorization[len('Bearer '):].strip(), body.amount, body.request_id)
        except ValueError as exc:
            raise HTTPException(422, str(exc)) from exc
        except SettlementError as exc:
            raise HTTPException(exc.status if exc.status in (401, 403, 404, 409, 413, 422) else 503, str(exc)) from exc
        except Exception as exc:
            raise HTTPException(503, 'Test credit request not confirmed; refresh and retry the same request') from exc
