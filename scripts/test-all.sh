#!/bin/bash
# 一键并行执行架构守卫 + 全量独立单测套件（默认 4 并发）
# 用法：./scripts/test-all.sh  或  SNAPCUT_TEST_JOBS=6 ./scripts/test-all.sh
set -uo pipefail
cd "$(dirname "$0")/.."

JOBS="${SNAPCUT_TEST_JOBS:-4}"
START_TS=$(date +%s)

echo "▸ [1/2] 运行架构与兼容性守卫"
./scripts/check-architecture.sh || exit 1

# ▸ test-all.sh 自动发现 scripts/test-*.sh（含 test-capture-semantic-context.sh）
SUITES=()
for s in scripts/test-*.sh; do
    [ "$s" = "scripts/test-all.sh" ] && continue
    SUITES+=("$s")
done

TOTAL="${#SUITES[@]}"
echo "▸ [2/2] 并行运行 ${TOTAL} 套测试（concurrency=${JOBS}）"

TMP_DIR=$(mktemp -d /tmp/snapcut_test_all.XXXXXX)
trap 'rm -rf "$TMP_DIR"' EXIT

run_one() {
    local suite="$1"
    local name
    name=$(basename "$suite")
    local log="$TMP_DIR/${name}.log"
    local status_file="$TMP_DIR/${name}.status"
    local t0 t1 elapsed rc
    t0=$(date +%s)
    if bash "$suite" >"$log" 2>&1; then
        rc=0
    else
        rc=$?
    fi
    t1=$(date +%s)
    elapsed=$((t1 - t0))
    printf "%d %d %s\n" "$rc" "$elapsed" "$name" >"$status_file"
    if [ "$rc" -eq 0 ]; then
        printf "  ✓ %-42s (%2ds)\n" "$name" "$elapsed"
    else
        printf "  ✗ %-42s (%2ds) [exit %d]\n" "$name" "$elapsed" "$rc"
    fi
}

export TMP_DIR
export -f run_one

printf "%s\n" "${SUITES[@]}" | xargs -P "$JOBS" -I {} bash -c 'run_one "$@"' _ {}

PASSED=0
FAILED=0
FAILED_LOGS=()
for suite in "${SUITES[@]}"; do
    name=$(basename "$suite")
    read -r rc elapsed _ <"$TMP_DIR/${name}.status"
    if [ "$rc" -eq 0 ]; then
        PASSED=$((PASSED + 1))
    else
        FAILED=$((FAILED + 1))
        FAILED_LOGS+=("$TMP_DIR/${name}.log")
    fi
done

END_TS=$(date +%s)
WALL=$((END_TS - START_TS))
echo
echo "═══ 测试汇总：${PASSED}/${TOTAL} 通过，${FAILED} 失败（总耗时 ${WALL}s）═══"

if [ "$FAILED" -gt 0 ]; then
    for log in "${FAILED_LOGS[@]}"; do
        echo
        echo "──── 失败日志：$(basename "$log" .log) ────"
        tail -n 35 "$log"
    done
    exit 1
fi
