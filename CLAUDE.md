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
| `k8s/policies/` | CiliumNetworkPolicies (Week 2) |
| `scripts/verify.sh` | Verification gates (`make verify`) |
| `docs/` | Architecture notes, evidence, screenshots |

## Key commands
`make up` (everything) · `make cluster` · `make cilium` · `make build load deploy` · `make verify` · `make hubble-ui` · `make down`

## Traffic model
`frontend → auth-api` and `frontend → billing-api` (+ `frontend → kube-dns`). Nothing else should be needed.
`pentest/attacker → billing-api` is the lateral-movement path Week 2 must turn into `DROPPED`.

## Resume here (next session)
1. **After a Windows reboot:** start Docker Desktop first. The kind cluster normally comes back by itself. Check: `kubectl get nodes` (3 Ready) → `make verify`. If the cluster is broken: `make down && make up`.
2. **Not done yet:** first commit + GitHub push. Nothing is committed and there's no remote yet.
   `gh auth login` → check `git config --global user.name/user.email` (noreply email suggested) → `git add -A && git status` → `git commit -m "Week 1: kind cluster, Cilium/Hubble config, microservice scaffolding"` → `gh repo create cloudpulse-k8s --public --source=. --remote=origin --push`
3. Optional evidence: `./scripts/verify.sh > docs/week1-verify.txt` + Hubble UI screenshot (`make hubble-ui`, http://localhost:12000) → `docs/`.
4. **Then Week 2:** default-deny + allowlist CiliumNetworkPolicies in `k8s/policies/` (frontend→auth-api, frontend→billing-api GET only via L7, all→kube-dns:53; block pentest/attacker). Prove with `hubble observe --verdict DROPPED`.

## Concepts already explained to the user
CNI, kind nodes-as-containers, control-plane vs workers, node network (172.18.0.x) vs pod network (10.244.x.x, per-node /24), kube-proxy replacement, images/layers/`kind load`, `gh` vs `git`, FORWARDED vs DROPPED (judged against intended flows). Build on these; don't re-explain from scratch.

## Status log
- **2026-12-15 — Week 1 cluster verified.** kind v1.37 (3 nodes Ready), Cilium 1.20.3 + Hubble healthy, kube-proxy absent, 6 app pods spread across both workers, `make verify` all PASS. Baseline evidence: `pentest/attacker → billing-api` is OPEN (flat network).
  Next: `gh auth login` → first commit → `gh repo create … --push`. Then Week 2: default-deny + allowlist CiliumNetworkPolicies in `k8s/policies/`.
