# Runbook: troubleshooting dropped traffic

For when two workloads that should talk to each other cannot, or when `make verify`
fails on a service-to-service or gateway gate. It is built from the three failure
drills: [A, pod kill](drill-a-pod-kill.md), [B, node drain](drill-b-node-drain.md) and
[C, bad policy](drill-c-bad-policy.md). Every step says which drill it comes from.

The traffic that must work: `frontend -> auth-api`, `frontend -> billing-api`,
`frontend -> kube-dns`, gateway `-> frontend`, Prometheus `-> GET /metrics`.
Everything else is dropped on purpose. Judge a drop against that list, not against
the word `DROPPED`.

## 0. Before you start (2 minutes)

    kubectl get nodes                  # 3 Ready?
    kubectl get pods -A | grep -v -E 'Running|Completed'     # anything Pending/Crash?
    make verify                        # which gate fails? that is your starting point
    cilium hubble port-forward &       # second terminal; hubble CLI needs it

Without the port-forward, `hubble observe` fails with `127.0.0.1:4245 connection
refused`.

## 1. What does the failure look like?

| Symptom | Likely meaning | Go to |
|---|---|---|
| Request hangs, then fails after a constant time (about 3 s in drill C) | Packets silently dropped (L3/L4 policy) | step 2 |
| Immediate `403` | An L7 rule matched the pod but not the method or path | step 4 |
| `502`/`503` for a second or so, then fine | A pod was stopping (restart, drain, rollout) | step 5 |
| `502`/`503` that never stops | A backend has no ready pod, or a policy drops the hop | step 2, then step 5 |
| Pod `Pending` after a node drain | Spread rule waiting for the node | step 6 |
| A whole node cannot reach the others, DNS fails on one node | Cilium health, not a policy | step 7 |

A constant timeout is not an error answer: an error comes back in milliseconds, a
timeout means the request waited. That alone tells you "dropped" before any tool does.

## 2. Find the drop with Hubble

Run this **while you reproduce the failure** (one request is enough):

    hubble observe --namespace cloudpulse --verdict DROPPED --follow

Hubble keeps only a short ring buffer per node. If you query the past
(`--last 20`) and get nothing, that does not mean there were no drops; they may have
been pushed out by newer traffic (Prometheus scrapes every 15 s). Reproduce it live
(drill C lost about 15 minutes here).

Read the line in three parts:

    frontend-...:46472 (ID:7770) <> billing-api-...:8080 (ID:2073)  policy-verdict:none INGRESS DENIED (TCP Flags: SYN)

1. **Who:** source and destination, with their Cilium identity (an identity is a
   number derived from the pod's labels).
2. **Which side decided:** `INGRESS` = the policy on the *receiving* pod,
   `EGRESS` = the policy on the *sending* pod. That names which policy file to open.
3. **`policy-verdict:none`:** the pod is in default-deny and no rule matched. (A named
   verdict would mean a rule did match.)

Three `SYN` lines about one second apart are TCP retrying a connection nobody
answers. Together they explain a ~3 s timeout.

Now compare with the traffic model above. If the dropped flow is one that must be
allowed, a policy is wrong. If it should not exist (for example `attacker ->
billing-api`), the drop is the system working.

## 3. Which rule should have matched?

Open the policy for the side from step 2. Order of checks, cheapest first:

1. **Selector typo.** The policy still reads `VALID` (`kubectl get cnp -A`) when a
   label matches no pod. Compare the labels in the policy with the pods':

       kubectl -n cloudpulse get pods --show-labels

   Drill C was one letter, `app: fronted`. Nothing reports it, only the traffic fails.
2. **Drift between the repo and the cluster.** The repo is the source of truth:

       kubectl diff -k k8s/policies     # empty output = no drift

   If it shows a change nobody committed, `make policies` re-applies the repo.
3. **Port, namespace or direction.** A rule on the wrong port, or in the wrong
   namespace, behaves exactly like a typo.

Fix, then prove it: `make policies && make verify && make pentest`. A fix is not
done until the **negative** tests still pass too (`make pentest`): opening a hole to
fix one flow is the easy mistake.

## 4. A 403 instead of a timeout

The pod is allowed to connect, but an L7 rule (method and path) denied the request
(`DELETE /invoices/1`, `GET /login`, `GET /metrics` from the wrong pod). The proxy
answers at once, which is why it is a fast `403` and not a timeout. The `403`s in
`make pentest` are expected. If a legitimate request gets one, check the method and
path in the matching policy (`30-auth-api-ingress`, `40-billing-api-ingress`).

## 5. A short burst of 502/503

Seen in all three drills: one request in about 800 to 1900 failed, exactly when a pod
was killed or evicted (drill A: 1 of ~800, drill B: 1 of 701, drill B2: 1 of 1917).
A request was probably routed to a pod as it began to stop (inferred, not captured).
No policy is involved. Check that it is brief:

    kubectl -n cloudpulse get pods -o wide       # all Running and 1/1?
    kubectl -n cloudpulse get events --sort-by=.lastTimestamp | tail -20

If it persists, look for a service with no ready pod (`READY 0/1`): the readiness
probe is failing, not the network.

## 6. After a node drain: Pending pods, and unbalanced pods

- With the spread rule and PodDisruptionBudgets, replacement pods wait `Pending`
  while the node is cordoned. `kubectl -n cloudpulse get events | grep FailedScheduling`
  says why (`didn't match pod topology spread constraints`). Each service then runs at
  one replica. `kubectl uncordon <node>` and they schedule by themselves (drill B2).
- A drain that "worked" can leave everything on one node (drill B baseline). Check:

      kubectl -n cloudpulse get pods -o wide

  Each service should have a pod on each worker. A spread rule only decides where
  *new* pods go; it never moves running pods. If a rollout leaves them skewed, the
  rule needs `matchLabelKeys: [pod-template-hash]` (already set in `k8s/base`).

## 7. A node cannot reach the others (not a policy)

Seen after a Docker restart ([incident write-up](incident-2026-12-21-worker2-dns.md)):
pods on one node lose DNS, `make verify` fails the cross-node health gate. No
`DROPPED` line will explain it. Restart the agents and wait about a minute:

    kubectl -n kube-system rollout restart ds/cilium
    sleep 60 && make verify

If the cluster is beyond repair: `make down && make up`.

## 8. Checklist to finish

- [ ] The failing flow works (`make verify` all PASS).
- [ ] The blocked flows are still blocked (`make pentest` all PASS).
- [ ] `kubectl diff -k k8s/policies` is empty.
- [ ] Note what the cause was, in one line, with the Hubble line that showed it.

## Known gaps

- Nothing in `verify.sh` checks for drift yet; step 3.2 is manual.
- The commands in step 3 (`get cnp`, `--show-labels`) are standard kubectl; the
  rest were used in the drills.
- The Grafana panel "Dropped flows: who was blocked" shows the same information as
  step 2 over time. It was not checked during drill C.
