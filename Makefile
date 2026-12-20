# CloudPulse-K8s: one-command workflows. Run `make help`.
CLUSTER    ?= cloudpulse
CILIUM_VER ?= 1.20.3
VERSION    ?= 0.1.0
SERVICES   := frontend auth-api billing-api

.PHONY: help up cluster cilium build load deploy verify hubble-ui hubble-pf policies pentest down

help: ## Show targets
	@grep -E '^[a-z-]+:.*##' $(MAKEFILE_LIST) | awk -F':.*## ' '{printf "  %-11s %s\n", $$1, $$2}'

up: cluster cilium build load deploy policies verify ## Full rebuild from zero

cluster: ## Create the kind cluster (nodes stay NotReady until Cilium)
	kind create cluster --config cluster/kind-config.yaml
	kubectl get nodes -o wide

cilium: ## Install/upgrade Cilium + Hubble via Helm and wait for health
	helm repo add cilium https://helm.cilium.io --force-update
	helm upgrade --install cilium cilium/cilium --version $(CILIUM_VER) \
	  --namespace kube-system -f cilium/values.yaml
	cilium status --wait

build: ## Build service images
	@for s in $(SERVICES); do \
	  docker build -t cloudpulse/$$s:$(VERSION) services/$$s || exit 1; done

load: ## Copy images into the kind nodes (no registry needed)
	@for s in $(SERVICES); do \
	  kind load docker-image cloudpulse/$$s:$(VERSION) --name $(CLUSTER) || exit 1; done

deploy: ## Apply manifests and wait until available
	kubectl apply -k k8s/base
	kubectl apply -k k8s/pentest
	kubectl -n cloudpulse wait --for=condition=Available deploy --all --timeout=180s
	kubectl -n pentest wait --for=condition=Available deploy --all --timeout=300s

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
