"""frontend: the public entry point of CloudPulse.

It is the ONLY service that should talk to auth-api and billing-api.
Week 2 network policies will enforce exactly that.
"""
import os

import httpx
from fastapi import FastAPI, HTTPException, Response
from prometheus_client import CONTENT_TYPE_LATEST, Counter, generate_latest

SERVICE = "frontend"
AUTH_URL = os.getenv("AUTH_URL", "http://auth-api:8080")
BILLING_URL = os.getenv("BILLING_URL", "http://billing-api:8080")
TIMEOUT = float(os.getenv("UPSTREAM_TIMEOUT", "3"))

app = FastAPI(title=SERVICE)

UPSTREAM_CALLS = Counter(
    "cloudpulse_upstream_calls_total",
    "Calls from frontend to upstream services",
    ["upstream", "outcome"],
)


async def call(upstream: str, method: str, url: str, **kwargs) -> dict:
    """Call an upstream service and report *how* it failed.

    The error type is a troubleshooting clue:
      ConnectTimeout -> packets silently dropped (e.g. a network policy)
      ConnectError   -> DNS failure or connection refused (wrong host/port)
      HTTPStatusError-> network fine, the app returned an error
    """
    try:
        async with httpx.AsyncClient(timeout=TIMEOUT) as client:
            resp = await client.request(method, url, **kwargs)
            resp.raise_for_status()
    except httpx.HTTPError as exc:
        UPSTREAM_CALLS.labels(upstream, "error").inc()
        raise HTTPException(502, f"{upstream} failed: {type(exc).__name__}") from exc
    UPSTREAM_CALLS.labels(upstream, "ok").inc()
    return resp.json()


@app.get("/")
def index():
    return {"service": SERVICE, "try": ["/api/login?user=alice", "/api/invoices"]}


@app.get("/healthz")
def healthz():
    return {"status": "ok"}


@app.get("/metrics")
def metrics():
    return Response(generate_latest(), media_type=CONTENT_TYPE_LATEST)


@app.get("/api/login")
async def login(user: str = "alice"):
    return await call("auth-api", "POST", f"{AUTH_URL}/login", json={"user": user})


@app.get("/api/invoices")
async def invoices(user: str = "alice"):
    session = await call("auth-api", "POST", f"{AUTH_URL}/login", json={"user": user})
    data = await call(
        "billing-api",
        "GET",
        f"{BILLING_URL}/invoices",
        headers={"Authorization": f"Bearer {session['token']}"},
    )
    return {"user": user, **data}
