# CloudPulse-K8s

Zero-Trust microservices lab on Kubernetes: **kind** + **Cilium (eBPF)** + **Hubble**.

Default-deny, identity-based microsegmentation with kernel-level flow visibility,
running locally on WSL 2.

> 🚧 Work in progress: Week 1 (cluster + microservices scaffolding). Full write-up coming in Week 4.

## Quick start
```bash
make up        # kind cluster -> Cilium/Hubble -> build/load images -> deploy -> verify
make hubble-ui # service map at http://localhost:12000
make down      # delete the cluster
```
