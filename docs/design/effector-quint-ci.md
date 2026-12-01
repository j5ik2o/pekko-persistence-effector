# 設計：`pekko-persistence-effector` CI への Quint 仕様（`specs/effector-core/`）組込

- 基点：`origin/main` `98a4ffc`
- 目的：`specs/effector-core/` の Quint 仕様を `.github/workflows/ci.yml` で毎回検査し、既存 CI の必須チェック構成（`lint` → `test`）を壊さず、新規必須チェック名をブランチ保護へ追加せずに Quint 検査をゲートへ組み込む。
- 参考実装：`j5ik2o/pekko-persistence-dynamodb`（PPD）および `j5ik2o/pekko-cqrs-es-example`（pcee）の `tools/quint-check-specs.sh`・`tools/tests/test_quint_check_specs.py`・`quint` ジョブ。
- 本設計の対象読者：別系統独立レビュー担当および次段の CI 実装担当（OpenCode DS41F）。

---

## 1. 既存 `.github/workflows/ci.yml` の一次確認結果（基点 `98a4ffc`）

- 現行の `.github/workflows/ci.yml` は `lint` ジョブと `test` ジョブ（`needs: lint`）の 2 ジョブ構成であり、別立ての `required`（`CI required`）集約ジョブは存在しない。下流の `test` ジョブが実質的な集約チェックとして機能している。
- `on.push` および `on.pull_request` は `paths:` フィルタを持つ（`'**.scala'`, `'**.java'`, `'**.sbt'`, `'.scalafmt.conf'`, `'project/build.properties'`, `'.github/workflows/ci.yml'`, `'.github/scripts/**'`, `'.github/test-count-baseline'`）。
- `test` ジョブには `defaults.run.shell: bash .github/scripts/run-and-check-test-count.sh {0}` が設定されており、全 `run:` ステップの出力に対して ScalaTest の実行件数検査（#240）が走る。したがって Quint 検査を `test` ジョブ内の `run:` に同居させず、独立した `quint` ジョブとして定義し `test` の `needs` へ組み込む必要がある。
- リポジトリ直下に `package.json`・`package-lock.json` は未作成であり、`.gitignore` にも `node_modules/` は未記載である。

---

## 2. 主な設計決定

| 項目 | 決定 | 根拠 |
| :-- | :-- | :-- |
| Quint の版固定 | `package.json` を新設し `devDependencies` に `"@informalsystems/quint": "0.32.0"` を固定、`package-lock.json` を生成（`.gitignore` に `node_modules/` を追加） | `npx` による非決定的な取得を防ぎ、`npm ci` で lockfile の integrity 検証を通す |
| Rust 評価器の固定 | `v0.6.0` の `quint_evaluator-x86_64-unknown-linux-gnu.tar.gz` と展開後バイナリの sha256 を `ci.yml` に固定し、`actions/cache@v4` + `gh release download`（最大 3 回リトライ）で取得 | Quint 初回起動時の無認証 GitHub API 呼び出し（レート制限・1 ページ目落ち）を防ぐ |
| 検査スクリプト | `tools/quint-check-specs.sh` を新設（pcee / PPD 準拠）し、CI とローカルの両方から同一手順を実行。単体テスト `tools/tests/test_quint_check_specs.py` を併設 | 再現性と保守性の統一。複数モジュール `*_test.qnt`（`effectorCoreProdTest` 他 6 モジュール）と import 混入非テストモジュール（`run` 0 件）を正しく扱うため pcee 版 `check_test` と `QUINT_LOCKFILE` 差し替えを採用 |
| 集約チェック配下への組込 | 新規 `quint` ジョブ（`timeout-minutes: 15`, `permissions: { contents: read }`）を `lint` と並列実行し、既存 `test` ジョブの `needs` を `[lint, quint]`、`if: ${{ !cancelled() }}` とし、先頭ステップ（`shell: bash`）で `needs.lint.result != 'success' || needs.quint.result != 'success'` のとき `exit 1` で明示失敗させる | GitHub は必須チェックの `skipped` をマージ許可として扱うため、`needs` だけでは `quint` 失敗時に `test` が `skipped` で素通りし得る。`if: ${{ !cancelled() }}`＋明示失敗ガードにより既存必須チェック名（`lint` / `test`）を変えずに確実にマージを阻止する |
| トリガー `paths` の拡張 | `on.push.paths` と `on.pull_request.paths` に `'specs/**'`, `'tools/**'`, `'package.json'`, `'package-lock.json'` を追加 | Quint 仕様や検査スクリプトのみを変更する PR でも CI が確実に起動するようにする |
| 週次シード探索モード | 初期導入では実装対象外（通常モード・固定シード `0x7` のみ実装） | 初期導入の差分と複雑さを最小化するため |
| 変更してはいけない範囲 | `library/src/main/**`、`example/src/main/**`、`lint` ジョブの既存ステップ、`test` ジョブの `defaults.run.shell` および `sbt -v testFull` ステップ | 本タスクは Quint CI 組込のみにスコープを限定 |

