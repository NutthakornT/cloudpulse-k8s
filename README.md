# CloudPulse-K8s

Zero-Trust microservices lab on Kubernetes: **kind** + **Cilium (eBPF)** + **Hubble**.

A three-service app runs on a flat Kubernetes network where any pod can reach any other.
This project locks it down with default-deny, identity-based network policies (including
HTTP method/path rules), then proves with an attacker pod and kernel-level flow logs that
lateral movement is blocked.

## The problem: a flat network

By default, Kubernetes lets every pod talk to every other pod. If one container is
compromised, it can reach everything else. Here an `attacker` pod in a separate `pentest`
namespace reads billing data straight from `billing-api`:

![Before: attacker -> billing-api is forwarded](docs/week1-hubble-baseline.png)

*Hubble UI, before policies: `attacker (pentest) -> billing-api` is `forwarded`.*

## The fix: default-deny + allow-list

Only the flows the app actually needs are allowed. Everything else is dropped.

```mermaid
flowchart LR
    U[attacker<br/>pentest ns]:::bad
    F[frontend]
    A[auth-api]
    B[billing-api]
    D[(kube-dns)]
    F -- "POST /login" --> A
    F -- "GET /invoices" --> B
    F -. "port 53" .-> D
    U -. "DROPPED" .-> B
    U -. "DROPPED" .-> A
    classDef bad fill:#fdd,stroke:#c00;
```

| Policy (`k8s/policies/`) | What it enforces |
|---|---|
| `00-default-deny` | No pod in `cloudpulse` can send or receive anything unless allowed below |
| `10-allow-dns` | All pods may query kube-dns on port 53 |
| `20-frontend-egress` | frontend may connect only to auth-api:8080 and billing-api:8080 |
| `30-auth-api-ingress` | auth-api accepts only the frontend, and only `POST /login` (L7) |
| `40-billing-api-ingress` | billing-api accepts only the frontend, and only `GET /invoices` (L7) |
| `50-pentest-egress` | pods in `pentest` may only query DNS |
| `60-gateway-to-frontend` | the Gateway (Cilium `ingress` identity) may reach frontend:8080 |

Policies match pod **labels** (identity), not IP addresses, so they keep working when
pods restart and get new IPs. No rule names the attacker: it is blocked simply because it
is not on the allow-list.

## The proof

**1. The attacker is dropped.** `hubble observe` shows the connection denied at the first
packet (full output: [`docs/week2-dropped.txt`](docs/week2-dropped.txt)):

```
pentest/attacker-... <> cloudpulse/billing-api-...:8080 policy-verdict:none INGRESS DENIED (TCP Flags: SYN)
pentest/attacker-... <> cloudpulse/billing-api-...:8080 Policy denied DROPPED (TCP Flags: SYN)
```

**2. Even the frontend can only do what it should.** The L7 rules deny the wrong HTTP method
on an otherwise allowed connection:

![L7: frontend DELETE /invoices/1 is dropped](docs/week2-hubble-l7-delete-billing.png)

*`frontend -> billing-api` `GET` is forwarded; `DELETE /invoices/1` is dropped.*

![L7: frontend GET /login is dropped](docs/week2-hubble-l7-get-login.png)

*`frontend -> auth-api`: only `POST /login` is allowed; `GET /login` is dropped.*

**3. Automated tests.** `make pentest` runs 19 negative cases and must report all PASS
(output: [`docs/week2-pentest.txt`](docs/week2-pentest.txt)):

- attacker -> billing-api, auth-api, frontend: dropped
- billing-api -> auth-api and auth-api -> billing-api (lateral movement inside the namespace): dropped
- frontend -> Kubernetes API: dropped
- frontend `GET /login` and `DELETE /invoices/1`: HTTP 403 from the L7 proxy

`make verify` covers the other half: the allowed paths still work, and it fails if the attacker gets through.

## Architecture

- **Cluster:** kind, 1 control-plane + 2 workers, default CNI and kube-proxy disabled
- **Networking:** Cilium 1.20.3 (eBPF) with `kubeProxyReplacement: true`
- **Observability:** Hubble Relay + UI + metrics
- **Services** (`services/`): Python FastAPI `frontend`, `auth-api`, `billing-api` (port 8080, `/healthz`, `/metrics`)
- **Attacker** (`k8s/pentest/`): a netshoot pod in a separate `pentest` namespace

| Path | Purpose |
|---|---|
| `cluster/` | kind cluster config |
| `cilium/` | Cilium + Hubble Helm values |
| `k8s/base/` | `cloudpulse` namespace: Deployments + Services |
| `k8s/pentest/` | `pentest` namespace: attacker pod |
| `k8s/policies/` | CiliumNetworkPolicies |
| `k8s/gateway/` | Gateway API entry point (`http://localhost:8080`, `https://localhost:8443` with a lab CA) |
| `scripts/` | `verify.sh` (allowed paths work), `pentest.sh` (blocked paths stay blocked) |
| `docs/` | Evidence: Hubble screenshots and test output |

## Quick start

Requires Docker, kind, kubectl, helm, the `cilium` and `hubble` CLIs.

```bash
make up         # kind cluster -> Cilium/Hubble -> build/load images -> deploy -> policies -> verify
make verify     # allowed traffic works
make pentest    # blocked traffic is blocked
make hubble-ui  # service map at http://localhost:12000
make down       # delete the cluster
```

To watch drops from the CLI, forward the relay in a second terminal
(`cilium hubble port-forward`), then:

```bash
hubble observe -n cloudpulse --verdict DROPPED
```

## Status

- [x] Week 1: cluster, Cilium/Hubble, microservices, baseline (open network) evidence
- [x] Week 2: default-deny + allow-list policies, L7 rules, automated tests, evidence
- [x] Week 3: Gateway API, TLS from a lab CA, pod hardening, WireGuard between nodes
- [ ] Week 4: Prometheus/Grafana, failure drills, troubleshooting runbook, CI
