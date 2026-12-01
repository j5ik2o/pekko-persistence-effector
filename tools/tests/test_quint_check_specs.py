"""Regression tests for pekko-persistence-effector Quint CI integration.

Design: docs/design/effector-quint-ci.md

Uses only the Python standard library (with optional PyYAML if available) and a
fake `quint` executable so tests run deterministically without downloading the
Rust evaluator.
"""

from __future__ import annotations

import json
import os
import re
import shutil
import stat
import subprocess
import tempfile
import unittest
from pathlib import Path

try:
    import yaml  # type: ignore
except ImportError:
    yaml = None

REPO_ROOT = Path(__file__).resolve().parents[2]
SCRIPT_PATH = REPO_ROOT / "tools" / "quint-check-specs.sh"
WORKFLOW_PATH = REPO_ROOT / ".github" / "workflows" / "ci.yml"
PACKAGE_JSON_PATH = REPO_ROOT / "package.json"
PACKAGE_LOCK_PATH = REPO_ROOT / "package-lock.json"
GITIGNORE_PATH = REPO_ROOT / ".gitignore"
EXPECTED_QUINT_VERSION = "0.32.0"
REQUIRED_TRIGGER_PATHS = (
    "specs/**",
    "tools/**",
    "package.json",
    "package-lock.json",
)


def _find_bash() -> str:
    """Return a bash 4.4+ executable."""
    candidates = []
    which_bash = shutil.which("bash")
    if which_bash:
        candidates.append(which_bash)
    candidates.extend(["/opt/homebrew/bin/bash", "/usr/local/bin/bash", "/bin/bash"])
    for cand in candidates:
        if not cand or not os.access(cand, os.X_OK):
            continue
        proc = subprocess.run(
            [cand, "-c", 'printf "%s.%s" "${BASH_VERSINFO[0]}" "${BASH_VERSINFO[1]}"'],
            capture_output=True,
            text=True,
            check=False,
        )
        if proc.returncode == 0 and "." in proc.stdout:
            major, minor = (int(x) for x in proc.stdout.strip().split(".", 1))
            if (major, minor) >= (4, 4):
                return cand
    return "bash"


def _write_executable(path: Path, content: str) -> None:
    path.write_text(content, encoding="utf-8")
    path.chmod(path.stat().st_mode | stat.S_IXUSR | stat.S_IXGRP | stat.S_IXOTH)


def _extract_event_paths_fallback(raw: str, event: str) -> list[str]:
    """Extract `on.<event>.paths` entries from ci.yml without PyYAML."""
    lines = raw.splitlines()
    in_on = False
    in_event = False
    in_paths = False
    paths: list[str] = []
    for line in lines:
        if not in_on:
            if re.match(r"^on:\s*$", line):
                in_on = True
            continue
        if re.match(r"^\S", line):
            break
        if not in_event:
            if re.match(rf"^  {re.escape(event)}:\s*$", line):
                in_event = True
            continue
        if re.match(r"^  \S", line):
            break
        if not in_paths:
            if re.match(r"^    paths:\s*$", line):
                in_paths = True
            continue
        if re.match(r"^    \S", line):
            break
        m = re.match(r"^\s+-\s+['\"]?([^'\"#]+?)['\"]?\s*(?:#.*)?$", line)
        if m:
            paths.append(m.group(1).strip())
    return paths


