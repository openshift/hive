#!/bin/bash -e

HIVE_ROOT=$(dirname ${BASH_SOURCE})/..
pushd $HIVE_ROOT
HIVE_ROOT=$(pwd)
popd

CODEGEN_PKG=${CODEGEN_PKG:-$(cd ${HIVE_ROOT}; ls -d -1 ./vendor/k8s.io/code-generator 2>/dev/null || echo ../../../k8s.io/code-generator)}

###
# NOTE: Keep Makefile's `verify-codegen` in sync with the paths in these commands (the second and third arg)
###

source "${CODEGEN_PKG}/kube_codegen.sh"

pushd "${HIVE_ROOT}/apis"
kube::codegen::gen_helpers \
  --boilerplate "${HIVE_ROOT}/hack/boilerplate.go.txt" \
  "${HIVE_ROOT}/apis"
popd
# gen_helpers runs `go` inside apis and deletes zz_generated files under
# apis/vendor. The update-codegen target revendors apis afterwards. Do not
# `git restore` apis/vendor: that throws away a vendor directory update-modules
# just wrote and puts back whatever was last committed.
