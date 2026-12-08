"""Donation capability status; no checkout, payments or billing yet."""
from typing import Any


def register_donation_routes(app: Any) -> None:
    @app.get('/api/donations/status')
    async def donation_status() -> dict[str, Any]:
        return {'donations_enabled': False, 'payments_enabled': False}