---

## 3. 変更対象ファイル一覧（次段 CI 実装で編集するもの）

| ファイル | 変更種別 | 内容 |
| :-- | :-- | :-- |
| `package.json` | 新規 | `"private": true` と `devDependencies` に `"@informalsystems/quint": "0.32.0"` を定義 |
| `package-lock.json` | 新規 | `npm install --package-lock-only` 等で `@informalsystems/quint@0.32.0` をロック |
| `.gitignore` | 変更 | `node_modules/` を追加 |
| `tools/quint-check-specs.sh` | 新規 | Quint 仕様一括検査スクリプト（`chmod +x`、pcee 版準拠） |
| `tools/tests/test_quint_check_specs.py` | 新規 | `tools/quint-check-specs.sh` および `ci.yml`・`package.json` 配線の単体テスト（偽 `quint` 使用、Python 標準ライブラリ `unittest` のみ） |
| `.github/workflows/ci.yml` | 変更 | `paths` 拡張、`quint` ジョブ追加、`test.needs` を `[lint, quint]` へ更新 |

---

## 4. `package.json` の仕様

```json
{
  "name": "pekko-persistence-effector",
  "private": true,
  "devDependencies": {
    "@informalsystems/quint": "0.32.0"
  }
}
```

- `package-lock.json` の `.packages["node_modules/@informalsystems/quint"].version` が `"0.32.0"` であることを `tools/quint-check-specs.sh` と `tools/tests/test_quint_check_specs.py` の双方で検証する。

---

## 5. `tools/quint-check-specs.sh` の仕様

`pekko-cqrs-es-example/tools/quint-check-specs.sh`（PPD 由来＋複数モジュール `*_test.qnt`・`QUINT_LOCKFILE` 対応版）と同等の契約を満たすこと。

### 5.1 実行前提・環境変数
- `set -uo pipefail` および `shopt -s nullglob`。
- `export FORCE_COLOR=0`（呼び出し元に `FORCE_COLOR=1` 等があっても `quint` が ANSI カラー制御コードを出力して正規表現パースを壊さないようにする）。
- 環境変数による差し替え（単体テスト用）：
  - `QUINT`（既定: `./node_modules/.bin/quint`）
  - `QUINT_SPECS_DIR`（既定: `specs`）
  - `QUINT_LOCKFILE`（既定: `package-lock.json`）
- 依存ツールチェック：
  - `bash` 4.4 以上（`BASH_VERSINFO` で確認）
  - `jq`、`node` が `PATH` に存在すること
- バージョン一致チェック（`check_version`）：
  - `jq -r '.packages["node_modules/@informalsystems/quint"].version // empty' "$lockfile"` と `"$quint" --version | tail -n 1` が一致すること。不一致または欠落なら `::error file=...::` を出して非 0 終了。

### 5.2 ファイル配置チェック
- `find "$specs" -name '*.qnt' -type f -print0` で全 `.qnt` を走査し、`^$specs/[^/.][^/]*/[^/.][^/]*\.qnt$` に一致しないファイル（`specs/` 直下・3 階層以上・ドット始まり）が 1 つでもあれば失敗。
- `$specs/*/` のうち `.qnt` を 1 つ以上含むディレクトリが 0 件なら失敗。

