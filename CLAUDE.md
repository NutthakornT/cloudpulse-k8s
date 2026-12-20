# CloudPulse-K8s — Project Playbook

Zero-Trust microservices lab: kind + Cilium (eBPF, kube-proxy replacement) + Hubble.
CV portfolio project for Network / Cloud Engineer roles.

## Working rules
- **Claude writes and explains files; the user runs cluster commands** (kind, helm, cilium, kubectl apply) and pastes output back.
- Every step ends with a verification check before moving on.
- **No `Co-Authored-By: Claude` lines or "Generated with Claude Code" footers** in commits or PRs.
- Commit only working milestones (after `make verify` passes). Default branch: `main`.
- Never commit secrets (`.env`, `*.key`, `*.pem`, kubeconfigs). All files live on the WSL ext4 disk (Drive D:).

## Environment
- Windows 11 → WSL 2 Ubuntu → Docker Desktop (WSL integration). Tools: docker, kind, kubectl, helm, cilium, hubble, git.
- Cluster name `cloudpulse` (context `kind-cloudpulse`). 1 control-plane + 2 workers.
- Cilium 1.20.3 via Helm (`cilium/values.yaml`), `kubeProxyReplacement: true`, Hubble Relay + UI + metrics.

## Layout
| Path | Purpose |
|---|---|
| `cluster/kind-config.yaml` | kind cluster (default CNI off, kube-proxy off, host ports 8080/8443 → 80/443) |
| `cilium/values.yaml` | Cilium + Hubble Helm values |
| `services/<name>/` | Python FastAPI services: `frontend`, `auth-api`, `billing-api` (port 8080, `/healthz`, `/metrics`) |
| `k8s/base/` | `cloudpulse` namespace: Deployments + Services (kustomize) |
| `k8s/pentest/` | `pentest` namespace: `attacker` (netshoot) for lateral-movement tests |
| `k8s/policies/` | CiliumNetworkPolicies, applied with `kubectl apply -k k8s/policies`: `00-default-deny`, `10-allow-dns`, `20-frontend-egress`, `30-auth-api-ingress` (POST /login), `40-billing-api-ingress` (GET /invoices), `50-pentest-egress` (DNS only), `60-gateway-to-frontend` |
| `k8s/gateway/` | Cilium Gateway API: Gateway (HTTP 8080, HTTPS 8443) + HTTPRoute (`/`, `/api` only) + cert-manager lab CA, host network on control-plane |
| `scripts/verify.sh` | Verification gates: allowed paths work (`make verify`) |
| `scripts/pentest.sh` | Policy + hardening tests: 19 cases that must be blocked/rejected (`make pentest`) |
| `docs/` | Architecture notes, evidence, screenshots |

## Key commands
`make up` (everything, incl. policies) · `make cluster` · `make cilium` · `make build load deploy` · `make verify` · `make policies` · `make pentest` · `make hubble-ui` · `make down`
`hubble observe` CLI needs the relay forwarded first: second terminal, `cilium hubble port-forward` (else error `127.0.0.1:4245 connection refused`).

## Traffic model
`frontend → auth-api` and `frontend → billing-api` (+ `frontend → kube-dns`). Nothing else should be needed.
`pentest/attacker → billing-api` is the lateral-movement path Week 2 must turn into `DROPPED`.

