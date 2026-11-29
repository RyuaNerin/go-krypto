#!/usr/bin/env bash
set -Eeuo pipefail

script_dir="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
repo_dir="$(cd -- "$script_dir/.." && pwd)"
test_dir="$(mktemp -d)"
trap 'rm -rf -- "$test_dir"' EXIT
mkdir -p "$test_dir/mock"

# Exercise cross-compilation and execution routing without running Go or QEMU.
cat > "$test_dir/mock/go" <<'MOCK'
#!/usr/bin/env bash
set -euo pipefail
if [[ "$1" == env ]]; then
  case "$2" in
    GOVERSION) echo go1.27.0 ;;
    GOHOSTOS) echo linux ;;
    GOHOSTARCH) echo arm64 ;;
    GOPATH) echo "$KRYPTO_TEST_CASE_DIR/gopath" ;;
    *) echo "unexpected go env $2" >&2; exit 91 ;;
  esac
  exit 0
fi
command="$1"
shift
tags=default
count=
timeout=
executor=
packages=0
while (( $# )); do
  case "$1" in
    -v|-json) ;;
    -tags=*|--tags=*) tags="${1#*=}" ;;
    -tags|--tags) tags="$2"; shift ;;
    -count=*) count="${1#*=}" ;;
    -count) count="$2"; shift ;;
    -timeout=*) timeout="${1#*=}" ;;
    -timeout) timeout="$2"; shift ;;
    -exec=*) executor="${1#*=}" ;;
    -exec) executor="$2"; shift ;;
    ./...) packages=1 ;;
    *) echo "unexpected go argument: $1" >&2; exit 92 ;;
  esac
  shift
done
[[ "$command" == build || "$command" == test ]] && (( packages )) || exit 93
printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' \
  "$command" "${GOOS:-}" "${GOARCH:-}" "${GOARM:-}" "${CGO_ENABLED:-}" \
  "${GOCACHE:-}" "${GOMODCACHE:-}" "$tags" "$count" "$timeout" "$executor" "$PWD" \
  >> "$KRYPTO_TEST_CASE_DIR/go.log"
if [[ "$command" == build ]]; then
  exit "$KRYPTO_TEST_BUILD_STATUS"
fi
[[ "$count" == 1 && "$timeout" == 30m && -n "$executor" ]] || exit 94
read -r -a execution <<< "$executor"
"${execution[@]}" "$KRYPTO_TEST_CASE_DIR/package.test" -test.timeout=30m
printf '%s\n' '{"Action":"pass","Package":"krypto/mock"}'
MOCK

cat > "$test_dir/mock/qemu-arm" <<'MOCK'
#!/usr/bin/env bash
set -euo pipefail
printf '%s\n' "$*" >> "$KRYPTO_TEST_CASE_DIR/qemu.log"
[[ "$1" == -cpu && "$2" == "$KRYPTO_TEST_CPU" ]] || exit 95
exit "$KRYPTO_TEST_TEST_STATUS"
MOCK

cat > "$test_dir/mock/gotestfmt" <<'MOCK'
#!/usr/bin/env bash
cat
exit "$KRYPTO_TEST_FORMATTER_STATUS"
MOCK

cat > "$test_dir/mock/timeout" <<'MOCK'
#!/usr/bin/env bash
printf '%s\n' "$1" >> "$KRYPTO_TEST_CASE_DIR/timeout.log"
if [[ "$KRYPTO_TEST_TIMEOUT_STATUS" != 0 ]]; then
  exit "$KRYPTO_TEST_TIMEOUT_STATUS"
fi
shift
exec "$@"
MOCK

cat > "$test_dir/mock/docker" <<'MOCK'
#!/usr/bin/env bash
echo 'Docker must not be used for cross-compilation or test execution' >&2
exit 96
MOCK
chmod +x "$test_dir/mock/"*

fail_case() {
  cat "$case_dir/output.log" >&2
  echo "$1" >&2
  exit 1
}

