SHELL := /bin/bash
.PHONY: all
all: update test build

# These images need to be synced with the default values in the Dockerfile.
EL8_BUILD_IMAGE ?= registry.redhat.io/openshift/golang-builder:golang-builder-v1.26-rhel8
EL9_BUILD_IMAGE ?= registry.redhat.io/openshift/golang-builder:golang-builder-v1.26-rhel9
BASE_IMAGE ?= registry.redhat.io/ubi9/ubi-minimal-pqc:latest

# In openshift ci (Prow), we need to set $HOME to a writable directory else tests will fail
# because they don't have permissions to create /.local or /.cache directories
# as $HOME is set to "/" by default.
ifeq ($(HOME),/)
export HOME=/tmp/home
endif

# Set yq version to latest v4
YQ_VERSION := v4.47.1

# Identity of this make process. update-modules uses it to avoid tidying
# twice in one invocation (parse-time repair, then the update-modules recipe).
export HIVE_MAKE_PID := $(shell echo $$PPID)

# Snapshot git status before any repair. Sub-makes inherit the variable and
# keep this snapshot, so `make verify` can see files changed while parsing.
ifndef HIVE_PARSE_SNAPSHOT_DONE
$(shell mkdir -p _output && git status --porcelain=v1 -uall > _output/git-status-at-parse.txt)
export HIVE_PARSE_SNAPSHOT_DONE := 1
endif

# build-machinery lists packages with `go list -mod=vendor` while this file
# is parsed. When go.mod has moved and vendor/ has not, that list fails and
# every later build target is empty. Repair first; a consistent tree only
# pays for the two probes. `make clean` / `make help` do not need modules.
# `make modcheck` only reports drift, and `make modfix` only copies shared
# requirements; neither may repair. `make -n` must not repair because
# $(shell) is not suppressed by dry-run. Short flags are the first word of
# MAKEFLAGS; long options follow a leading space, and firstword skips that
# space, so `n` inside `--no-print-directory` would look like dry-run.
# Prepending `-` yields `-n` for a real dry-run and `-` when no short flags
# are set.
ifneq ($(findstring n,$(firstword -$(MAKEFLAGS))),)
_module_probe := ok
else ifeq ($(filter-out clean help modcheck modfix,$(or $(MAKECMDGOALS),all)),)
_module_probe := ok
else
_module_probe := $(shell \
	if go list -mod=vendor -m >/dev/null 2>&1 && \
	   (cd apis && go list -mod=vendor -m >/dev/null 2>&1); then \
		echo ok; \
	else \
		echo repair; \
	fi)
endif
ifeq ($(_module_probe),repair)
_module_sync_rc := $(shell mkdir -p _output && bash hack/update-modules.sh >_output/update-modules-parse.log 2>&1; echo $$?)
ifneq ($(strip $(_module_sync_rc)),0)
$(error module sync failed (exit $(_module_sync_rc)). Last lines of _output/update-modules-parse.log: $(shell tail -n 40 _output/update-modules-parse.log))
endif
endif

# Include the library makefile
include $(addprefix ./vendor/github.com/openshift/build-machinery-go/make/, \
	golang.mk \
	targets/openshift/yq.mk \
	targets/openshift/bindata.mk \
	targets/openshift/images.mk \
	targets/openshift/kustomize.mk \
)

DOCKER_CMD ?= docker
CONTAINER_BUILD_FLAGS ?= --file ./Dockerfile

GOCACHE ?= $(shell C=`go env GOCACHE`; [[ -d $$C ]] && echo $$C)

ifneq ($(GOCACHE),)
GOCACHE_VOL_ARG = --volume "${GOCACHE}:/go/.cache:z"
endif

# Namespace hive-operator will run:
HIVE_OPERATOR_NS ?= hive

# Namespace hive-controllers/hiveadmission/etc will run:
HIVE_NS ?= hive

# Log level that should be used when running hive from source, or with make deploy.
LOG_LEVEL ?= debug

# Image URL to use all building/pushing image targets
IMG ?= hive-controller:latest

GO ?=go
GO_PACKAGES :=./...
GO_BUILD_PACKAGES :=./cmd/...
GO_BUILD_BINDIR :=bin
# Exclude e2e tests from unit testing
GO_TEST_PACKAGES :=./pkg/... ./cmd/... ./contrib/...

GO_SUB_MODULES :=./apis

ifeq "$(GO_MOD_FLAGS)" "-mod=vendor"
	ifeq "$(GOFLAGS)" ""
		GOFLAGS_FOR_GENERATE ?= GOFLAGS=-mod=vendor
	else
		GOFLAGS_FOR_GENERATE ?= GOFLAGS=-mod=vendor,$(GOFLAGS)
	endif