def _make_fake_quint(
    path: Path,
    *,
    version: str = EXPECTED_QUINT_VERSION,
    parse_modules: list[dict] | None = None,
    test_passing_overrides: dict[str, int] | None = None,
    run_behavior: str = "default",
    require_force_color_zero: bool = False,
) -> None:
    """Create a fake quint CLI that mimics quint 0.32.0 output."""
    if parse_modules is None:
        parse_modules = [
            # Imported non-test modules (0 runs) that must NOT trigger false failures.
            {"name": "effectorCoreTypes", "declarations": []},
            {"name": "effectorCore", "declarations": []},
            {"name": "effectorCoreProd", "declarations": []},
            # Actual test modules declared in *_test.qnt.
            {
                "name": "effectorCoreProdTest",
                "declarations": [
                    {"qualifier": "run", "name": "recoveryStashFifoAndPersistTest"},
                    {"qualifier": "run", "name": "snapshotAndRetentionPipelineTest"},
                ],
            },
            {
                "name": "effectorNoIdleWatchTest",
                "declarations": [
                    {"qualifier": "run", "name": "noIdleWatchWedgesOnIdleCrashTest"},
                ],
            },
        ]
    overrides_json = json.dumps(test_passing_overrides or {})
    ir_json = json.dumps({"modules": parse_modules})
    script = f"""#!/usr/bin/env python3
import json
import os
import sys

if {require_force_color_zero!r} and os.environ.get("FORCE_COLOR") != "0":
    sys.stderr.write(f"expected FORCE_COLOR=0, got {{os.environ.get('FORCE_COLOR')!r}}\\n")
    sys.exit(2)

args = sys.argv[1:]
if not args:
    sys.exit(2)

if args[0] == "--version":
    print({version!r})
    sys.exit(0)

cmd = args[0]
if cmd == "typecheck":
    sys.exit(0)

if cmd == "parse":
    out_path = None
    for i, a in enumerate(args):
        if a.startswith("--out="):
            out_path = a.split("=", 1)[1]
        elif a == "--out" and i + 1 < len(args):
            out_path = args[i + 1]
    if not out_path:
        sys.stderr.write("missing --out\\n")
        sys.exit(2)
    with open(out_path, "w", encoding="utf-8") as f:
        f.write({ir_json!r})
    sys.exit(0)

if cmd == "test":
    main_mod = None
    for i, a in enumerate(args):
        if a == "--main" and i + 1 < len(args):
            main_mod = args[i + 1]
        elif a.startswith("--main="):
            main_mod = a.split("=", 1)[1]
    ir = json.loads({ir_json!r})
    overrides = json.loads({overrides_json!r})
    runs = []
    for m in ir["modules"]:
        if m["name"] == main_mod:
            runs = [d["name"] for d in m["declarations"] if d.get("qualifier") == "run"]
    passing = overrides.get(main_mod, len(runs))
    print(f"  {{passing}} passing (10ms)")
    sys.exit(0)

if cmd == "run":
    main_mod = None
    witnesses = []
    in_witnesses = False
    for i, a in enumerate(args):
        if in_witnesses:
            if a.startswith("--"):
                in_witnesses = False
            else:
                witnesses.append(a)
                continue
        if a == "--main" and i + 1 < len(args):
            main_mod = args[i + 1]
        elif a.startswith("--main="):
            main_mod = a.split("=", 1)[1]
        elif a == "--witnesses":
            in_witnesses = True
        elif a.startswith("--witnesses="):
            witnesses.append(a.split("=", 1)[1])

    behavior = {run_behavior!r}
    is_mutant = main_mod in (
        "effectorNoIdleWatch",
        "effectorIgnorePersistFailure",
        "effectorNoStashDuringPersist",
        "effectorBadRecovery",
        "effectorLifoStash",
        "effectorOverDeleteSnapshots",
    )

    if behavior == "mutant_no_violation" and is_mutant:
        print("[ok] No violation found (10ms at 1000 traces/second).")
        print("Trace length statistics: max=12, min=8, average=10.00")
        sys.exit(0)

    if behavior == "mutant_no_state_1" and is_mutant:
        print("[State 0]")
        print("[violation] Found an issue (5ms at 200 traces/second).")
        print("error: Invariant violated")
        sys.exit(1)

    if is_mutant:
        print("[State 0]")
        print("[State 1]")
        print("[violation] Found an issue (12ms at 83 traces/second).")
        print("Use --seed=0x7 --backend=rust to reproduce.")
        print("error: Invariant violated")
        sys.exit(1)

    if behavior == "pass_violation":
        print("[State 0]")
        print("[State 1]")
        print("[violation] Found an issue (12ms at 83 traces/second).")
        print("error: Invariant violated")
        sys.exit(1)

    if behavior == "pass_max_1":
        print("[ok] No violation found (10ms at 1000 traces/second).")
        print("Trace length statistics: max=1, min=1, average=1.00")
        for w in witnesses:
            print(f"{{w}} was witnessed in 100 trace(s) out of 100 explored (100.00%)")
        sys.exit(0)

    if behavior == "zero_witness":
        print("[ok] No violation found (10ms at 1000 traces/second).")
        print("Trace length statistics: max=20, min=9, average=15.00")
        for w in witnesses:
            print(f"{{w}} was witnessed in 0 trace(s) out of 100 explored (0.00%)")
        sys.exit(0)

    print("[ok] No violation found (100ms at 10000 traces/second).")
    print("Trace length statistics: max=28, min=9, average=15.68")
    for w in witnesses:
        print(f"{{w}} was witnessed in 100 trace(s) out of 100 explored (100.00%)")
    print("Use --seed=0x7 --backend=rust to reproduce.")
    sys.exit(0)

sys.stderr.write(f"unexpected command: {{cmd}}\\n")
sys.exit(2)
"""
    _write_executable(path, script)