for arm in 6 7; do
  platform="linux/arm/v$arm"
  cpu=arm1176
  [[ "$arm" == 7 ]] && cpu=cortex-a7
  for test_case in default override build-failure test-failure timeout formatter-failure; do
    case_dir="$test_dir/arm$arm-$test_case"
    mkdir -p "$case_dir"
    expected_status=0
    build_status=0
    test_status=0
    timeout_status=0
    formatter_status=0
    expected_timeout=30m
    case "$test_case" in
      override) expected_timeout=1h ;;
      build-failure) expected_status=42; build_status=42 ;;
      test-failure) expected_status=43; test_status=43 ;;
      timeout) expected_status=124; timeout_status=124 ;;
      formatter-failure) expected_status=44; formatter_status=44 ;;
    esac
    status=0
    (
      cd "$case_dir"
      export PATH="$test_dir/mock:$PATH"
      export QEMU_RESULTS_DIR="$case_dir"
      export GOCACHE="$test_dir/shared-build-cache"
      export GOMODCACHE="$test_dir/shared-module-cache"
      export KRYPTO_TEST_CASE_DIR="$case_dir" KRYPTO_TEST_CPU="$cpu"
      export KRYPTO_TEST_BUILD_STATUS="$build_status" KRYPTO_TEST_TEST_STATUS="$test_status"
      export KRYPTO_TEST_TIMEOUT_STATUS="$timeout_status" KRYPTO_TEST_FORMATTER_STATUS="$formatter_status"
      unset QEMU_TIMEOUT
      [[ "$test_case" != override ]] || export QEMU_TIMEOUT=1h
      bash "$script_dir/docker-qemu.sh" "$platform"
    ) > "$case_dir/output.log" 2>&1 || status=$?
    (( status == expected_status )) || fail_case "expected exit $expected_status, got $status"

    expected_runs=1
    (( expected_status != 0 )) || expected_runs=2
    [[ -s "$case_dir/qemu.csv" ]] || fail_case 'execution status was not recorded'
    [[ "$(wc -l < "$case_dir/qemu.csv")" -eq "$expected_runs" ]] || fail_case 'incorrect number of recorded variants'
    awk -F, -v platform="$platform" -v status="$expected_status" '
      NF < 8 || $4 != platform || $5 != "go1.27.0" || $7 != status { exit 1 }
      NR == 1 && $6 != "default" { exit 1 }
      NR == 2 && $6 != "noasm" { exit 1 }
    ' "$case_dir/qemu.csv" || fail_case 'CSV metadata or exit status is incorrect'
    [[ "$(wc -l < "$case_dir/timeout.log")" -eq "$expected_runs" ]] || fail_case 'incorrect number of timeout invocations'
    [[ "$(sort -u "$case_dir/timeout.log")" == "$expected_timeout" ]] || fail_case 'incorrect timeout or override'

    if [[ "$test_case" == timeout ]]; then
      [[ ! -e "$case_dir/go.log" && ! -e "$case_dir/qemu.log" ]] || fail_case 'commands ran after outer timeout'
      continue
    fi
    expected_commands=2
    [[ "$test_case" != build-failure ]] || expected_commands=1
    (( expected_status != 0 )) || expected_commands=4
    [[ "$(wc -l < "$case_dir/go.log")" -eq "$expected_commands" ]] || fail_case 'build failure or test failure did not stop subsequent commands'
    awk -F '\t' -v arm="$arm" -v cpu="$cpu" -v cwd="$repo_dir" \
      -v build_cache="$test_dir/shared-build-cache" -v module_cache="$test_dir/shared-module-cache" '
      $2 != "linux" || $3 != "arm" || $4 != arm || $5 != "0" { exit 1 }
      $6 != build_cache || $7 != module_cache || $12 != cwd { exit 1 }
      NR % 2 == 1 && $1 != "build" { exit 1 }
      NR % 2 == 0 && ($1 != "test" || $9 != "1" || $10 != "30m" || $11 != "qemu-arm -cpu " cpu) { exit 1 }
      NR <= 2 && $8 != "default" { exit 1 }
      NR > 2 && $8 != "noasm" { exit 1 }
    ' "$case_dir/go.log" || fail_case 'target environment, shared caches, build order, tags or QEMU command is incorrect'
    if [[ "$test_case" == build-failure ]]; then
      [[ ! -e "$case_dir/qemu.log" ]] || fail_case 'test binary ran after build failure'
    else
      [[ "$(wc -l < "$case_dir/qemu.log")" -eq "$expected_runs" ]] || fail_case 'test binary was not executed once per variant'
    fi
  done
done

echo 'QEMU cross-compilation, CPU selection, cache reuse and failure propagation tests passed'
