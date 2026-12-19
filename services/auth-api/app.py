"""auth-api: issues demo session tokens.

Fake auth for a network-security lab: tokens are NOT real credentials.
Only frontend should be allowed to reach this service.
"""
from fastapi import FastAPI, Response
from prometheus_client import CONTENT_TYPE_LATEST, Counter, generate_latest
from pydantic import BaseModel

SERVICE = "auth-api"
app = FastAPI(title=SERVICE)

LOGINS = Counter("cloudpulse_logins_total", "Demo logins issued", ["user"])


class LoginRequest(BaseModel):
    user: str


@app.get("/healthz")
def healthz():
    return {"status": "ok"}


@app.get("/metrics")
def metrics():
    return Response(generate_latest(), media_type=CONTENT_TYPE_LATEST)


@app.post("/login")
def login(req: LoginRequest):
    LOGINS.labels(req.user).inc()
    return {"service": SERVICE, "user": req.user, "token": f"demo-token-{req.user}"}
