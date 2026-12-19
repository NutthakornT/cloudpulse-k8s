#!/usr/bin/env bash
# Week 1 verification gates for CloudPulse-K8s. Exit code 0 = all PASS.
set -uo pipefail

NS=cloudpulse
fail=0

check() {  # check "<description>" <command...>
  local desc=$1; shift
  if "$@" >/dev/null 2>&1; then echo "  PASS  $desc"; else echo "  FAIL  $desc"; fail=1; fi
}

# Fetch a URL from *inside* a pod using Python (the app images have no curl).
http_from_frontend() {
  kubectl -n "$NS" exec deploy/frontend -- python -c \
    "import urllib.request,sys; urllib.request.urlopen(sys.argv[1], timeout=5)" "$1"
}

echo "== Cluster & CNI =="
check "all nodes Ready"                    kubectl wait --for=condition=Ready nodes --all --timeout=60s
check "Cilium healthy"                     cilium status --wait --wait-duration 2m
check "kube-proxy absent (eBPF replaces it)" bash -c '! kubectl -n kube-system get ds kube-proxy'
check "Hubble Relay available"             kubectl -n kube-system wait --for=condition=Available deploy/hubble-relay --timeout=60s

echo "== Workloads =="
check "cloudpulse deployments Available"   kubectl -n "$NS" wait --for=condition=Available deploy --all --timeout=90s
check "attacker pod Available"             kubectl -n pentest wait --for=condition=Available deploy/attacker --timeout=90s

echo "== Service-to-service traffic =="
check "frontend -> auth-api   (/api/login)"    http_from_frontend http://localhost:8080/api/login?user=alice
check "frontend -> billing-api (/api/invoices)" http_from_frontend http://localhost:8080/api/invoices

echo "== Zero-Trust baseline (lateral movement) =="
if kubectl -n pentest exec deploy/attacker -- curl -s -m 3 -o /dev/null http://billing-api.$NS:8080/invoices; then
  echo "  OPEN  pentest/attacker -> billing-api is reachable (flat network: expected in Week 1, Week 2 must make this DROPPED)"
else
  echo "  BLOCKED pentest/attacker -> billing-api (policies are enforcing)"
fi

echo
if [ $fail -eq 0 ]; then echo "RESULT: all gates passed"; else echo "RESULT: some gates FAILED"; fi
exit $fail
