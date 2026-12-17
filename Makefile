.PHONY: help application build sign package lint test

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

lint: ## Lint shell scripts
	shellcheck -x scripts/*.sh test/*.sh

test: ## Run the test suite (needs network: the application is verified from GHCR on the first run)
	@bash test/run.sh