## Resume here (next session)
1. **After a Windows reboot:** start Docker Desktop first. The kind cluster normally comes back by itself. Check: `kubectl get nodes` (3 Ready) → `make verify` → `make pentest`. If the cluster is broken: `make down && make up` (includes policies).
2. **Week 2 policies are written, applied and passing** (`make verify` + `make pentest` PASS). Committed and pushed.
3. **Week 2 evidence saved:** `docs/week2-pentest.txt` (8/8 PASS), `docs/week2-dropped.txt` (Hubble DROPPED flows). Hubble UI screenshots of the L7 drops: `docs/week2-hubble-l7-delete-billing.png` (frontend DELETE /invoices/1 dropped), `docs/week2-hubble-l7-get-login.png` (frontend GET /login dropped).
4. **Next: Week 3 — Ingress, Traffic Management & Security Hardening.** Leftovers done: `policies` is in `make up`; `make verify` fails unless the attacker is dropped. Pentest egress deny done (evidence `docs/week3-pentest.png`, `docs/week3-egress-drop.png`). Next:
   - Ingress via Cilium Gateway API (kind host ports 8080/8443 already mapped) + cert-manager TLS (self-signed CA). Add policy allowing gateway/ingress traffic to frontend (default-deny will block it).
   - Hardening: non-root, read-only rootfs, drop all caps, no privilege escalation, Pod Security `restricted` label, per-service ServiceAccount + RBAC, `automountServiceAccountToken: false`; add a test that fails if a pod runs as root.
   - Extra: Cilium WireGuard transparent encryption between nodes.
   **Week 4 — Observability, Failure Drills, CV/GitHub polish:** Prometheus + Grafana on Hubble/app metrics (Prometheus scrape of `/metrics` needs an allow rule); drills (kill pod, drain node, remove/add bad policy, fix with Hubble only) each documented in `docs/`; "troubleshooting dropped traffic" runbook; GitHub Actions CI (kind + `make up policies verify pentest`, README badge); CV bullets from real numbers. Optional: Tetragon.
5. **Rule for me:** update this file (Resume + Status log) in every commit.

## Concepts already explained to the user
CNI, kind nodes-as-containers, control-plane vs workers, node network (172.18.0.x) vs pod network (10.244.x.x, per-node /24), kube-proxy replacement, images/layers/`kind load`, `gh` vs `git`, FORWARDED vs DROPPED (judged against intended flows), network policy = label-based firewall for pods, default-deny + allow-list (empty `- {}` rule), L7 HTTP method/path rules, reading Hubble `policy-verdict:none INGRESS DENIED`, HTTP methods (GET/POST/DELETE) vs the attack being the unauthorised connection, `kubectl exec deploy/attacker` plays a compromised pod, noreply git email for public repos. Build on these; don't re-explain from scratch.

## Status log
- **2026-12-15 — Week 1 cluster verified.** kind v1.37 (3 nodes Ready), Cilium 1.20.3 + Hubble healthy, kube-proxy absent, 6 app pods spread across both workers, `make verify` all PASS. Baseline evidence: `pentest/attacker → billing-api` is OPEN (flat network).
- **2026-12-19 — Week 1 committed and pushed** (`bb4a11e`, public repo). Next: optional evidence in `docs/`, then Week 2: default-deny + allowlist CiliumNetworkPolicies in `k8s/policies/`.
- **2026-12-19 — Week 2 policies done.** 5 CiliumNetworkPolicies in `k8s/policies/`; attacker → billing-api now DROPPED (Hubble: `policy-verdict:none INGRESS DENIED`); `make verify` and `make pentest` (8 negative cases incl. L7 403s) PASS per user. Evidence committed: `docs/week2-pentest.txt`, `docs/week2-dropped.txt`, 2 Hubble UI L7-drop screenshots.
- **2026-12-19 — README rewritten** with before/after story, mermaid diagram, policy table, embedded evidence screenshots, quick start. Update its Status checklist as new weeks finish.
- **2026-12-19 — Week 3/4 plan recorded** (see Resume #4). Ready to start Week 3.
- **2026-12-20 — Week 3 step 1.** `make up` applies policies; `make verify` now gates on the attacker being dropped. `make verify` PASS per user.
- **2026-12-20 — Week 3 step 2.** `pentest` egress limited to DNS; `make pentest` adds an outsider-pod ingress test (11/11 PASS); `make verify` PASS per user.
- **2026-12-20 — Week 3 step 3.** Gateway API (CRDs v1.6.3) on `localhost:8080`; before policy 503, after 200; `make verify` + `make pentest` (12) PASS per user. Evidence `docs/week3-gateway-*.png`. Next: cert-manager TLS, then pod hardening, WireGuard.
- **2026-12-20 — Week 3 step 4.** cert-manager v1.22.0 (`make certs`), lab CA, HTTPS on `localhost:8443` (TLS 1.3); `make verify` PASS per user. Evidence `docs/week3-tls.png`. Next: pod hardening, WireGuard.
- **2026-12-20 — Week 3 step 5.** App pods hardened (read-only rootfs, no caps, seccomp, own ServiceAccount, no token), namespace Pod Security `restricted`; `make pentest` 19/19 + `make verify` PASS per user. Evidence `docs/week3-hardening.png`. Next: WireGuard.
