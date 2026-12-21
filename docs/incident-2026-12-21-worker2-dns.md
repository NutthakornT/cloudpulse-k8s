# Incident: worker2 pods lost DNS after a restart (2026-12-21)

An unplanned failure drill. Nothing was staged: the cluster came back from a
restart half-broken, the test suite caught it, and Hubble/Cilium status located it.

## Summary

After all containers restarted together (pods showed `1 (13m ago)` after 28 h up),
every pod on `cloudpulse-worker2` could not resolve service names. Pods on
`cloudpulse-worker` were fine. Fixed by a rolling restart of the Cilium agents.
No network policy was involved, and no policy was weakened.

## Symptoms

`make pentest` went from 19/19 to 3 FAILs, all `frontend` cases:

    FAIL  [frontend-egress] frontend -> Kubernetes API (443) -> got ERR, expected TIMEOUT
    FAIL  [auth-api-ingress] frontend -> auth-api GET /login (POST only) -> got ERR, expected 403
    FAIL  [billing-api-ingress] frontend -> billing-api DELETE /invoices/1 -> got ERR, expected 403

`ERR` means "some exception that was not a timeout", so it did not say *why*.

## Diagnosis (in order)

1. **Is it a policy hole?** Printing the real exception from the frontend pod gave
   `URLError(gaierror(-3, 'Temporary failure in name resolution'))`. The lookup
   failed before any connection was opened, so no traffic got through. Not a hole.
2. **Are the policies still applied?** `kubectl -n cloudpulse get cnp` showed all six
   policies `VALID`. Not a missing policy.
3. **Which pods fail?** A DNS lookup from every app pod:

   | Node | Pods | `gethostbyname("auth-api")` |
   |---|---|---|
   | cloudpulse-worker (10.244.2.x) | auth-api, billing-api, frontend | resolves |
   | cloudpulse-worker2 (10.244.1.x) | auth-api, billing-api, frontend | fails |

   Both CoreDNS pods run on the control-plane, so worker2 -> control-plane was broken.
4. **Confirm with Cilium's own probe.** `cilium-dbg status` on each agent:

   | Agent | Node | Cluster health | WireGuard |
   |---|---|---|---|
   | cilium-4x9ls | worker | 3/3 reachable | Peers: 2 |
   | cilium-nglxf | worker2 | **2/3 reachable** | Peers: 2 |
   | cilium-zl576 | control-plane | **2/3 reachable** | Peers: 2 |

   Worker2 and the control-plane could not reach each other. `cilium status`
   (summary) still said `OK` for everything.

## Fix and result

    kubectl -n kube-system rollout restart ds/cilium
    kubectl -n kube-system rollout status ds/cilium

Afterwards every agent reported full reachability, DNS worked from all six pods,
and `make verify` and `make pentest` passed again.

## Root cause

The cross-node path between worker2 and the control-plane was stale after the
restart; restarting the agents rebuilt it. I did not capture WireGuard handshake
state before the fix, so the exact stale component (WireGuard peer state or the
VXLAN tunnel) is not proven.

## Why the tests missed it for so long

`pentest.sh` and `verify.sh` ran each case from `deploy/<name>`, which is **one
arbitrary pod**. Earlier runs happened to pick pods on the healthy worker.
A node-specific failure was invisible until `deploy/frontend` landed on worker2.

## Changes made because of this

- `scripts/pentest.sh`: the per-pod cases now run from **every** running pod of the
  app, and the output shows the node (`frontend@worker2`). 19 cases became 24.
- `scripts/verify.sh`: new gates, "every node reaches every other node (Cilium
  health)" and "DNS works from every app pod"; the frontend traffic checks run from
  every frontend pod.

## Runbook: after a Docker or Windows restart

    kubectl get nodes                        # 3 Ready
    make verify                              # includes the cross-node gates
    # If "every node reaches every other node" fails:
    kubectl -n kube-system rollout restart ds/cilium
    make verify && make pentest
