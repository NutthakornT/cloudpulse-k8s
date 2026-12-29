# Drill A: kill a billing-api pod (2026-12-29)

A planned failure drill. One billing-api pod was deleted while traffic was flowing,
to check that Kubernetes replaces it and that the replacement is locked down by the
same policies with no manual step.

## Hypothesis

The new pod has a new name and a new IP, but the same labels. Cilium derives a pod's
security identity from its labels, so every policy that selects `app=billing-api`
applies to the replacement from its first packet.

## Setup

- 2 billing-api replicas (`cloudpulse-worker`, `cloudpulse-worker2`), healthy cluster (`make verify` PASS).
- A watcher asked for `http://localhost:8080/api/invoices` through the gateway about
  twice a second, printing the HTTP status and a timestamp (`20:58:35` to `21:05:22`,
  roughly 800 requests).
- Kill: `kubectl -n cloudpulse delete pod billing-api-785c5fdb97-s7zth`.

## Result

| | Before | After |
|---|---|---|
| Killed pod | `billing-api-785c5fdb97-s7zth`, `10.244.2.48`, worker | gone |
| Replacement | n/a | `billing-api-785c5fdb97-lr874`, `10.244.2.192`, worker |
| **Cilium security identity** | `2073` | `2073` (same, both replicas) |
| Other replica `tbjf9` | running | untouched, 0 new restarts |
| Prometheus `up{app="billing-api"}` | 2 targets | 2 targets, the old pod's series gone |
| Time until all replicas Ready | n/a | **2 s** (measured from the start of `delete`) |
| `make pentest` | 30/30 | **30/30**, [`drill-a-pentest.txt`](drill-a-pentest.txt) |
| `make verify` | PASS | PASS |

The hypothesis holds. The replacement was tested like any other pod, for example
`billing-api@worker -> auth-api (lateral) -> TIMEOUT` is the new pod being blocked
from reaching auth-api, and its hardening check passed (non-root, read-only
filesystem, no token, no capabilities).

## The finding: not zero downtime

One request out of roughly 800 failed:

    20:59:26 200
    20:59:27 200
    20:59:27 502      <- the failed request
    20:59:28 200

Kubernetes recorded the kill in the same second:

    TIME                   REASON            OBJECT
    2026-12-29T13:59:27Z   Killing           billing-api-785c5fdb97-s7zth     (13:59:27 UTC = 20:59:27 local, UTC+7)
    2026-12-29T13:59:27Z   SuccessfulCreate  billing-api-785c5fdb97
    2026-12-29T13:59:27Z   Scheduled         billing-api-785c5fdb97-lr874
    2026-12-29T13:59:28Z   Started           billing-api-785c5fdb97-lr874
    2026-12-29T13:59:28Z   Unhealthy         billing-api-785c5fdb97-lr874     (readiness probe: connection refused, before the app listened)

So the 502 happened at the moment of the kill. Having two replicas meant only requests
in that window were affected: everything after it was served by the healthy replica
while the new pod waited for its readiness probe.

## How it showed up in monitoring

[`drill-a-grafana.png`](drill-a-grafana.png) (Grafana, last 15 minutes):

- "HTTP requests by status": a new **503** series (Hubble saw a 503 on the way to
  billing-api) next to the 200s.
- "App upstream calls by outcome": a new `billing-api error` series.
- The "HTTP 5xx" tile still read `0`. That was a dashboard bug, not a clean run:
  `increase()` ignores the first value of a series that did not exist before, so the
  first 503 ever seen was invisible. The tiles now show the running total since
  Hubble started (`sum(...)` without `increase`), so the first error counts.

## Likely mechanism (inferred, not observed)

The timing and the 503/502 chain fit this: a request was being routed to the old pod
as it began to stop, Cilium's L7 proxy (billing-api has L7 rules, so its traffic goes
through Envoy) could not reach it and answered 503, and the frontend turned that into
the 502 the client saw. I did not capture the proxy or frontend logs, so treat the
exact path as a hypothesis.

## Lessons

1. **Policies follow labels, not pods.** A new pod with the same labels gets the same
   identity (2073) and the same rules, with nothing to re-apply.
2. **Two replicas hide most, not all, of a pod loss.** A kill costs the requests
   already on their way to the dying pod.
3. **The test suite is also a post-incident check.** `make pentest` tests every
   running pod, so it covered the replacement without any change.
4. **A monitoring tile can say "0" and be wrong.** Check what a query does with new
   series before trusting a quiet panel.

## Possible mitigation (not applied)

Give pods time to leave the Service before they stop: a `preStop` sleep of a few
seconds, a longer `terminationGracePeriodSeconds`, and/or a retry on the frontend's
call to billing-api. Re-running this drill afterwards would give a before/after
comparison. Not done here, to keep the drill an honest record of the current setup.
