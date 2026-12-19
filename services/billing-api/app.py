"""billing-api: the sensitive backend ("crown jewel").

The app itself happily allows DELETE. That is deliberate: in Week 2 a Cilium
L7 (HTTP-aware) policy will allow GET /invoices but block DELETE at the
network layer, so the protection does not depend on application code.
"""
from fastapi import FastAPI, Response
from prometheus_client import CONTENT_TYPE_LATEST, Counter, generate_latest

SERVICE = "billing-api"
app = FastAPI(title=SERVICE)

REQUESTS = Counter("cloudpulse_billing_requests_total", "Billing API requests", ["op"])

INVOICES = [
    {"id": 1001, "customer": "acme", "amount": 420.00, "currency": "USD"},
    {"id": 1002, "customer": "globex", "amount": 1337.50, "currency": "USD"},
]


@app.get("/healthz")
def healthz():
    return {"status": "ok"}


@app.get("/metrics")
def metrics():
    return Response(generate_latest(), media_type=CONTENT_TYPE_LATEST)


@app.get("/invoices")
def list_invoices():
    REQUESTS.labels("list").inc()
    return {"service": SERVICE, "invoices": INVOICES}


@app.delete("/invoices/{invoice_id}")
def delete_invoice(invoice_id: int):
    REQUESTS.labels("delete").inc()
    return {"service": SERVICE, "deleted": invoice_id}
