# Drill C: a bad policy, diagnosed with Hubble (2026-12-29)

A planned failure drill. A one-word mistake was applied to a live policy, and the
cause had to be found from the symptoms, with Hubble, without reading the policy
files first.

## Setup

- Healthy cluster, `make verify` PASS, Hubble relay forwarded (`cilium hubble port-forward`).
- A script picked one of three possible policy mistakes at random and applied it to
  the cluster only (the repo files were not changed). The person doing the diagnosis
  did not know which one was applied, and the answer was kept in a hidden file until
  the diagnosis was reported.
- Applied at **21:41:19** (UTC+7).

## Symptoms

- The gateway answered `GET /api/invoices` with **502**.
- `make verify` failed on the frontend -> billing-api gates.
- Every failing request took **about 3 s** (`3017ms` to `3021ms` in Hubble's
  `http-response` lines). First seen at 21:42:47.

## Diagnosis, step by step

1. **Dropped flows, first try: nothing.** `hubble observe --namespace cloudpulse
   --verdict DROPPED --last 20` returned no lines. This was run about 12 minutes after
   the failing requests. Hubble keeps flows in a small in-memory ring buffer per node,
   and the constant background traffic (Prometheus scrapes every 15 s) had pushed the
   old drop events out. No traffic had hit the broken path since, so there was nothing
   new to drop. About 15 minutes went on this detour.
2. **The 3 s clue.** An error returned by a proxy or an application comes back in
   milliseconds. A constant ~3 s means the request waited and timed out: packets were
   being silently dropped on the way to billing-api, not answered with an error.
3. **Reproduce live.** With `hubble observe --namespace cloudpulse --verdict DROPPED
   --follow` running, one request through the gateway produced:

       14:58:30.332  frontend-…:46472 (ID:7770) <> billing-api-…:8080 (ID:2073)  policy-verdict:none INGRESS DENIED (TCP Flags: SYN)
       14:58:30.332  …                                                          Policy denied DROPPED (TCP Flags: SYN)
       14:58:31.357  …  (same, retry 1 s later)
       14:58:32.381  …  (same, retry 2 s later)

   Three SYN packets one second apart are TCP retrying a connection nobody answers,
   which explains the 3 s. Time of this line: **21:58:30**.
4. **Reading the line.**
   - Source `frontend` (identity 7770), destination `billing-api` (identity 2073).
   - `INGRESS`: the decision is made by the policy on the *receiving* pod, billing-api.
   - `policy-verdict:none`: a default-deny is active and no rule matched.
   - The flow is frontend -> billing-api, which the traffic model says must be allowed.
   So the policy that should allow it, `40-billing-api-ingress`, was not matching.
5. **Find the field.** `kubectl diff -k k8s/policies` (live cluster against the repo)
   shows the difference. The diff output was not saved; the change that had been
   applied was `app: frontend` -> `app: fronted` under `fromEndpoints` in
   `billing-api-ingress`.

## Root cause

```yaml
ingress:
  - fromEndpoints:
      - matchLabels:
          app: fronted      # typo, should be "frontend"
```

The policy still selects billing-api, so billing-api stays in default-deny for
ingress. Its only allow rule accepts pods labelled `app=fronted`; no pod has that
label. The real frontend carries `app=frontend`, matches nothing, falls through to
deny, and Cilium logs `INGRESS DENIED`.

Nothing flags this. `kubectl get cnp` still shows the policy as `VALID`, because a
label that no pod uses is valid YAML and a valid selector. Only the traffic fails.

## Fix and proof

`make policies` re-applied the policies from the repo. Then `make verify` PASS and
`make pentest` **30/30 PASS** ([`drill-c-pentest.txt`](drill-c-pentest.txt)), with the
fix complete by 22:27.

## Timeline

| Time (UTC+7) | Event |
|---|---|
| 21:41:19 | Mistake applied |
| 21:42:47 | First failing request seen by Hubble (502, ~3 s) |
| ~21:55 | `--verdict DROPPED --last 20` shows nothing (ring buffer rotated) |
| 21:58:30 | Live Hubble view shows `INGRESS DENIED` frontend -> billing-api |
| ~22:22 | Diagnosis reported: policy 40, ingress, frontend -> billing-api; field `fronted` |
| 22:27 | `make policies`, `make verify`, `make pentest` all pass |

Time from mistake to a pinpointed denial: 17 minutes, of which about 15 were the
buffer detour. The stopwatch was not running when the diagnosis was completed, so the
~22:22 is approximate. The whole drill, including the pauses to ask and answer
questions, took about 45 minutes.

## Lessons

1. **A policy typo that keeps the policy valid is silent.** There is no error, only
   dropped traffic. The signal is `verify` failing and Hubble showing `DENIED` between
   two workloads that should talk.
2. **Read the verdict line in three parts:** who (source/destination identity),
   which side decides (`INGRESS` = the receiver's policy, `EGRESS` = the sender's),
   and `policy-verdict:none` (default-deny with no matching rule). That narrows the
   search to one policy file.
3. **Hubble's buffer is short.** If a query for past drops comes back empty, do not
   conclude there were none. Reproduce the failure while `--follow` is running.
4. **A constant timeout is a different symptom from an error response.** About 3 s
   every time pointed at silently dropped packets before any Hubble line was read.
5. **The repo is the source of truth, and drift is checkable:**
   `kubectl diff -k k8s/policies` found the change, and `make policies` reverted it.

## Possible follow-ups (not done)

- Add a drift check (`kubectl diff -k k8s/policies` must be empty) to `verify.sh`.
- The dashboard's "Dropped flows: who was blocked" panel is built to show exactly
  `frontend -> billing-api`; it was not checked during this drill.
