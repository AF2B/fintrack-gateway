# How to start the service. The Makefile includes this file.

.PHONY: run

run: ## Start the service on http://127.0.0.1:8080, for one person without a login
	LISTEN_ADDRESS=127.0.0.1:8080 IDENTITY_MODE=single cabal run --verbose=1 fintrack-gateway -- serve
