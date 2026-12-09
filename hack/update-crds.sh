#!/usr/bin/env bash
# Generate config/crds from the apis types, then canonicalize with yq.
#
# controller-gen prepends a YAML document separator. OLM rejects that, and
# yq's rewrite is what we commit. Doing the rewrite in a shell loop (after
# the files exist) avoids Make expanding a wildcard before generation, which
# skipped the canonicalizer for new files on the first run and applied it on
# the next.
#
# Requires CONTROLLER_GEN and YQ in the environment.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"

: "${CONTROLLER_GEN:?CONTROLLER_GEN is required}"
: "${YQ:?YQ is required}"

rm -rf ./config/crds
(
	cd apis
	"$CONTROLLER_GEN" crd:crdVersions=v1 \
		paths=./hive/v1 \
		paths=./hiveinternal/v1alpha1 \
		output:dir=../config/crds
)

shopt -s nullglob
crds=(./config/crds/*.yaml)
if [[ ${#crds[@]} -eq 0 ]]; then
	echo "controller-gen wrote no CRDs" >&2
	exit 1
fi

echo "Canonicalizing CRD YAML"
for f in "${crds[@]}"; do
	"$YQ" --no-doc -i "$f"
done

echo "Applying static CRD patches"
for p in ./config/crdspatch/*.yaml; do
	base="$(basename "$p")"
	target="./config/crds/${base}"
	if [[ ! -f "$target" ]]; then
		echo "patch ${p} has no generated CRD ${target}" >&2
		exit 1
	fi
	# --no-doc: the merge rewrite must not put the document separator back.
	"$YQ" --no-doc '. * load("'"$p"'")' -i "$target"
done

# Drop the PodSpec schema. It is an internal implementation detail and
# dominates the CRD size.
echo "Patching ClusterProvision CRD to remove PodSpec"
"$YQ" --no-doc eval 'del(.spec.versions[0].schema.openAPIV3Schema.properties.spec.properties.podSpec)' \
	-i config/crds/hive.openshift.io_clusterprovisions.yaml

# kubebuilder:validation:EmbeddedResource marks the array, not its elements.
echo "Patching SyncSet CRDs to flag resource elements as embedded"
for f in config/crds/hive.openshift.io_syncsets.yaml config/crds/hive.openshift.io_selectorsyncsets.yaml; do
	"$YQ" --no-doc eval \
		'.spec.versions[0].schema.openAPIV3Schema.properties.spec.properties.resources.items.x-kubernetes-embedded-resource = true' \
		-i "$f"
	"$YQ" --no-doc eval \
		'.spec.versions[0].schema.openAPIV3Schema.properties.spec.properties.resources.items.x-kubernetes-preserve-unknown-fields = true' \
		-i "$f"
done

echo "Checking CRD canonicalization is idempotent"
mkdir -p _output/crd-canon
for f in ./config/crds/*.yaml; do
	tmp="_output/crd-canon/$(basename "$f")"
	"$YQ" --no-doc "$f" >"$tmp"
	if ! cmp -s "$f" "$tmp"; then
		echo "yq rewrote ${f} a second time; CRD canonicalization is not idempotent" >&2
		diff -u "$f" "$tmp" | head -80 >&2 || true
		exit 1
	fi
done
rm -rf _output/crd-canon
