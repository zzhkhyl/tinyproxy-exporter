# tinyproxy + Prometheus exporter -- developer shortcuts.
#
# Run from the repository root.

SHELL := /bin/sh

GO          ?= go
MODULE_DIR  := exporter
IMAGE_TAG   ?= local
VERSION     ?= $(shell git describe --tags --always --dirty 2>/dev/null || echo dev)
REVISION    ?= $(shell git rev-parse --short HEAD 2>/dev/null || echo unknown)
# 提交时间，不是构建时间：同一提交反复构建结果一致，且只在提交变化时失效缓存。
BUILD_DATE  ?= $(shell git log -1 --format=%cI 2>/dev/null || echo unknown)
TARGET_OS   ?= linux
TARGET_ARCH ?= amd64

# 合并镜像里 tinyproxy 的版本跟随上游（基础镜像的 Alpine 仓库里的包版本），与
# VERSION 无关。留空则不写入 OCI label、也不做一致性校验；要复现发布镜像就填
# `make upstream-version` 的输出，例如 TINYPROXY_VERSION=1.11.2。
TINYPROXY_VERSION ?=
ALPINE_IMAGE := $(shell sed -n 's/^FROM[[:space:]]\{1,\}\(alpine:[^[:space:]]*\).*/\1/p' Dockerfile | head -n1)

# Build time network overrides. Set these when dl-cdn.alpinelinux.org or
# proxy.golang.org are unreachable from the build host, for example:
#   make images APK_MIRROR=https://mirrors.aliyun.com/alpine \
#               GOPROXY=https://mirrors.aliyun.com/goproxy,direct
APK_MIRROR  ?=
GOPROXY     ?= https://proxy.golang.org,direct

.DEFAULT_GOAL := help

.PHONY: help
help: ## Show this help.
	@grep -E '^[a-zA-Z_-]+:.*?## .*$$' $(MAKEFILE_LIST) \
		| awk 'BEGIN {FS = ":.*?## "}; {printf "  \033[36m%-18s\033[0m %s\n", $$1, $$2}'

.PHONY: fmt
fmt: ## Format the Go sources.
	cd $(MODULE_DIR) && $(GO) fmt ./...

.PHONY: vet
vet: ## Run go vet.
	cd $(MODULE_DIR) && $(GO) vet ./...

.PHONY: test
test: ## Run the unit tests with the race detector.
	cd $(MODULE_DIR) && $(GO) test -race -count=1 ./...

.PHONY: build
build: ## Compile every package.
	cd $(MODULE_DIR) && $(GO) build ./...

.PHONY: binary-linux
binary-linux: ## Cross compile the static binary used by Dockerfile.slim.
	cd $(MODULE_DIR) && CGO_ENABLED=0 GOOS=$(TARGET_OS) GOARCH=$(TARGET_ARCH) $(GO) build \
		-trimpath \
		-ldflags "-s -w -X main.version=$(VERSION) -X main.revision=$(REVISION) -X main.buildDate=$(BUILD_DATE)" \
		-o bin/tinyproxy-exporter-$(TARGET_OS)-$(TARGET_ARCH) .

.PHONY: run
run: ## Run the exporter locally (expects TINYPROXY_* environment variables).
	cd $(MODULE_DIR) && $(GO) run .

.PHONY: upstream-version
upstream-version: ## Print the upstream tinyproxy version bundled in the image.
	docker run --rm $(ALPINE_IMAGE) sh -c 'apk add --no-cache -q tinyproxy >/dev/null && apk list --installed tinyproxy'

.PHONY: images
images: ## Build the combined tinyproxy + exporter image (multi stage Dockerfile).
	docker build \
		--build-arg APK_MIRROR=$(APK_MIRROR) \
		--build-arg GOPROXY=$(GOPROXY) \
		--build-arg TINYPROXY_VERSION=$(TINYPROXY_VERSION) \
		--build-arg VERSION=$(VERSION) \
		--build-arg REVISION=$(REVISION) \
		--build-arg BUILD_DATE=$(BUILD_DATE) \
		-t tinyproxy-exporter:$(IMAGE_TAG) .

.PHONY: images-offline
images-offline: binary-linux ## Build the combined image from a locally compiled binary.
	docker build -f Dockerfile.slim \
		--build-arg APK_MIRROR=$(APK_MIRROR) \
		--build-arg TINYPROXY_VERSION=$(TINYPROXY_VERSION) \
		--build-arg TARGETOS=$(TARGET_OS) --build-arg TARGETARCH=$(TARGET_ARCH) \
		-t tinyproxy-exporter:$(IMAGE_TAG) .

.PHONY: up
up: ## Run the production stack (GHCR `latest` image).
	docker compose up -d

.PHONY: up-dev
up-dev: ## Run the development stack (build images locally).
	docker compose -f docker-compose.dev.yml up -d --build

.PHONY: down
down: ## Stop the production stack.
	docker compose down

.PHONY: down-dev
down-dev: ## Stop the development stack.
	docker compose -f docker-compose.dev.yml down

.PHONY: logs
logs: ## Follow the production stack logs.
	docker compose logs -f

.PHONY: logs-dev
logs-dev: ## Follow the development stack logs.
	docker compose -f docker-compose.dev.yml logs -f

.PHONY: clean
clean: ## Remove local build artifacts.
	rm -rf $(MODULE_DIR)/bin
