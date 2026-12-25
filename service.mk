# Targets that only a service needs; the Makefile includes this file.

# `make run` starts the service; any other command: make run ARGS="version"
ARGS  ?= serve
IMAGE ?= $(APP):local

.PHONY: image

image: ## Build the container image
	docker build --tag $(IMAGE) .
