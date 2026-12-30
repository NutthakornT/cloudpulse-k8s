#!/usr/bin/env bash
# Verification gates for CloudPulse-K8s. Exit code 0 = all PASS.
set -uo pipefail

NS=cloudpulse
fail=0

check() {  # check "<description>" <command...>
  local desc=$1; shift
  if "$@" >/dev/null 2>&1; then echo "  PASS  $desc"; else echo "  FAIL  $desc"; fail=1; fi
}

# Fetch a URL from *inside* EVERY frontend pod using Python (the app images have
# no curl). All pods, not one: a node cut off from the others hides behind a
# healthy pod on another node.
http_from_frontend() {
  local pods pod
  pods=$(kubectl -n "$NS" get pods -l app=frontend --field-selector=status.phase=Running -o name)
  [ -n "$pods" ] || return 1
  for pod in $pods; do
    kubectl -n "$NS" exec "$pod" -- python -c \
      "import urllib.request,sys; urllib.request.urlopen(sys.argv[1], timeout=5)" "$1" || return 1
  done
}

# Every app pod, on every node, must resolve service names (DNS runs on the control-plane).
dns_from_every_pod() {
  local pods pod
  pods=$(kubectl -n "$NS" get pods --field-selector=status.phase=Running -o name)
  [ -n "$pods" ] || return 1
  for pod in $pods; do
    kubectl -n "$NS" exec "$pod" -- python -c \
      "import socket; socket.gethostbyname('auth-api')" || return 1
  done
}

echo "== Cluster & CNI =="
check "all nodes Ready"                    kubectl wait --for=condition=Ready nodes --all --timeout=60s
check "Cilium healthy"                     cilium status --wait --wait-duration 2m
check "kube-proxy absent (eBPF replaces it)" bash -c '! kubectl -n kube-system get ds kube-proxy'
check "Hubble Relay available"             kubectl -n kube-system wait --for=condition=Available deploy/hubble-relay --timeout=60s

# Every agent must use WireGuard and see the other 2 nodes as peers.
wireguard_on_all_nodes() {
  local pod pods
  pods=$(kubectl -n kube-system get pods -l k8s-app=cilium -o name)
  [ -n "$pods" ] || return 1
  for pod in $pods; do
    kubectl -n kube-system exec "$pod" -c cilium-agent -- cilium-dbg status |
      grep -Eq '^Encryption:.*Wireguard.*Peers: 2' || return 1
  done
}
check "WireGuard encryption on all nodes"  wireguard_on_all_nodes

# "cilium status" can say OK while two nodes cannot reach each other (seen after a
# Docker restart). Each agent probes all nodes: "3/3 reachable" means N/N.
cluster_health_once() {
  local pod pods
  pods=$(kubectl -n kube-system get pods -l k8s-app=cilium -o name)
  [ -n "$pods" ] || return 1
  for pod in $pods; do
    kubectl -n kube-system exec "$pod" -c cilium-agent -- cilium-dbg status |
      grep -Eq 'Cluster health: +([0-9]+)/\1 reachable' || return 1
  done
}
# Right after (re)starting the agents the probes need about a minute to converge (seen
# locally after `make cilium`, and on the first CI run). Retry for up to 150 s; a node
# that stays unreachable (the 2026-12-21 incident) still fails once the time is up.
cluster_health_full() {
  local i
  for i in $(seq 1 30); do
    cluster_health_once && return 0
    sleep 5
  done
  return 1
}
check "every node reaches every other node (Cilium health)" cluster_health_full

echo "== Workloads =="
check "cloudpulse deployments Available"   kubectl -n "$NS" wait --for=condition=Available deploy --all --timeout=90s
check "attacker pod Available"             kubectl -n pentest wait --for=condition=Available deploy/attacker --timeout=90s

echo "== Service-to-service traffic =="
check "DNS works from every app pod (all nodes)" dns_from_every_pod
check "frontend -> auth-api   (/api/login)"    http_from_frontend http://localhost:8080/api/login?user=alice
check "frontend -> billing-api (/api/invoices)" http_from_frontend http://localhost:8080/api/invoices

echo "== Gateway (from your machine) =="
check "localhost:8080/api/invoices via the gateway" \
  curl -sf -o /dev/null -m 5 --retry 10 --retry-delay 3 --retry-all-errors http://localhost:8080/api/invoices

# Trust only our lab CA (public certificate, not the key); no "curl -k".
CA=$(mktemp); trap 'rm -f "$CA"' EXIT
kubectl -n cert-manager get secret cloudpulse-ca -o jsonpath='{.data.tls\.crt}' | base64 -d > "$CA"
check "https://localhost:8443 with a certificate from our CA" \
  curl -sf -o /dev/null -m 5 --retry 10 --retry-delay 3 --retry-all-errors --cacert "$CA" https://localhost:8443/api/invoices

echo "== Zero Trust (lateral movement) =="
# Only a timeout (curl exit 28 = packets dropped) passes. Any other error, such as
# a missing attacker pod, must not be mistaken for "blocked".
kubectl -n pentest exec deploy/attacker -- curl -s -m 3 -o /dev/null http://billing-api.$NS:8080/invoices >/dev/null 2>&1
rc=$?
case $rc in
  28) echo "  PASS  pentest/attacker -> billing-api is dropped" ;;
  0)  echo "  FAIL  pentest/attacker -> billing-api is OPEN (run: make policies)"; fail=1 ;;
  *)  echo "  FAIL  attacker test could not run cleanly (exit $rc)"; fail=1 ;;
esac

echo
if [ $fail -eq 0 ]; then echo "RESULT: all gates passed"; else echo "RESULT: some gates FAILED"; fi
exit $fail
