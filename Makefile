# CloudPulse-K8s: one-command workflows. Run `make help`.
CLUSTER    ?= cloudpulse
CILIUM_VER ?= 1.20.3
VERSION    ?= 0.1.0
CERTMGR_VER ?= v1.22.0
GWAPI_VER  ?= v1.6.3
KPS_VER    ?= 96.9.1
GWAPI_URL  := https://raw.githubusercontent.com/kubernetes-sigs/gateway-api/$(GWAPI_VER)/config/crd/standard
GWAPI_CRDS := gatewayclasses gateways httproutes referencegrants grpcroutes backendtlspolicies tlsroutes
SERVICES   := frontend auth-api billing-api

.PHONY: help up cluster cilium build load deploy verify hubble-ui hubble-pf policies pentest down certs monitoring prometheus grafana

help: ## Show targets
	@grep -E '^[a-z-]+:.*##' $(MAKEFILE_LIST) | awk -F':.*## ' '{printf "  %-11s %s\n", $$1, $$2}'

up: cluster cilium certs build load deploy policies monitoring verify ## Full rebuild from zero

cluster: ## Create the kind cluster (nodes stay NotReady until Cilium)
	kind create cluster --config cluster/kind-config.yaml
	kubectl get nodes -o wide

cilium: ## Install/upgrade Cilium + Hubble via Helm and wait for health
	@for c in $(GWAPI_CRDS); do \
	  kubectl apply --server-side -f $(GWAPI_URL)/gateway.networking.k8s.io_$$c.yaml || exit 1; done
	helm repo add cilium https://helm.cilium.io --force-update
	helm upgrade --install cilium cilium/cilium --version $(CILIUM_VER) \
	  --namespace kube-system -f cilium/values.yaml
	# Restart so a config change on an existing cluster takes effect
	kubectl -n kube-system rollout restart deploy/cilium-operator ds/cilium ds/cilium-envoy
	cilium status --wait

certs: ## Install cert-manager (issues the Gateway's TLS certificate)
	helm upgrade --install cert-manager cert-manager --repo https://charts.jetstack.io \
	  --version $(CERTMGR_VER) --namespace cert-manager --create-namespace \
	  --set crds.enabled=true --wait

build: ## Build service images
	@for s in $(SERVICES); do \
	  docker build -t cloudpulse/$$s:$(VERSION) services/$$s || exit 1; done

load: ## Copy images into the kind nodes (no registry needed)
	@for s in $(SERVICES); do \
	  kind load docker-image cloudpulse/$$s:$(VERSION) --name $(CLUSTER) || exit 1; done

deploy: ## Apply manifests and wait until available
	kubectl apply -k k8s/base
	kubectl apply -k k8s/pentest
	kubectl apply -k k8s/gateway
	kubectl -n cloudpulse wait --for=condition=Available deploy --all --timeout=180s
	kubectl -n pentest wait --for=condition=Available deploy --all --timeout=300s

monitoring: ## Install Prometheus + Grafana and the Cilium/Hubble scrape targets
	helm upgrade --install monitoring kube-prometheus-stack \
	  --repo https://prometheus-community.github.io/helm-charts --version $(KPS_VER) \
	  --namespace monitoring --create-namespace -f monitoring/values.yaml --wait --timeout 8m
	kubectl apply -k k8s/monitoring

prometheus: ## Open Prometheus (http://localhost:9090), Ctrl+C to stop
	kubectl -n monitoring port-forward svc/kps-prometheus 9090:9090

grafana: ## Open Grafana (http://localhost:3000, user admin), prints the password, Ctrl+C to stop
	@echo "user: admin   password: $$(kubectl -n monitoring get secret grafana -o jsonpath='{.data.admin-password}' | base64 -d)"
	kubectl -n monitoring port-forward svc/grafana 3000:80

verify: ## Run the verification gates
	./scripts/verify.sh

policies: ## Apply CiliumNetworkPolicies
	kubectl apply -k k8s/policies

pentest: ## Prove the policies block lateral movement
	./scripts/pentest.sh

hubble-ui: ## Open Hubble UI (http://localhost:12000)
	cilium hubble ui

hubble-pf: ## Port-forward Hubble Relay so the `hubble` CLI works
	cilium hubble port-forward

down: ## Delete the cluster
	kind delete cluster --name $(CLUSTER)