class TestQuintWorkflowAndPackageConfig(unittest.TestCase):
    """Checks repository-level wiring for Quint CI without modifying branch protection."""

    def test_quint_check_script_exists_and_is_executable(self) -> None:
        self.assertTrue(
            SCRIPT_PATH.is_file(),
            f"Expected Quint check script at {SCRIPT_PATH}",
        )
        self.assertTrue(
            os.access(SCRIPT_PATH, os.X_OK),
            f"Expected {SCRIPT_PATH} to be executable",
        )

    def test_package_json_and_lockfile_pin_quint_version(self) -> None:
        self.assertTrue(
            PACKAGE_JSON_PATH.is_file(),
            f"Expected package.json at {PACKAGE_JSON_PATH}",
        )
        pkg = json.loads(PACKAGE_JSON_PATH.read_text(encoding="utf-8"))
        self.assertTrue(pkg.get("private"), "package.json must set private: true")
        dev_deps = pkg.get("devDependencies", {})
        self.assertEqual(
            dev_deps.get("@informalsystems/quint"),
            EXPECTED_QUINT_VERSION,
            f"package.json must pin @informalsystems/quint to {EXPECTED_QUINT_VERSION}",
        )

        self.assertTrue(
            PACKAGE_LOCK_PATH.is_file(),
            f"Expected package-lock.json at {PACKAGE_LOCK_PATH}",
        )
        lock = json.loads(PACKAGE_LOCK_PATH.read_text(encoding="utf-8"))
        pinned = (
            lock.get("packages", {})
            .get("node_modules/@informalsystems/quint", {})
            .get("version")
        )
        self.assertEqual(
            pinned,
            EXPECTED_QUINT_VERSION,
            f"package-lock.json must pin @informalsystems/quint to {EXPECTED_QUINT_VERSION}",
        )

    def test_gitignore_ignores_node_modules(self) -> None:
        lines = [
            line.strip()
            for line in GITIGNORE_PATH.read_text(encoding="utf-8").splitlines()
        ]
        self.assertTrue(
            any(line in ("node_modules/", "node_modules") for line in lines),
            ".gitignore must ignore node_modules/",
        )

    def test_ci_workflow_integrates_quint_under_existing_test_gate(self) -> None:
        raw = WORKFLOW_PATH.read_text(encoding="utf-8")
        if yaml is not None:
            doc = yaml.safe_load(raw)
            # PyYAML (YAML 1.1) parses unquoted `on:` as boolean True.
            on_section = doc.get("on", doc.get(True, {}))
            for event in ("push", "pull_request"):
                paths = on_section.get(event, {}).get("paths", [])
                for required_path in REQUIRED_TRIGGER_PATHS:
                    self.assertIn(
                        required_path,
                        paths,
                        f".github/workflows/ci.yml on.{event}.paths must include {required_path!r}",
                    )

            jobs = doc.get("jobs", {})
            self.assertIn("lint", jobs, "Existing jobs.lint must remain")
            self.assertIn("test", jobs, "Existing jobs.test must remain")
            self.assertIn("quint", jobs, ".github/workflows/ci.yml must define jobs.quint")

            quint_job = jobs["quint"]
            self.assertIn("timeout-minutes", quint_job)
            self.assertEqual(
                quint_job.get("permissions", {}).get("contents"),
                "read",
                "jobs.quint must explicitly declare permissions.contents: read",
            )
            steps_text = json.dumps(quint_job.get("steps", []))
            self.assertIn(
                "tools/quint-check-specs.sh",
                steps_text,
                "jobs.quint must invoke tools/quint-check-specs.sh",
            )
            self.assertIn(
                "test_quint_",
                steps_text,
                "jobs.quint must run tools/tests/test_quint_*.py",
            )
            self.assertIn(
                "QUINT_EVALUATOR_VERSION",
                steps_text,
                "jobs.quint must inspect QUINT_EVALUATOR_VERSION and fail on unknown versions",
            )
            self.assertIn(
                "::error::",
                steps_text,
                "jobs.quint must emit ::error:: when evaluator version or platform is unsupported",
            )

            test_job = jobs["test"]
            needs = test_job.get("needs", [])
            if isinstance(needs, str):
                needs = [needs]
            self.assertEqual(
                set(needs),
                {"lint", "quint"},
                "jobs.test.needs must aggregate lint and quint without adding a new required check name",
            )
            test_if = str(test_job.get("if", ""))
            self.assertIn(
                "!cancelled()",
                test_if,
                "jobs.test must set if: ${{ !cancelled() }} so upstream failure fails test instead of skipping it",
            )
            test_steps = test_job.get("steps", [])
            self.assertGreater(len(test_steps), 0, "jobs.test must have steps")
            first_step = test_steps[0]
            self.assertEqual(
                first_step.get("shell"),
                "bash",
                "jobs.test leading upstream-result gate step must set shell: bash to bypass #240 test-count shell",
            )
            first_step_text = json.dumps(first_step)
            self.assertIn(
                "needs.lint.result",
                first_step_text,
                "jobs.test leading gate step must check needs.lint.result",
            )
            self.assertIn(
                "needs.quint.result",
                first_step_text,
                "jobs.test leading gate step must check needs.quint.result",
            )
            self.assertIn(
                "run-and-check-test-count.sh",
                json.dumps(test_job.get("defaults", {})),
                "Existing jobs.test defaults.run.shell test-count guard must remain intact",
            )
        else:
            for event in ("push", "pull_request"):
                paths = _extract_event_paths_fallback(raw, event)
                for required_path in REQUIRED_TRIGGER_PATHS:
                    self.assertIn(
                        required_path,
                        paths,
                        f".github/workflows/ci.yml on.{event}.paths must include {required_path!r}",
                    )
            self.assertRegex(raw, r"(?m)^  quint:\s*$")
            self.assertRegex(raw, r"(?ms)^  quint:\s*.*?^    permissions:\s*\n      contents:\s*read\b")
            self.assertIn("tools/quint-check-specs.sh", raw)
            self.assertIn("test_quint_", raw)
            self.assertIn("QUINT_EVALUATOR_VERSION", raw)
            self.assertIn("::error::", raw)
            self.assertRegex(raw, r"needs:\s*\[.*lint.*quint.*\]|needs:\s*\[.*quint.*lint.*\]")
            self.assertIn("!cancelled()", raw)
            self.assertIn("needs.lint.result", raw)
            self.assertIn("needs.quint.result", raw)

    def test_fallback_event_path_parser_checks_push_and_pull_request_separately(self) -> None:
        raw = WORKFLOW_PATH.read_text(encoding="utf-8")
        # Both events in real ci.yml must include all required trigger paths.
        for event in ("push", "pull_request"):
            paths = _extract_event_paths_fallback(raw, event)
            for required_path in REQUIRED_TRIGGER_PATHS:
                self.assertIn(required_path, paths)

        # Removing specs/** from pull_request.paths only must be detected even if push.paths still has it.
        synthetic = "\n".join(
            [
                "on:",
                "  push:",
                "    branches:",
                "      - main",
                "    paths:",
                "      - 'specs/**'",
                "      - 'tools/**'",
                "      - 'package.json'",
                "      - 'package-lock.json'",
                "  pull_request:",
                "    branches:",
                "      - main",
                "    paths:",
                "      - 'tools/**'",
                "      - 'package.json'",
                "      - 'package-lock.json'",
                "jobs:",
                "  lint:",
                "    runs-on: ubuntu-latest",
            ]
        )
        self.assertIn("specs/**", _extract_event_paths_fallback(synthetic, "push"))
        self.assertNotIn("specs/**", _extract_event_paths_fallback(synthetic, "pull_request"))


