#!/usr/bin/env bash
# ci.yml の test ジョブの shell。run: の段を流して出力を残し、成功したら実行した試験の数を確かめる。
# 引数は、GitHub Actions が run: の中身を書き出したファイル。
set -euo pipefail

scripts_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
log="$(mktemp "${RUNNER_TEMP:-${TMPDIR:-/tmp}}/test-output.XXXXXX")"

# pipefail があるので、段が失敗すれば tee が成功してもここで同じ終了コードで終わる。
bash --noprofile --norc -eo pipefail "$1" 2>&1 | tee "$log"
# sbt の出力は改行で終わらないことがある。::error:: は行頭に出ないと注記にならない。
echo

python3 -I "$scripts_dir/check_test_count.py" "$log" "$scripts_dir/../test-count-baseline"
