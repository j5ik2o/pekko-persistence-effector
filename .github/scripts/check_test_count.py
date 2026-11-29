"""sbt の出力から実行した試験の数を数え、0 か基準の 90% 未満なら失敗にする（#240）。

使い方: check_test_count.py <sbt の出力を保存したファイル> <基準の数のファイル>
"""

import re
import sys

MINIMUM_PERCENT = 90

ANSI_ESCAPE = re.compile(r"\x1b\[[0-?]*[ -/]*[@-~]")
# ScalaTest の要約。プロジェクトごとに出る。この要約がある回、sbt は「Passed: Total N」を出さない。
SCALATEST_SUMMARY = re.compile(r"\[info\] Total number of tests run: (\d+)$")
# sbt の要約。試験が 0 件の回や、ScalaTest 以外のフレームワークがあるプロジェクトで出る。
# Total は無視した試験も含みうるので、実行した数は Failed、Errors、Passed の和にする。
SBT_SUMMARY = re.compile(
    r"\[(?:info|warn|error)\] (?:Passed|Failed|Error): Total \d+, Failed (\d+), Errors (\d+), Passed (\d+)"
)


def count_executed_tests(lines):
    scalatest = 0
    sbt = 0
    for raw in lines:
        line = ANSI_ESCAPE.sub("", raw).rstrip()
        if match := SCALATEST_SUMMARY.match(line):
            scalatest += int(match[1])
        elif match := SBT_SUMMARY.match(line):
            sbt += sum(map(int, match.groups()))
    # 同じ試験が両方の要約に出ることがあるので、足し合わせずに大きいほうを採る。
    return max(scalatest, sbt)


def read_baseline(path):
    with open(path, encoding="utf-8") as file:
        text = file.read().strip()
    if not re.fullmatch(r"[0-9]+", text) or int(text) == 0:
        raise ValueError(f"the baseline in {path} must be one positive integer, but it is {text!r}")
    return int(text)


def main(argv):
    if len(argv) != 3:
        print(f"::error::usage: {argv[0]} <sbt output file> <baseline file>")
        return 2
    log_path, baseline_path = argv[1:]
    try:
        baseline = read_baseline(baseline_path)
        with open(log_path, encoding="utf-8", errors="replace") as log:
            executed = count_executed_tests(log)
    except (OSError, ValueError) as error:
        print(f"::error title=test count::{error}")
        return 1

    minimum = (baseline * MINIMUM_PERCENT + 99) // 100
    print(f"test count: executed {executed} tests (baseline {baseline}, minimum {minimum})")
    if executed < minimum:
        print(
            f"::error title=test count::executed {executed} tests, fewer than the minimum {minimum}. "
            "Check that CI runs every suite. If this change removes tests on purpose, "
            "update .github/test-count-baseline in the same pull request."
        )
        return 1
    if executed > baseline:
        print(
            f"::warning title=test count::executed {executed} tests, more than the baseline {baseline}. "
            f"Update .github/test-count-baseline to {executed}."
        )
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
