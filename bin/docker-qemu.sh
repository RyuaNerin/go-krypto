#!/usr/bin/env bash
set -Eeuo pipefail

usage() {
  echo "Usage: $0 <linux/arm/v6|linux/arm/v7>" >&2
}

need_cmd() {
  command -v "$1" >/dev/null 2>&1 || {
    echo "Error: command not found: $1" >&2
    exit 127
  }
}

sanitize() {
  echo "$1" | tr '/:' '_'
}

ensure_gotestfmt() {
  if ! command -v gotestfmt >/dev/null 2>&1; then
    local gobin
    gobin="$(go env GOBIN)"
    if [[ -z "$gobin" ]]; then
      gobin="$(go env GOPATH)/bin"
    fi
    export PATH="$gobin:$PATH"
    GOOS="$(go env GOHOSTOS)" GOARCH="$(go env GOHOSTARCH)" \
      go install github.com/gotesttools/gotestfmt/v2/cmd/gotestfmt@v2.5.0
  fi
}

if [[ $# -ne 1 ]]; then
  usage
  exit 2
fi

platform="$1"
case "$platform" in
  linux/arm/v6) target_goarm=6; qemu_cpu=arm1176 ;;
  linux/arm/v7) target_goarm=7; qemu_cpu=cortex-a7 ;;
  *) usage; exit 2 ;;
esac

need_cmd go
need_cmd timeout
need_cmd tee
if command -v qemu-arm >/dev/null 2>&1; then
  qemu_command=qemu-arm
else
  need_cmd qemu-arm-static
  qemu_command=qemu-arm-static
fi

# Install the formatter for the host before selecting the ARM32 target.
ensure_gotestfmt
script_dir="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
repo_dir="$(cd -- "$script_dir/.." && pwd)"
results_dir="${QEMU_RESULTS_DIR:-$script_dir}"
mkdir -p "$results_dir"
results_dir="$(cd -- "$results_dir" && pwd)"
cd "$repo_dir"

go_version="$(go env GOVERSION)"
platform_label="$(sanitize "$platform")"
QEMU_TIMEOUT="${QEMU_TIMEOUT:-30m}"
export GOOS=linux GOARCH=arm GOARM="$target_goarm" CGO_ENABLED=0
export QEMU_EXEC="$qemu_command -cpu $qemu_cpu"

# Share the host GOCACHE/GOMODCACHE across both variants.
printf 'Cross-compiling with %s for %s; executor: %s\n' "$go_version" "$platform" "$QEMU_EXEC"

run_test() {
  local variant="$1"
  shift
  local start_time start_time_human now raw_log out_log
  start_time="$(date +%s)"
  start_time_human="$(date +'%Y-%m-%d %H:%M:%S')"
  now="$(date +'%Y-%m-%d %H-%M-%S')"
  mkdir -p "$results_dir/log/$platform_label/$go_version" "$results_dir/out"
  raw_log="$results_dir/log/$platform_label/$go_version/$variant-$now.log"
  out_log="$results_dir/out/$platform_label-$go_version-$variant.log"

  local inner_script
  inner_script=$(cat <<'EOS'
set -euo pipefail
raw_log="$1"
shift
printf '%s\n' '===== GO BUILD =====' | tee -a "$raw_log"
go build -v "$@" ./... 2>&1 | tee -a "$raw_log"
printf '%s\n' '===== GO TEST =====' | tee -a "$raw_log"
go test "$@" -json -v -count=1 -timeout 30m -exec "$QEMU_EXEC" ./... 2>&1 | tee -a "$raw_log" | gotestfmt
EOS
  )

  local -a command=(timeout "$QEMU_TIMEOUT" bash -c "$inner_script" qemu-test "$raw_log" "$@")
  local -a pipeline_status
  local status
  set +e
  "${command[@]}" 2>&1 | tee "$out_log"
  pipeline_status=("${PIPESTATUS[@]}")
  set -e
  status="${pipeline_status[0]}"
  if (( status == 0 )); then
    status="${pipeline_status[1]}"
  fi

  local end_time end_time_human elapsed elapsed_human cmd_str
  end_time="$(date +%s)"
  end_time_human="$(date +'%Y-%m-%d %H:%M:%S')"
  elapsed=$((end_time - start_time))
  printf -v elapsed_human '%02d:%02d:%02d' "$((elapsed / 3600))" "$((elapsed / 60 % 60))" "$((elapsed % 60))"
  printf -v cmd_str '%q ' "${command[@]}"
  printf '%s,%s,%s,%s,%s,%s,%s,%s\n' \
    "$start_time_human" "$end_time_human" "$elapsed_human" "$platform" \
    "$go_version" "$variant" "$status" "$cmd_str" >> "$results_dir/qemu.csv"
  if (( status != 0 )); then
    printf 'Error: %s (%s) failed with status %s. Logs: %s, %s\n' \
      "$platform" "$variant" "$status" "$raw_log" "$out_log" >&2
  fi
  return "$status"
}

run_test default
run_test noasm -tags=noasm
