# CloudPulse-K8s

[![ci](https://github.com/NutthakornT/cloudpulse-k8s/actions/workflows/ci.yaml/badge.svg)](https://github.com/NutthakornT/cloudpulse-k8s/actions/workflows/ci.yaml)

Zero-Trust microservices lab on Kubernetes: **kind** + **Cilium (eBPF)** + **Hubble**.

A three-service app runs on a flat Kubernetes network where any pod can reach any other.
This project locks it down with default-deny, identity-based network policies (including
HTTP method/path rules), then proves with an attacker pod and kernel-level flow logs that
lateral movement is blocked. On top of that: an HTTPS entry point (Gateway API), hardened
pods, and WireGuard encryption between nodes.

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
| `70-prometheus-scrape` | only the Prometheus pod may reach the app pods, and only `GET /metrics` on :8080 (L7) |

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

**3. Automated tests.** `make pentest` runs 30 negative cases and must report all PASS
(output: [`docs/week4-pentest.txt`](docs/week4-pentest.txt)):

- attacker -> billing-api, auth-api, frontend: dropped
- billing-api -> auth-api and auth-api -> billing-api (lateral movement inside the namespace): dropped
- frontend -> Kubernetes API: dropped
- frontend `GET /login`, `DELETE /invoices/1` and `GET /metrics` on billing-api: HTTP 403 from the L7 proxy
- attacker -> Kubernetes API: dropped on the way out
- a temporary outsider pod with free egress -> billing-api, auth-api, billing-api `/metrics`: dropped on the way in
- a non-Prometheus pod in the `monitoring` namespace -> `/metrics` of all 3 services: dropped (the rule is pinned to the Prometheus pod, not the namespace)
- `/metrics` through the gateway: HTTP 404 (not published)
- all 6 app pods: non-root, read-only filesystem, no token, no capabilities
- an unhardened pod in `cloudpulse`: rejected by Pod Security

`make verify` covers the other half: the allowed paths still work, and it fails if the attacker gets through.

## A public entry point, with TLS

Cilium's Gateway API publishes only `/` and `/api` on the frontend. cert-manager issues the
certificate from a lab CA created inside the cluster, so no private key is in git.
Under default-deny the gateway is blocked too, until a policy allows it:

| Before `60-gateway-to-frontend` | After |
|---|---|
| ![503 from the gateway](docs/week3-gateway-before.png) | ![200 with invoices](docs/week3-gateway-after.png) |

![HTTPS with a certificate from the lab CA](docs/week3-tls.png)

## Hardening and encryption

- **Pods:** non-root, read-only root filesystem, all capabilities dropped, seccomp,
  one ServiceAccount per service with no token mounted
- **Namespace:** Pod Security `restricted` rejects pods that are not locked down
- **Attacker namespace:** egress limited to DNS
  ([Hubble: `EGRESS DENIED`](docs/week3-egress-drop.png))
- **In transit:** WireGuard encrypts pod traffic that crosses nodes

![WireGuard on, all verification gates passing](docs/week3-wireguard.png)

## Observability

Prometheus scrapes Cilium, Hubble and the three app services (the app scrape is allowed
only by [`70-prometheus-scrape`](k8s/policies/70-prometheus-scrape.yaml): `GET /metrics`,
Prometheus pod only). Grafana shows one dashboard, loaded from the repo
([`k8s/monitoring/dashboards/cloudpulse.json`](k8s/monitoring/dashboards/cloudpulse.json)):
who was blocked and why, request rate and p95 latency per service (from Hubble L7 metrics),
and the app's own upstream-call counters.

![Grafana: policy drops, L7 denies, request rate, latency](docs/week4-grafana.png)

The "who was blocked" panel needs Hubble's `drop` metric labelled with source and
destination workload (`cilium/values.yaml`); by default it only carries the drop reason.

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
| `monitoring/` | Prometheus + Grafana Helm values (kube-prometheus-stack) |
| `k8s/monitoring/` | PodMonitors: what Prometheus scrapes (Cilium, Hubble, the 3 app services) + the Grafana dashboard |
| `scripts/` | `verify.sh` (allowed paths work), `pentest.sh` (blocked paths stay blocked) |
| `docs/` | Evidence: Hubble screenshots and test output |

## Quick start

Requires Docker, kind, kubectl, helm, the `cilium` and `hubble` CLIs, and free ports 8080
and 8443.

```bash
make up         # cluster -> Cilium -> cert-manager -> images -> deploy -> policies -> monitoring -> verify
make verify     # allowed traffic works
make pentest    # blocked traffic is blocked
make hubble-ui  # service map at http://localhost:12000
make prometheus # Prometheus at http://localhost:9090
make grafana    # Grafana at http://localhost:3000 (prints the admin password)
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
- [x] Week 4: observability, failure drills, runbook, CI
  - [x] Tests run from every pod on every node, plus cross-node health and DNS gates ([restart incident write-up](docs/incident-2026-12-21-worker2-dns.md))
  - [x] Prometheus + Grafana, scraping Cilium and Hubble
  - [x] App metrics + a policy that lets only Prometheus read `GET /metrics` (targets DOWN before: [`docs/week4-scrape-before.txt`](docs/week4-scrape-before.txt), UP after: [`docs/week4-scrape-after.txt`](docs/week4-scrape-after.txt))
  - [x] Grafana dashboard: dropped flows by source/destination, request rate, latency, app calls
  - [x] Failure drills (A, pod kill: [write-up](docs/drill-a-pod-kill.md); C, bad policy: [write-up](docs/drill-c-bad-policy.md); B, node drain: [write-up](docs/drill-b-node-drain.md), then fixed with spread constraints + PodDisruptionBudgets)
  - [x] Troubleshooting runbook: [dropped traffic](docs/runbook-dropped-traffic.md)
  - [x] GitHub Actions CI ([workflow](.github/workflows/ci.yaml)): builds the lab from zero on a clean runner, then `make verify` (14 gates) and `make pentest` (30 cases) must pass