### 5.3 ディレクトリ単位の検査（`check_dir`）
各 `specs/<dir>` に対し、途中で失敗しても残りの検査を最後まで実行し、最後に失敗一覧を `::error::` で報告して非 0 終了する。

1. **型検査 (`quint typecheck`)**:
   - `$dir/*.qnt` すべてに `"$quint" typecheck "$spec" </dev/null` を実行。
2. **テスト検査 (`check_test`)**:
   - `$dir/*_test.qnt` が 0 件なら失敗。
   - 各 `*_test.qnt` に対し `"$quint" parse --out="$ir" "$spec" </dev/null >/dev/null` を実行。
   - `quint parse` の IR には import 元の非テストモジュール（`effectorCoreTypes`, `effectorCore` 等、`run` 0 件）も `.modules[]` に混入するため、テスト対象モジュールを次の `jq` 条件で抽出する（`$base` は `basename "$spec" .qnt`）：
     ```jq
     .modules[]
       | select((.name == $base) or (.name | endswith("Test")) or any(.declarations[]; .qualifier == "run"))
       | .name
     ```
   - 抽出モジュールが 0 件なら失敗。
   - 各抽出モジュールについて：
     - `qualifier == "run"` の宣言名をすべて取得。0 件なら失敗。
     - `*Test` で終わらない `run` 名が 1 つでもあれば失敗。
     - `"$quint" test "$spec" --main "$module" --seed 0x7 --max-samples 10000 </dev/null 2>&1` を実行し、終了コード 0 かつ出力の `N passing` の `N` がモジュール内の `run` 数と一致することを検証。
3. **シミュレーション・ミュータント検査 (`check_runs` / `check_run`)**:
   - `$dir/ci-runs.txt` が無ければ失敗。
   - `eval` 禁止。`set -f` で空行・`#` 行をスキップし、`read -r -a words` で分割。
   - 1 語目は `pass` または `violation` のみ。2 語目は `^[A-Za-z0-9_.-]+\.qnt$` かつ `$dir/<file>` が実在すること。
   - 引数検証（`--flag v` と `--flag=v` の両方に対応）：
     - `--seed`、`--max-samples`（2 以上の整数）、`--max-steps`（1 以上の整数）が必須。
     - `--invariant` または `--invariants` が必須、かつ値に `true` を含まないこと。
     - `--verbosity` は記述禁止（スクリプトが常に `--verbosity=2` を付与）。
   - 結果判定：
     - `pass`: exit 0、`[ok] No violation found` を含む、`Trace length statistics: max=N` の `N > 1`。
     - `violation`: exit 非 0、`[violation]` と `Invariant violated` の両方を含む、かつ `^\[State 1\]$` を含む。
   - `--witnesses` に指定された全 witness について、固定文字列一致（`awk index()`）で `<w> was witnessed in <count>` の `<count> >= 1` を検証。
   - `$dir/*.qnt` のうち `*_test.qnt` 以外のすべてのファイルが `ci-runs.txt` に **`pass` 行として** 1 回以上登場すること（`violation` 行だけでは通常仕様のカバレッジとはみなさず失敗とする）。

---

## 6. `.github/workflows/ci.yml` への組込設計

### 6.1 `on.push.paths` / `on.pull_request.paths` への追加
既存パスの末尾に以下 4 行を追加する：
```yaml
      - 'specs/**'
      - 'tools/**'
      - 'package.json'
      - 'package-lock.json'
```

### 6.2 新規ジョブ `quint`
`lint` と並列実行する。

- `runs-on: ubuntu-latest`
- `timeout-minutes: 15`
- `permissions: { contents: read }`（最小権限を明示）
- Quint バージョン更新手順（`ci.yml` コメントにも反映）：
  1. `package.json` の `@informalsystems/quint` を更新し `npm install` で `package-lock.json` を更新する。
  2. `tools/tests/test_quint_check_specs.py` の `EXPECTED_QUINT_VERSION` を新しい版に更新する。
  3. `QUINT_EVALUATOR_VERSION` が変わっていれば `ci.yml` の `archive_sha256` / `executable_sha256` を更新する。
  4. `bash tools/quint-check-specs.sh` を実行し、witness 到達数に変化があれば `specs/effector-core/README.md` の実測値を更新する（`ci-runs.txt` には件数を書かない）。