endif

# Look up distro name (e.g. Fedora)
DISTRO ?= $(shell if which lsb_release &> /dev/null; then lsb_release -si; else echo "Unknown"; fi)

# Default fedora to not using sudo since it's not needed
ifeq ($(DISTRO),Fedora)
	SUDO_CMD =
else # Other distros like RHEL 7 and CentOS 7 currently need sudo.
	SUDO_CMD = sudo
endif

# build-machinery-go adds a versionFromGit to -ldflags that by default constructs the version
# string based on the most recent repository tag in this branch. That doesn't work for us, since
# we don't tag versions. Override using the same versioning we apply to OperatorHub builds:
# v{major}.{minor}.{commitcount}-{sha}
SOURCE_GIT_TAG := $(shell hack/version2.sh)

BINDATA_INPUTS :=./config/sharded_controllers/... ./config/hiveadmission/... ./config/controllers/... ./config/netpol/... ./config/rbac/... ./config/configmaps/...
$(call add-bindata,operator,$(BINDATA_INPUTS),,assets,pkg/operator/assets/bindata.go)

IMAGE_BUILD_EXTRA_FLAGS := --build-arg BASE_IMAGE=$(BASE_IMAGE) --build-arg EL8_BUILD_IMAGE=$(EL8_BUILD_IMAGE) --build-arg EL9_BUILD_IMAGE=$(EL9_BUILD_IMAGE)
$(call build-image,hive,$(IMG),./Dockerfile,.)

OTE_IMG ?= hive-tests:latest
$(call build-image,hive-ote,$(OTE_IMG),./Dockerfile.ote,.)

clean:
	rm -rf $(GO_BUILD_BINDIR)

# Module sync (tidy, modfix, vendor-if-needed). `make update` always runs
# this; `make vendor` remains as an alias for callers that only want modules.
.PHONY: update-modules vendor
update-modules vendor:
	bash hack/update-modules.sh

# Update the manifest directory of artifacts OLM will deploy.
.PHONY: manifests
manifests: crd

# controller-gen is built from the vendored sources into bin/, not installed
# into GOPATH. A stale binary on PATH was one way CRD formatting flipped
# between runs.
.PHONY: controller-gen-bin
controller-gen-bin: update-modules
	mkdir -p bin
	$(GO) build $(GO_MOD_FLAGS) -o bin/controller-gen ./vendor/sigs.k8s.io/controller-tools/cmd/controller-gen

# Generate CRD yaml from our api types. Canonicalization lives in the script
# so it runs against the files controller-gen just wrote.
.PHONY: crd
crd: update-vendor-after-codegen ensure-yq
	CONTROLLER_GEN=$(abspath bin/controller-gen) YQ=$(YQ) bash hack/update-crds.sh

.PHONY: test-unit-submodules
test-unit-submodules: $(addprefix test-unit-submodules-,$(GO_SUB_MODULES))
test-unit: test-unit-submodules

.PHONY: $(addprefix test-unit-submodules-,$(GO_SUB_MODULES))
$(addprefix test-unit-submodules-,$(GO_SUB_MODULES)):
	# hande unit test for submodule
	(cd $(subst test-unit-submodules-,,$@); $(GO) test $(GO_MOD_FLAGS) $(GO_TEST_FLAGS) ./...)

.PHONY: test-e2e
test-e2e:
	hack/e2e-test.sh

.PHONY: test-e2e-pool
test-e2e-pool:
	hack/e2e-pool-test.sh

.PHONY: test-e2e-postdeploy
test-e2e-postdeploy:
	go test $(GO_MOD_FLAGS) -v -timeout 0 -count=1 ./test/e2e/postdeploy/...

.PHONY: test-e2e-postinstall
test-e2e-postinstall:
	go test $(GO_MOD_FLAGS) -v -timeout 0 -count=1 ./test/e2e/postinstall/...

.PHONY: test-e2e-destroycluster
test-e2e-destroycluster:
	go test $(GO_MOD_FLAGS) -v -timeout 0 -count=1 ./test/e2e/destroycluster/...

.PHONY: test-e2e-uninstallhive
test-e2e-uninstallhive:
	go test $(GO_MOD_FLAGS) -v -timeout 0 -count=1 ./test/e2e/uninstallhive/...

# Run against the configured cluster in ~/.kube/config
run: build
	./bin/manager --log-level=${LOG_LEVEL}

