# Drill B: drain a worker node (2026-12-30)

A planned failure drill. One worker was drained while traffic was flowing, to check
that the apps keep serving, that the replacement pods are locked down by the same
policies, and what the cluster looks like afterwards.

## What a drain does

`kubectl drain` cordons the node (no new pods are scheduled there) and evicts every
pod on it. Each pod's Deployment creates a replacement, and the scheduler puts it on a
node that is still open. DaemonSet pods (Cilium, Cilium Envoy) are skipped, because
they run once per node by design.

## Hypothesis

Every service has one replica on each worker (checked with `get pods -o wide` before
the drill). Draining `cloudpulse-worker2` should therefore leave one replica of each
service serving while the replacements start on `cloudpulse-worker`. I expected at
most a brief blip, like drill A, and the same policies on the new pods because their
labels, and so their Cilium identity, are the same.

## Setup

- Healthy cluster, `make verify` PASS (every gate), 3 nodes Ready.
- Placement before: `auth-api`, `billing-api` and `frontend` each had one pod on
  `cloudpulse-worker` and one on `cloudpulse-worker2`. Prometheus and kps-operator
  were on `cloudpulse-worker`, Grafana and kube-state-metrics on `cloudpulse-worker2`.
  Draining worker2 kept Prometheus running, so it recorded the whole event.
- A watcher asked for `http://localhost:8080/api/invoices` through the gateway about
  twice a second and logged local time (UTC+7) and the HTTP status:
  [`drill-b-watch.txt`](drill-b-watch.txt), 701 requests.
- Drain: `kubectl drain cloudpulse-worker2 --ignore-daemonsets --delete-emptydir-data`.

## Result

| | Value |
|---|---|
| Drain duration | **3.7 s** (`time`) |
| Pods evicted | 7: auth-api, billing-api, frontend, Grafana, kube-state-metrics, cert-manager-cainjector, cert-manager-webhook |
| Replacements | `Scheduled` in the same second as `Killing`, `Started` 1 to 2 s later, all on `cloudpulse-worker` |
| Requests | **700 of 701 returned 200**; one `502` at `13:31:43` |
| Event times | `Killing` at about `13:31:42` (events were 4m51s old at 13:36:33) |
| `make pentest` while drained | **30/30** PASS |
| Pods not Running afterwards | none |

The hypothesis holds: service continued, and the policies applied to the replacements
from their first packet. For example, the hardening checks passed on the new pods
(non-root, read-only filesystem, no token, no capabilities).

## Finding 1: one failed request, at the moment of the eviction

    13:31:42 200
    13:31:43 502      <- the failed request
    13:31:44 200

It coincides with the `Killing` events, the same as in drill A
([`drill-a-pod-kill.md`](drill-a-pod-kill.md)). The likely mechanism (inferred, not
observed) is the same: a request was routed to a pod that was already stopping. I did
not capture proxy or frontend logs.

The `Unhealthy ... connection refused` events at the time of the drill are the
replacements' first readiness probe before the app listened. That is normal startup.

## Finding 2: nothing moves back (the real result)

After `kubectl uncordon cloudpulse-worker2` the node was `Ready` again and **empty**:

    cloudpulse namespace   6 pods, all on cloudpulse-worker
    cert-manager           3 pods, all on cloudpulse-worker
    monitoring             4 pods, all on cloudpulse-worker

Kubernetes does not move running pods to rebalance. So the drain worked, and left the
cluster *more* fragile than before: losing `cloudpulse-worker` now takes down every
service at once, and nothing in our config prevents or even reports it.

The earlier layout was luck. The comment in the manifests said "2 replicas -> pods
spread over both workers", but the default scheduler only prefers spreading, it does
not guarantee it. It happened to work at first deploy.

## Coverage caveat

`make pentest` passed 30/30 while drained, but every per-node case ran on
`cloudpulse-worker`, because only one node had pods. That proves the policies hold on
the replacement pods. It says nothing about cross-node behaviour during the drain.

## What would fix it (not applied yet)

- `topologySpreadConstraints` on each Deployment (spread by `kubernetes.io/hostname`),
  so replicas are placed on different nodes by rule, not by luck.
- A PodDisruptionBudget (`minAvailable: 1`) per service, so a drain never evicts the
  last ready replica.
- cert-manager runs one replica per component, so it has the same exposure.
