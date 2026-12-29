#!/usr/bin/env bash
# Regression test for `make add_sha256` (scripts/add_sha256.sh), see issue #197.
# Serves dummy zips from a local HTTP server, so no Nexus access or credentials are needed.
# Runs in a scratch copy of the Makefile/scripts, the real podspecs are not touched.
set -euo pipefail

REPO="$(cd "$(dirname "$0")/.." && pwd)"
PODS="SAPCommon SAPFoundation SAPFiori SAPFioriFlows SAPML SAPOData SAPOfflineOData"
VERSION="1.2.3"
# Real podspec used as a template; it already contains a :sha256 (like a copied-over previous version).
TEMPLATE_VERSION="9.2.10"

work="$(mktemp -d)"
server_pid=""
cleanup() {
  if [ -n "$server_pid" ]; then
    kill "$server_pid" 2>/dev/null || true
    wait "$server_pid" 2>/dev/null || true
  fi
  rm -rf "$work"
}
trap cleanup EXIT

fail() { echo "FAIL: $*" >&2; exit 1; }
pass() { echo "ok - $*"; }

sha_of() { shasum -a 256 "$1" | awk '{print $1}'; }
source_line() { grep 'spec\.source' "$work/repo/$1/$VERSION/$1.podspec"; }
count_sha() { source_line "$1" | grep -o ':sha256' | wc -l | tr -d ' '; }
all_specs_digest() { for p in $PODS; do cat "$work/repo/$p/$VERSION/$p.podspec"; done | shasum -a 256; }
run_add_sha256() { (cd "$work/repo" && make add_sha256 VERSION="$VERSION" ROOT_URL="http://127.0.0.1:$port"); }

# --- setup -------------------------------------------------------------------
mkdir -p "$work/repo" "$work/srv"
cp -r "$REPO/Makefile" "$REPO/scripts" "$work/repo/"
for pod in $PODS; do
  mkdir -p "$work/repo/$pod/$VERSION" "$work/srv/$pod/$VERSION"
  cp "$REPO/$pod/$TEMPLATE_VERSION/$pod.podspec" "$work/repo/$pod/$VERSION/"
  echo "dummy content of $pod" > "$work/srv/$pod/$VERSION/$pod-$VERSION-Release.xcframework.zip"
done

port="$(python3 -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1",0)); print(s.getsockname()[1]); s.close()')"
(cd "$work/srv" && exec python3 -m http.server "$port" --bind 127.0.0.1 >/dev/null 2>&1) &
server_pid=$!
for _ in $(seq 1 50); do
  curl -s -o /dev/null "http://127.0.0.1:$port/" && break
  sleep 0.2
done
curl -s -o /dev/null "http://127.0.0.1:$port/" || fail "local test server did not start"

# --- 1. first run replaces the old digest with the correct one -----------------
run_add_sha256 >/dev/null
for pod in $PODS; do
  expected="$(sha_of "$work/srv/$pod/$VERSION/$pod-$VERSION-Release.xcframework.zip")"
  [ "$(count_sha "$pod")" = "1" ] || fail "$pod: expected exactly one :sha256, got $(count_sha "$pod"): $(source_line "$pod")"
  source_line "$pod" | grep -q ":sha256 => '$expected' }" || fail "$pod: wrong or empty digest: $(source_line "$pod")"
done
pass "1: first run writes exactly one correct, non-empty :sha256 per podspec"

# --- 2. idempotent -------------------------------------------------------------
before="$(all_specs_digest)"
run_add_sha256 >/dev/null
[ "$before" = "$(all_specs_digest)" ] || fail "second run changed the podspecs"
for pod in $PODS; do [ "$(count_sha "$pod")" = "1" ] || fail "$pod: duplicate :sha256 after re-run"; done
pass "2: re-running leaves podspecs unchanged (idempotent)"

# --- 3. podspec without any :sha256 -------------------------------------------
spec="$work/repo/SAPML/$VERSION/SAPML.podspec"
sed -E "s/, :sha256 => '[^']*'//" "$spec" > "$spec.tmp" && mv "$spec.tmp" "$spec"
[ "$(count_sha SAPML)" = "0" ] || fail "test setup: could not strip :sha256"
run_add_sha256 >/dev/null
[ "$(count_sha SAPML)" = "1" ] || fail "SAPML: :sha256 was not added"
pass "3: adds :sha256 to a podspec that has none"

# --- 4. changed artifact -> digest replaced, not appended ----------------------
echo "changed content" > "$work/srv/SAPCommon/$VERSION/SAPCommon-$VERSION-Release.xcframework.zip"
run_add_sha256 >/dev/null
expected="$(sha_of "$work/srv/SAPCommon/$VERSION/SAPCommon-$VERSION-Release.xcframework.zip")"
[ "$(count_sha SAPCommon)" = "1" ] || fail "SAPCommon: duplicate :sha256 after artifact change"
source_line SAPCommon | grep -q ":sha256 => '$expected' }" || fail "SAPCommon: digest not refreshed"
pass "4: a changed artifact replaces the old digest"

# --- 5. failed download -> nothing modified ------------------------------------
echo "changed again" > "$work/srv/SAPFiori/$VERSION/SAPFiori-$VERSION-Release.xcframework.zip"  # would change a digest
rm "$work/srv/SAPOfflineOData/$VERSION/SAPOfflineOData-$VERSION-Release.xcframework.zip"          # -> 404
before="$(all_specs_digest)"
if run_add_sha256 >/dev/null 2>&1; then fail "run succeeded although a download returned 404"; fi
[ "$before" = "$(all_specs_digest)" ] || fail "podspecs were modified although a download failed"
pass "5: a failed download aborts without modifying any podspec"

# --- 6. missing arguments ------------------------------------------------------
set +e
"$REPO/scripts/add_sha256.sh" >/dev/null 2>&1
rc=$?
set -e
[ "$rc" = "2" ] || fail "expected exit code 2 without arguments, got $rc"
pass "6: missing arguments exit with usage error (2)"

echo "All tests passed."