# Run against the configured cluster in ~/.kube/config
run-operator: build
	./bin/operator --log-level=${LOG_LEVEL}

# Install CRDs into a cluster
install: crd
	oc apply -f config/crds

# Deploy controller in the configured Kubernetes cluster in ~/.kube/config
.PHONY: deploy
deploy: ensure-kustomize install
	# Deploy the operator manifests:
	oc create namespace ${HIVE_OPERATOR_NS} || true
	mkdir -p overlays/deploy
	cp overlays/template/kustomization.yaml overlays/deploy
	cd overlays/deploy && ../../$(KUSTOMIZE) edit set image registry.ci.openshift.org/openshift/hive-v4.0:hive=${IMG} && ../../$(KUSTOMIZE) edit set namespace ${HIVE_OPERATOR_NS}
	$(KUSTOMIZE) build overlays/deploy | sed 's/        - info/        - debug/' | oc apply -f -
	rm -rf overlays/deploy
	# Create a default basic HiveConfig so the operator will deploy Hive
	oc process --local=true -p HIVE_NS=${HIVE_NS} -p LOG_LEVEL=${LOG_LEVEL} -f config/templates/hiveconfig.yaml | oc apply -f -

# Deepcopy generation. gen_helpers deletes zz_generated files under
# apis/vendor; revendor apis before this target returns so a standalone
# `make update-codegen` leaves that tree usable. Root's copy of apis is
# refreshed later, after tool builds that read vendor/.
.PHONY: update-codegen
update-codegen: update-modules
	hack/update-codegen.sh
	(cd apis && go mod vendor)

.PHONY: update-vendor-after-codegen
update-vendor-after-codegen: update-codegen controller-gen-bin install-tools
	# update-codegen already restored apis/vendor. Refresh root's copy of
	# apis if codegen changed those files.
	bash hack/update-modules.sh --vendor-only

