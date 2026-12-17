.PHONY: help application build sign package bundle fixture day1 day1-negative day1-wrongkey down lint test

help: ## Show this help
	@grep -E '^[a-zA-Z0-9_-]+:.*?## .*$$' $(MAKEFILE_LIST) | \
		awk 'BEGIN {FS = ":.*?## "}; {printf "  %-12s %s\n", $$1, $$2}'

application: ## Online: verify application 0.1.0 from GHCR against the pinned digest and key, then copy it into build/application-ctf
	@bash scripts/product.sh application

build: ## Check the contract dependencies, then add the Product, unsigned, to build/product-ctf (needs build/application-ctf)
	@bash scripts/product.sh build

sign: ## Sign the Product: SIGNING_KEY (with PRODUCT_VERIFY_KEY), or a throwaway key under build/keys
	@bash scripts/product.sh sign

package: ## Recursive transfer into build/package/ctf, then check-package (offline gate)
	@bash scripts/product.sh package

bundle: ## Online: fetch the fixture bundle under build/fixture with flux 2.10+ (run first, in the devcontainer)
	@bash scripts/fixture.sh bundle

fixture: ## Host. Test setup, not the Product: bring up a kind target with no application from the fixture bundle (needs docker, kind, helm, kubectl, jq, curl, tar, OCM 0.24+; checked first)
	@bash scripts/fixture.sh up

day1: ## Host. Day 1 in the tools image on the kind network: verify, import, deploy, accept, the node pull check, evidence scan (needs make package, make fixture; needs docker, jq, openssl)
	@bash scripts/isolated.sh image
	@bash scripts/isolated.sh run

day1-negative: ## Host. A control, then four tampered packages: each must stop at verify with its own step and reason, and the target must stay clean
	@bash scripts/isolated.sh image
	@bash scripts/isolated.sh negative

day1-wrongkey: ## Host. Wrong-key experiment: needs a fresh target (make down, make fixture) and no application; the Component must not become ready
	@bash scripts/isolated.sh image
	@bash scripts/isolated.sh wrongkey

down: ## Host. Delete the fixture's kind cluster and registry
	@bash scripts/fixture.sh down

lint: ## Lint shell scripts
	shellcheck -x scripts/*.sh test/*.sh

test: ## Run the test suite (needs network: the application is verified from GHCR on the first run)
	@bash test/run.sh