- ステップ構成：
  1. `actions/checkout@v7`（既存 `lint` / `test` と版を揃える、`persist-credentials: false`）
  2. `actions/setup-node@v4`（`node-version: "20"`, `cache: npm`）
  3. `npm ci --no-audit --no-fund --fetch-retries=3 --fetch-retry-mintimeout=10000 --fetch-retry-maxtimeout=60000`
  4. **Rust evaluator version**:
     - `RUNNER_OS == Linux && RUNNER_ARCH == X64` を検証
     - `node -p "require('@informalsystems/quint/dist/src/rust/binaryManager.js').QUINT_EVALUATOR_VERSION"` で版を取得
     - `v0.6.0` の固定 sha256：
       - `archive_sha256=61755a09d5052d93a4e75e840059edfd0d3674aeda164b9d2464be3d6e21b1c2`
       - `executable_sha256=b2efdeac5713d153e41bf2143b94ed75d888fdd5637f4a5d61a04c695313510a`
     - 未知の版は `::error::` で即失敗
  5. `actions/cache@v4`（`path: ${{ steps.evaluator.outputs.dir }}`, `key: quint-evaluator-${{ runner.os }}-${{ runner.arch }}-${{ steps.evaluator.outputs.version }}-${{ steps.evaluator.outputs.executable_sha256 }}`）
  6. **Fetch the Rust evaluator**（`if: steps.evaluator_cache.outputs.cache-hit != 'true'`）:
     - `GH_TOKEN: ${{ github.token }}` で `gh release download "evaluator/$VERSION" --repo informalsystems/quint --pattern quint_evaluator-x86_64-unknown-linux-gnu.tar.gz --output "$archive" --clobber` を最大 3 回（30s, 60s バックオフ）再試行（各試行前に `rm -f "$archive"`）
     - `sha256sum -c` でアーカイブ検証（不一致時はリトライせず即失敗）→ `tar -xzf`
  7. **Check the Rust evaluator**:
     - `test -x "$DIR/quint_evaluator"` かつ `sha256sum -c` で実行ファイルを毎回検証
  8. **Test Quint check script**:
     - `python3 -B -m unittest discover -s tools/tests -p 'test_quint_*.py' -v`
  9. **Check Quint specs**:
     - `bash tools/quint-check-specs.sh`

### 6.3 既存 `test` ジョブの `needs`・`if`・明示失敗ガード更新

```yaml
  test:
    runs-on: ubuntu-latest
    needs: [lint, quint]
    if: ${{ !cancelled() }}
```

- `steps` の先頭に、`shell: bash` を明示したゲートステップ（`defaults.run.shell` の #240 件数ガードを外すため `shell: bash` が必須）を配置し、`needs.lint.result != 'success'` または `needs.quint.result != 'success'` の場合に `exit 1` で明示的に失敗させる。
- 既存の `test` ジョブの `name`・`env`・`defaults.run.shell`・`sbt -v testFull` ステップはそのまま維持する。
- **ブランチ保護への影響**：GitHub は必須チェックが `skipped` になるとマージを許可してしまうため、`if: ${{ !cancelled() }}` と先頭の明示失敗ガードにより、`lint` または `quint` が失敗したときに `test` を必ず `failure` に落とす。必須チェック名（`lint` / `test`）は不変であり、新規必須チェック名の追加不要。

---

## 7. `tools/tests/test_quint_check_specs.py` の仕様

Python 標準ライブラリ `unittest` のみ（`PyYAML` があれば利用し、無ければ正規表現フォールバック）と偽 `quint` 実行ファイルで構成し、以下をすべて自動検証する：

1. **リポジトリ配線検証（`TestQuintWorkflowAndPackageConfig`）**:
   - `tools/quint-check-specs.sh` が存在し実行権限（`os.X_OK`）を持つこと
   - `package.json` の `devDependencies["@informalsystems/quint"] == "0.32.0"` であること
   - `.github/workflows/ci.yml` に `jobs.quint` が定義され、`timeout-minutes` と `tools/quint-check-specs.sh` 呼び出しを持つこと
   - `jobs.test.needs` が `["lint", "quint"]`（集合として `{"lint", "quint"}`）であり、`jobs.lint` と `jobs.test` の既存構成が保たれていること
   - `on.push.paths` と `on.pull_request.paths` に `specs/**`・`tools/**`・`package.json`・`package-lock.json` が含まれること