# Build the template file used for direct (OLM-less) deploy by app-sre.
# CRDs are an input; do this after `crd` even under `make -j`.
build-app-sre-template: crd ensure-kustomize ensure-yq
	# Sync CRDs into kustomize resources
	cd hack/app-sre && ../../$(KUSTOMIZE) edit add resource ../../config/crds/*.yaml
	# Generate temporary saas object file
	$(KUSTOMIZE) build --load-restrictor=LoadRestrictionsNone hack/app-sre --output hack/app-sre/saas-objects.yaml
	# Generate saas template
	YQ=$(YQ) ./hack/app-sre/generate-saas-template.sh hack/app-sre/saas-template-stub.yaml hack/app-sre/saas-objects.yaml hack/app-sre/saas-template.yaml
	# Remove temporary saas object file
	rm hack/app-sre/saas-objects.yaml


.PHONY: verify-govet-submodules
verify-govet-submodules: $(addprefix verify-govet-submodules-,$(GO_SUB_MODULES))
verify-govet: verify-govet-submodules

.PHONY: $(addprefix verify-govet-submodules-,$(GO_SUB_MODULES))
$(addprefix verify-govet-submodules-,$(GO_SUB_MODULES)):
	# hande govet for submodule
	(cd $(subst verify-govet-submodules-,,$@); $(GO) vet $(GO_MOD_FLAGS) ./...)


# Generate code. Mockgen has to run after the post-codegen vendor refresh so
# it does not read a vendor directory that target is rewriting.
.PHONY: generate
generate: install-tools update-vendor-after-codegen
	$(GOFLAGS_FOR_GENERATE) $(GO) generate ./pkg/... ./cmd/...

.PHONY: generate-submodules
generate-submodules: $(addprefix generate-submodules-,$(GO_SUB_MODULES))
generate: generate-submodules

.PHONY: $(addprefix generate-submodules-,$(GO_SUB_MODULES))
$(addprefix generate-submodules-,$(GO_SUB_MODULES)): update-vendor-after-codegen
	(cd $(subst generate-submodules-,,$@); $(GOFLAGS_FOR_GENERATE) $(GO) generate ./...)

# Build the image using docker
.PHONY: docker-build
docker-build:
	@echo "*** DEPRECATED: Use the image-hive target instead ***"
	$(DOCKER_CMD) build $(CONTAINER_BUILD_FLAGS) -t ${IMG} .

# Push the image using docker
.PHONY: docker-push
docker-push:
	$(DOCKER_CMD) push ${IMG}

# Build the dev image using builah
.PHONY: buildah-dev-build
buildah-dev-build:
	buildah bud --tag ${IMG} -f ./Dockerfile .

.PHONY: podman-dev-build
podman-dev-build:
	podman build --tag ${IMG} $(GOCACHE_VOL_ARG) -f ./Dockerfile .

podman-operatorhub-build:
	podman build --tag ${IMG} ${GOCACHE_VOL_ARG} \
		--build-arg=BASE_IMAGE=quay.io/centos/centos:stream9 \
		--build-arg=BUILD_IMAGE_CUSTOMIZATION=./hack/ubi-build-deps.sh \
		--build-arg=EL8_BUILD_IMAGE=registry.access.redhat.com/ubi8/ubi:8.10 \
		--build-arg=EL9_BUILD_IMAGE=registry.access.redhat.com/ubi9:9.5 \
		--build-arg=DNF=dnf \
		-f ./Dockerfile .

# Build and push the dev image with buildah
.PHONY: buildah-dev-push
buildah-dev-push: buildah-dev-build
	buildah push --tls-verify=false ${IMG}

# Push the image using buildah
.PHONY: buildah-push
buildah-push:
	$(SUDO_CMD) buildah pull ${IMG}
	$(SUDO_CMD) buildah push ${IMG}

# Run golangci-lint against code
# TODO replace verify (except verify-generated), vet, fmt targets with lint as it covers all of it
.PHONY: lint
lint: install-tools
	golangci-lint run -c ./golangci.yml ./pkg/... ./cmd/... ./contrib/...
# Remove the golangci-lint from the verify until a fix is in place for permisions for writing to the /.cache directory.
#verify: lint

# Target to build only hiveadmission
.PHONY: build-hiveadmission
build-hiveadmission:
	$(call build-package, ./cmd/hiveadmission)
build: build-hiveadmission

# Target to build only hiveutil. This is used so that on the dual build RHEL8/RHEL9, RHEL8 stage only needs to build hiveutil.
.PHONY: build-hiveutil
build-hiveutil:
	$(call build-package, ./contrib/cmd/hiveutil)

# Target to build only manager
.PHONY: build-manager
build-manager:
	$(call build-package, ./cmd/manager)
build: build-manager

# Target to build only manager
.PHONY: build-operator
build-operator:
	$(call build-package, ./cmd/operator)
build: build-operator

.PHONY: modcheck
modcheck:
	go run -mod=readonly ./hack/modcheck.go

.PHONY: modfix
modfix:
	go run -mod=readonly ./hack/modcheck.go --fix

.PHONY: install-tools
install-tools: update-modules
	go install $(GO_MOD_FLAGS) go.uber.org/mock/mockgen
	go install $(GO_MOD_FLAGS) golang.org/x/lint/golint
	go install $(GO_MOD_FLAGS) github.com/golangci/golangci-lint/v2/cmd/golangci-lint
	go install $(GO_MOD_FLAGS) sigs.k8s.io/controller-runtime/tools/setup-envtest
	go install $(GO_MOD_FLAGS) golang.org/x/perf/cmd/benchstat

.PHONY: coverage
coverage:
	hack/codecov.sh

.PHONY: setup-envtest
# Downloads envtest binaries and prints the required export KUBEBUILDER_ASSETS=... command.
# Run the printed export command (or add it to your shell rc) before running benchmarks.
setup-envtest:
	hack/setup-envtest.sh

.PHONY: benchmark
# Runs the benchmark suites. Manual tooling: not part of 'make test', and
# nothing schedules it (no CI job, no cron); see "Automation Status" in
# test/benchmark/README.md. Uses a local envtest instance by default; set
# BENCHMARK_KUBECONFIG=/path/to/kubeconfig to run against an existing cluster.
benchmark:
	hack/run-benchmarks.sh

# Included fragments attach `update-gofmt` and `update-generated` to `update`
# with no ordering of their own. Real prerequisites keep `make -j` from
# formatting or embedding manifests before the generators have run.
update-bindata-operator: crd
update-generated: crd
update-gofmt: generate update-generated build-app-sre-template

# gofmt may touch a file that is copied into vendor/.
update:
	bash hack/update-modules.sh --vendor-only

# verify is update, then "did update change the tree?", then vet and modcheck.
# The targets below are attached to `verify` by build-machinery (and, for
# verify-govet, by the submodule hook). They used to re-run generators or
# lint an empty file list, and they race the script. The checks that still
# matter run inside hack/verify.sh after update.
.PHONY: verify
verify:
	bash hack/verify.sh

verify-gofmt:
	@:
verify-govet:
	@:
verify-govet-submodules:
	@:
verify-govet-submodules-./apis:
	@:
verify-generated:
	@:
verify-bindata:
	@:
verify-bindata-operator:
	@:
