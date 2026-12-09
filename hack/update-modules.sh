#!/usr/bin/env bash
# Sync the root and apis modules, then vendor either tree when it does not
# already match.
#
# Root go.mod is the source of truth for dependency versions that both
# modules require. `make update` runs this before generators so a go.mod
# edit is vendored before any `go` command that defaults to -mod=vendor.
#
#   hack/update-modules.sh              tidy both modules, modfix, vendor if needed
#   hack/update-modules.sh --vendor-only  skip tidy/modfix; vendor if needed
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"

mode=full
if [[ "${1:-}" == "--vendor-only" ]]; then
	mode=vendor
elif [[ -n "${1:-}" ]]; then
	echo "usage: $0 [--vendor-only]" >&2
	exit 2
fi

# Module commands must not inherit -mod=vendor: that mode rejects a go.mod
# that has not been vendored yet, which is the situation this script fixes.
sanitize_goflags() {
	local -a out=()
	local skip=0 f
	# shellcheck disable=SC2086
	for f in ${GOFLAGS-}; do
		if [[ "$skip" -eq 1 ]]; then
			skip=0
			continue
		fi
		case "$f" in
		-mod)
			skip=1
			;;
		-mod=*) ;;
		*)
			out+=("$f")
			;;
		esac
	done
	if [[ ${#out[@]} -eq 0 ]]; then
		printf ''
	else
		printf '%s' "${out[*]}"
	fi
}
GOFLAGS="$(sanitize_goflags)"
export GOFLAGS

mod_hash() {
	sha256sum go.mod go.sum apis/go.mod apis/go.sum | sha256sum | awk '{print $1}'
}

# Same make process already converged these files. A later recipe in that
# process (the usual `update-modules` target after the parse-time repair)
# should not tidy again. The Makefile exports HIVE_MAKE_PID; a new `make`
# has a different one. A direct invocation leaves it unset: the shell's
# PPID would be the same on the next run, and this stamp records only
# go.mod hashes, so a new import would be skipped.
already_tidied_this_make() {
	local stamp=_output/modules-tidied
	local stamp_pid stamp_hash
	[[ -n "${HIVE_MAKE_PID:-}" ]] || return 1
	[[ -f "$stamp" ]] || return 1
	read -r stamp_pid stamp_hash <"$stamp" || return 1
	[[ "$stamp_pid" == "$HIVE_MAKE_PID" && "$stamp_hash" == "$(mod_hash)" ]]
}

mark_tidied() {
	[[ -n "${HIVE_MAKE_PID:-}" ]] || return 0
	mkdir -p _output
	echo "${HIVE_MAKE_PID} $(mod_hash)" >_output/modules-tidied
}

tidy_fixpoint() {
	local pass before after
	for pass in 1 2 3 4 5; do
		before="$(mod_hash)"
		echo "update-modules: tidy/modfix pass ${pass}"
		go mod tidy
		# readonly: do not let `go run` append requirements while vendor/ is stale.
		# --allow-downgrade: root go.mod wins for shared requirements.
		go run -mod=readonly ./hack/modcheck.go --fix --allow-downgrade
		(cd apis && go mod tidy)
		go mod tidy
		after="$(mod_hash)"
		if [[ "$before" == "$after" ]]; then
			echo "update-modules: module files are stable"
			mark_tidied
			return 0
		fi
	done
	echo "update-modules: go.mod/go.sum did not converge after 5 passes" >&2
	exit 1
}

vendor_matches() {
	local dir="$1"
	(cd "$dir" && go list -mod=vendor -m >/dev/null 2>&1)
}

# Root vendor contains a copy of the apis packages it imports. go.mod can
# match modules.txt while that copy is missing newly generated files.
# Test-only files and unimported packages are not vendored; only compare
# packages that already have files in the vendor tree. Packages not yet
# copied at all are root_apis_imports_unvendored's job.
apis_copy_stale() {
	local dst="vendor/github.com/openshift/hive/apis"
	local f rel dir base src any
	[[ -d "$dst" ]] || return 0
	while IFS= read -r -d '' f; do
		rel="${f#"${dst}/"}"
		if [[ ! -f "apis/${rel}" ]] || ! cmp -s "$f" "apis/${rel}"; then
			return 0
		fi
	done < <(find "$dst" -type f -print0)

	while IFS= read -r -d '' dir; do
		any=0
		for f in "$dir"/*.go; do
			[[ -e "$f" ]] || continue
			any=1
			break
		done
		[[ "$any" -eq 1 ]] || continue
		rel="${dir#"${dst}"}"
		src="apis${rel}"
		for f in "$src"/*.go; do
			[[ -e "$f" ]] || continue
			base="$(basename "$f")"
			[[ "$base" == *_test.go ]] && continue
			if [[ ! -f "${dir}/${base}" ]]; then
				return 0
			fi
		done
	done < <(find "$dst" -type d -print0)
	return 1
}

# go list -mod=vendor -m only checks that go.mod and modules.txt name the
# same modules. A new package in the replaced apis module adds no
# requirement, and apis_copy_stale never visits a directory vendor/ does
# not already have. List the apis packages this module builds or tests
# (the replace makes them visible without vendor/) and require each one
# in vendor/modules.txt with its sources copied.
root_apis_imports_unvendored() {
	local list pkg f base any
	if ! list=$(go list -mod=readonly -test -deps -f '{{if .Module}}{{if eq .Module.Path "github.com/openshift/hive/apis"}}{{.ImportPath}}{{end}}{{end}}' ./...); then
		echo "update-modules: cannot list imported apis packages; revendoring root" >&2
		return 0
	fi
	while IFS= read -r pkg; do
		[[ -n "$pkg" ]] || continue
		if ! grep -qxF "$pkg" vendor/modules.txt; then
			return 0
		fi
		any=0
		for f in "vendor/${pkg}"/*.go; do
			[[ -e "$f" ]] || continue
			base="$(basename "$f")"
			[[ "$base" == *_test.go ]] && continue
			any=1
			break
		done
		[[ "$any" -eq 1 ]] || return 0
	done <<<"$list"
	return 1
}

ensure_vendor() {
	local vendored_root=0
	if vendor_matches apis; then
		echo "update-modules: apis vendor matches go.mod"
	else
		echo "update-modules: vendoring apis"
		(cd apis && go mod vendor)
	fi
	if vendor_matches .; then
		echo "update-modules: root vendor matches go.mod"
	else
		echo "update-modules: vendoring root"
		go mod vendor
		vendored_root=1
	fi
	if [[ "$vendored_root" -eq 0 ]] && apis_copy_stale; then
		echo "update-modules: root vendor copy of apis is stale; revendoring root"
		go mod vendor
		vendored_root=1
	fi
	if [[ "$vendored_root" -eq 0 ]] && root_apis_imports_unvendored; then
		echo "update-modules: root vendor is missing imported apis packages; revendoring root"
		go mod vendor
	fi
}

if [[ "$mode" == "full" ]]; then
	if already_tidied_this_make; then
		echo "update-modules: module files already tidied in this make"
	else
		tidy_fixpoint
	fi
fi
ensure_vendor
