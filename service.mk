# Targets that only a service needs; the Makefile includes this file.

# `make run` starts the service; any other command: make run ARGS="version"
ARGS  ?= serve
IMAGE ?= $(APP):local

# A laptop has no login proxy, so only the laptop may reach the gateway.
run: export IDENTITY_MODE  ?= single
run: export LISTEN_ADDRESS ?= 127.0.0.1:8080

.PHONY: image

image: ## Build the container image
	docker build --tag $(IMAGE) .
