#!/usr/bin/env bash
# Verify is `make update` plus a check that update did not change the tree,
# then the non-mutating linters (vet, modcheck).
#
# The Makefile snapshots `git status` before it repairs a stale vendor
# directory, which happens while Make is parsing. Compare against that
# snapshot so those repairs count as update output.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"

snap=_output/git-status-at-parse.txt
if [[ ! -f "$snap" ]]; then
	echo "missing ${snap}; run via \`make verify\`" >&2
	exit 2
fi

${MAKE:-make} update

after=_output/git-status-after-update.txt
git status --porcelain=v1 -uall >"$after"
if ! cmp -s "$snap" "$after"; then
	echo "make update changed the working tree:" >&2
	diff -u "$snap" "$after" >&2 || true
	echo >&2
	git diff --stat >&2 || true
	echo >&2
	echo "Review the diff and commit it, or fix the generator if the change is noise." >&2
	exit 1
fi

echo "Tree matches make update output"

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

echo "Verifying go vet"
go vet -mod=vendor ./...
(cd apis && go vet -mod=vendor ./...)

echo "Verifying root and apis go.mod agree"
go run -mod=vendor ./hack/modcheck.go