class TestQuintCheckSpecsScript(unittest.TestCase):
    """Contract tests for tools/quint-check-specs.sh using a fake quint binary."""

    def setUp(self) -> None:
        self.tmpdir = Path(tempfile.mkdtemp(prefix="effector-quint-test-"))
        self.addCleanup(shutil.rmtree, self.tmpdir, True)
        self.specs_dir = self.tmpdir / "specs"
        self.core_dir = self.specs_dir / "effector-core"
        self.core_dir.mkdir(parents=True)
        (self.core_dir / "effector_core.qnt").write_text("// stub\n", encoding="utf-8")
        (self.core_dir / "effector_core_test.qnt").write_text("// stub\n", encoding="utf-8")
        self.ci_runs = self.core_dir / "ci-runs.txt"
        self.ci_runs.write_text(
            "\n".join(
                [
                    "pass effector_core.qnt --main effectorCoreProd --invariants noWedge singleInFlightPersist --max-samples 100 --max-steps 40 --seed 0x7 --witnesses wSendCmd wUnstashNext",
                    "violation effector_core.qnt --main effectorNoIdleWatch --invariant noWedge --max-samples 100 --max-steps 40 --seed 0x7",
                ]
            )
            + "\n",
            encoding="utf-8",
        )
        self.lockfile = self.tmpdir / "package-lock.json"
        self.lockfile.write_text(
            json.dumps(
                {
                    "packages": {
                        "node_modules/@informalsystems/quint": {
                            "version": EXPECTED_QUINT_VERSION
                        }
                    }
                }
            ),
            encoding="utf-8",
        )
        self.fake_quint = self.tmpdir / "fake-quint"

    def _run_script(self, extra_env: dict[str, str] | None = None) -> subprocess.CompletedProcess[str]:
        self.assertTrue(
            SCRIPT_PATH.is_file(),
            f"tools/quint-check-specs.sh does not exist yet at {SCRIPT_PATH}",
        )
        env = os.environ.copy()
        env["QUINT"] = str(self.fake_quint)
        env["QUINT_SPECS_DIR"] = str(self.specs_dir)
        env["QUINT_LOCKFILE"] = str(self.lockfile)
        if extra_env:
            env.update(extra_env)
        return subprocess.run(
            [_find_bash(), str(SCRIPT_PATH)],
            cwd=str(self.tmpdir),
            env=env,
            capture_output=True,
            text=True,
            check=False,
        )

    def test_passes_with_imported_non_test_modules_and_valid_runs(self) -> None:
        _make_fake_quint(self.fake_quint)
        proc = self._run_script()
        self.assertEqual(
            proc.returncode,
            0,
            f"Expected pass when IR contains imported non-test modules with 0 runs.\nSTDOUT:\n{proc.stdout}\nSTDERR:\n{proc.stderr}",
        )

    def test_fails_when_lockfile_version_mismatches(self) -> None:
        _make_fake_quint(self.fake_quint, version="0.31.0")
        proc = self._run_script()
        self.assertNotEqual(
            proc.returncode,
            0,
            f"Expected failure when quint --version mismatches package-lock.json.\nSTDOUT:\n{proc.stdout}",
        )

    def test_fails_when_qnt_is_misplaced_at_specs_root_or_nested_or_dotfile(self) -> None:
        _make_fake_quint(self.fake_quint)
        cases = [
            self.specs_dir / "stray.qnt",
            self.core_dir / "nested" / "deep.qnt",
            self.core_dir / ".hidden.qnt",
        ]
        for bad_path in cases:
            with self.subTest(bad_path=str(bad_path.relative_to(self.tmpdir))):
                bad_path.parent.mkdir(parents=True, exist_ok=True)
                bad_path.write_text("// stub\n", encoding="utf-8")
                try:
                    proc = self._run_script()
                    self.assertNotEqual(
                        proc.returncode,
                        0,
                        f"Expected failure for misplaced spec {bad_path}.\nSTDOUT:\n{proc.stdout}",
                    )
                finally:
                    bad_path.unlink(missing_ok=True)

    def test_fails_when_run_name_does_not_end_in_test(self) -> None:
        _make_fake_quint(
            self.fake_quint,
            parse_modules=[
                {"name": "effectorCore", "declarations": []},
                {
                    "name": "effectorCoreProdTest",
                    "declarations": [
                        {"qualifier": "run", "name": "notEndingInSuffix"},
                    ],
                },
            ],
        )
        proc = self._run_script()
        self.assertNotEqual(
            proc.returncode,
            0,
            f"Expected failure when a run name does not end in Test.\nSTDOUT:\n{proc.stdout}",
        )

    def test_fails_when_test_module_defines_zero_runs(self) -> None:
        _make_fake_quint(
            self.fake_quint,
            parse_modules=[
                {"name": "effectorCore", "declarations": []},
                {"name": "effectorCoreProdTest", "declarations": []},
            ],
        )
        proc = self._run_script()
        self.assertNotEqual(
            proc.returncode,
            0,
            f"Expected failure when a *Test module defines 0 runs.\nSTDOUT:\n{proc.stdout}",
        )

    def test_fails_when_passing_test_count_mismatches_declared_runs(self) -> None:
        _make_fake_quint(
            self.fake_quint,
            test_passing_overrides={"effectorCoreProdTest": 1},
        )
        proc = self._run_script()
        self.assertNotEqual(
            proc.returncode,
            0,
            f"Expected failure when passing count < declared runs.\nSTDOUT:\n{proc.stdout}",
        )

    def test_fails_when_ci_runs_has_invalid_flags(self) -> None:
        _make_fake_quint(self.fake_quint)
        bad_lines = {
            "missing_seed": "pass effector_core.qnt --main effectorCoreProd --invariant noWedge --max-samples 100 --max-steps 40",
            "max_samples_1": "pass effector_core.qnt --main effectorCoreProd --invariant noWedge --max-samples 1 --max-steps 40 --seed 0x7",
            "invariant_true": "pass effector_core.qnt --main effectorCoreProd --invariant true --max-samples 100 --max-steps 40 --seed 0x7",
            "explicit_verbosity": "pass effector_core.qnt --main effectorCoreProd --invariant noWedge --max-samples 100 --max-steps 40 --seed 0x7 --verbosity=2",
        }
        for label, line in bad_lines.items():
            with self.subTest(case=label):
                self.ci_runs.write_text(line + "\n", encoding="utf-8")
                proc = self._run_script()
                self.assertNotEqual(
                    proc.returncode,
                    0,
                    f"Expected failure for invalid ci-runs.txt case {label}.\nSTDOUT:\n{proc.stdout}",
                )

    def test_fails_when_pass_line_reports_violation(self) -> None:
        _make_fake_quint(self.fake_quint, run_behavior="pass_violation")
        proc = self._run_script()
        self.assertNotEqual(
            proc.returncode,
            0,
            f"Expected failure when pass line reports [violation].\nSTDOUT:\n{proc.stdout}",
        )

    def test_fails_when_pass_line_takes_no_step(self) -> None:
        _make_fake_quint(self.fake_quint, run_behavior="pass_max_1")
        proc = self._run_script()
        self.assertNotEqual(
            proc.returncode,
            0,
            f"Expected failure when pass line reports max=1.\nSTDOUT:\n{proc.stdout}",
        )

    def test_fails_when_pass_line_witness_is_zero(self) -> None:
        _make_fake_quint(self.fake_quint, run_behavior="zero_witness")
        proc = self._run_script()
        self.assertNotEqual(
            proc.returncode,
            0,
            f"Expected failure when a required witness has 0 traces.\nSTDOUT:\n{proc.stdout}",
        )

    def test_fails_when_mutant_violation_line_finds_no_violation(self) -> None:
        _make_fake_quint(self.fake_quint, run_behavior="mutant_no_violation")
        proc = self._run_script()
        self.assertNotEqual(
            proc.returncode,
            0,
            f"Expected failure when violation line finds no violation.\nSTDOUT:\n{proc.stdout}",
        )

    def test_fails_when_mutant_violation_has_no_state_1(self) -> None:
        _make_fake_quint(self.fake_quint, run_behavior="mutant_no_state_1")
        proc = self._run_script()
        self.assertNotEqual(
            proc.returncode,
            0,
            f"Expected failure when violation counterexample has no [State 1].\nSTDOUT:\n{proc.stdout}",
        )

    def test_fails_when_spec_file_missing_from_ci_runs(self) -> None:
        (self.core_dir / "uncovered.qnt").write_text("// stub\n", encoding="utf-8")
        _make_fake_quint(self.fake_quint)
        proc = self._run_script()
        self.assertNotEqual(
            proc.returncode,
            0,
            f"Expected failure when a .qnt spec is missing from ci-runs.txt.\nSTDOUT:\n{proc.stdout}",
        )

    def test_fails_when_ci_runs_has_only_violation_lines_without_pass(self) -> None:
        self.ci_runs.write_text(
            "violation effector_core.qnt --main effectorNoIdleWatch --invariant noWedge --max-samples 100 --max-steps 40 --seed 0x7\n",
            encoding="utf-8",
        )
        _make_fake_quint(self.fake_quint)
        proc = self._run_script()
        self.assertNotEqual(
            proc.returncode,
            0,
            f"Expected failure when ci-runs.txt has only violation lines and no pass line for effector_core.qnt.\nSTDOUT:\n{proc.stdout}",
        )

    def test_sets_force_color_zero_when_env_has_force_color_one(self) -> None:
        _make_fake_quint(self.fake_quint, require_force_color_zero=True)
        proc = self._run_script(extra_env={"FORCE_COLOR": "1"})
        self.assertEqual(
            proc.returncode,
            0,
            f"Expected tools/quint-check-specs.sh to invoke quint with FORCE_COLOR=0 even when FORCE_COLOR=1.\nSTDOUT:\n{proc.stdout}\nSTDERR:\n{proc.stderr}",
        )


if __name__ == "__main__":
    unittest.main()
