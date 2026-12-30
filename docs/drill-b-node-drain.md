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

## Drill B2: the fix, and what it took (2026-12-30)

Changes in `k8s/base/`: `topologySpreadConstraints` (one replica per node, `maxSkew: 1`,
`DoNotSchedule`) and a `PodDisruptionBudget` with `minAvailable: 1` for `frontend`,
`auth-api` and `billing-api`, plus node affinity that keeps them off the control-plane.
Then the same drain was repeated.

### First attempt: green gates, wrong placement

My prediction was that the rolling update would leave one replica per worker. It did
not: all 6 pods ended up on `cloudpulse-worker2` and `cloudpulse-worker` was empty,
the baseline problem mirrored. `make verify` still passed.

Cause (reasoned from the pod ages and the scheduler's rules): a spread rule is only
checked when a pod is scheduled, never afterwards. During the rolling update the rule
also counted the old pods, which share the `app` label. When the second new pod was
placed, an old pod still stood on the other node, both nodes looked balanced, and the
scheduler picked `worker2`. Then the last old pod terminated and left the skew behind.

Fix: `matchLabelKeys: [pod-template-hash]`, so each rollout counts only pods of its own
revision. After re-applying, each service had one pod on each worker.

Another trap, found by reasoning before the first apply and not by a failure: the
control-plane node counts as an empty domain unless it is excluded, and then a rolling
update (3 pods at once) could never be placed. The node affinity rule removes it.

### The repeat drain

| | Baseline (B) | With spread + PDB (B2) |
|---|---|---|
| Drain duration | 3.7 s (7 pods: 3 app, Grafana, kube-state-metrics, 2 cert-manager) | 1.2 s (3 app pods; the others were already all on `worker`) |
| Replacements | `Running` on `worker` within seconds | **`Pending`**, held back by the spread rule |
| Replicas serving during the drain | 2 per service (both on `worker`) | **1 per service** |
| `ALLOWED DISRUPTIONS` while drained | no PDB | **0** |
| Requests | 700 of 701 OK | **1916 of 1917 OK**, [`drill-b2-watch.txt`](drill-b2-watch.txt) (the log also covers the whole Pending period and the reschedule after `uncordon`, with no other failure) |
| The failed request | `502` at 13:31:43 | `503` at 14:02:47, about 1 s after `Killing` (about 14:02:46) |
| After `uncordon` | worker2 empty, nothing moved | **Pending pods scheduled onto worker2 by themselves** |
| Final placement | all on `worker` | one replica of each service on each worker |
| `make verify` / `make pentest` | PASS / 30/30 | PASS / 30/30, [`drill-b2-pentest.txt`](drill-b2-pentest.txt) |

`make pentest` while drained passed with 21 cases, not 30: the script builds its cases
from the running pods, and there was one pod per service. Nothing failed.

The scheduler said why the replacements waited: `1 node(s) didn't match pod topology
spread constraints, 1 node(s) had untolerated taint(s), 1 node(s) were unschedulable`.
That is one node per reason: `worker` (would break the spread rule), the control-plane
(taint), `worker2` (cordoned).

### Trade-offs and what B2 does not fix

- **The eviction blip is still there.** One request failed about a second after the
  eviction, as in drills A and B. Spread and PDB fix placement, not that instant. The
  baseline showed a 502 and this run a 503; I did not capture which component answered,
  so I do not know why the status differs.
- **During a drain each service runs at 1 replica**, for as long as the node is out
  (about 6 minutes here). A budget of 1 stops planned maintenance from taking the last
  replica. It does not protect against a crash in that window.
- `DoNotSchedule` trades availability headroom for the guarantee. `ScheduleAnyway`
  would restore capacity at once, but would also recreate the baseline's co-location.
- Only the three app Deployments have these rules. cert-manager and the monitoring
  stack are one replica per component and still all run on `cloudpulse-worker`.
- A spread rule never moves running pods. It only decides where *new* ones go.