2. **スクリプト契約検証（`TestQuintCheckSpecsScript`）**:
   - 正常系（import 由来で `run` 0 件の非テストモジュールが IR に混入した複数モジュール `*_test.qnt`、`pass` 行 + witness、`violation` 行 + `[State 1]`）が exit 0
   - `package-lock.json` との Quint バージョン不一致で exit != 0
   - `specs/` 直下や 3 階層目、ドット始まりの `.qnt` で exit != 0
   - `*_test.qnt` の `run` 名が `Test` で終わらない場合、`run` が 0 件の場合、または複数モジュールのうち 1 モジュールだけ失敗した場合に exit != 0
   - `ci-runs.txt` で `--seed` / `--max-samples` / `--max-steps` / `--invariant(s)` 欠落、`--max-samples 1`、`--invariant true`、`--verbosity` 指定のいずれでも exit != 0
   - `pass` 行で `[violation]` が出た場合、または `Trace length statistics: max=1` の場合に exit != 0
   - `violation` 行で違反が出なかった場合、または `[State 1]` が無い（初期状態のみ違反）場合に exit != 0
   - `--witnesses` に指定した witness が 0 回だった場合に exit != 0
   - `ci-runs.txt` に登場しない `.qnt` ファイルがある場合に exit != 0

---

## 8. 次段実装（OpenCode DS41F）向け受け入れ条件と検証コマンド

### 受け入れ条件（AC）
- **AC-1（依存固定）**: `package.json`・`package-lock.json` が `@informalsystems/quint` `0.32.0` を固定し、`.gitignore` に `node_modules/` が追加されていること。
- **AC-2（スクリプト通過）**: `bash tools/quint-check-specs.sh` がリポジトリ直下で exit 0 で成功し、以下をすべて通過すること：
  - `quint typecheck` 2 ファイル（`effector_core.qnt`, `effector_core_test.qnt`）
  - `quint test` 7 モジュール計 12 テスト（`effectorCoreProdTest` 6 + ミュータント 6 モジュール各 1）
  - `quint run` 7 行（`pass` 1 行 + `violation` 6 行、witness 24 種すべて >= 1 回）
- **AC-3（単体テスト）**: `python3 -B -m unittest discover -s tools/tests -p 'test_quint_*.py' -v` が全件 pass すること。
- **AC-4（スコープ厳守）**: `library/src/main/**`、`example/src/main/**`、`specs/effector-core/**` への意図しない変更が 0 件であること。
- **AC-5（macOS / Linux 互換）**: `ubuntu-latest` の bash 5.x およびローカル macOS の bash 4.4+（`/opt/homebrew/bin/bash` 等）で動作すること。

### 検証コマンド

```sh
# 1. 依存インストール
npm ci

# 2. スクリプト単体テスト（偽 quint）
python3 -B -m unittest discover -s tools/tests -p 'test_quint_*.py' -v

# 3. 実 Quint 仕様の一括検査（macOS で /bin/bash が 3.2 の場合は Homebrew の bash を使用）
bash tools/quint-check-specs.sh

# 4. 既存の .github/scripts 単体テストが壊れていないこと
python3 -B -m unittest discover -s .github/scripts -v

# 5. 差分確認
git status -sb
git diff --stat
```

---

## 9. 影響とロールバック手順

- **影響**：CI に `quint` ジョブが 1 つ追加され、`test` ジョブが `[lint, quint]` の双方を待つようになる。公開 API・永続化データ・ブランチ保護設定への影響はなし。
- **ロールバック**：`.github/workflows/ci.yml` から `quint` ジョブ・`paths` 追記を削除して `test.needs` を `lint` に戻し、`tools/quint-check-specs.sh`・`tools/tests/test_quint_check_specs.py`・`package.json`・`package-lock.json` を削除すれば完全に元に戻る。
