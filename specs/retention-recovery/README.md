# `specs/retention-recovery/` — スナップショット保存・リテンション削除・障害リカバリ状態機械 Quint 仕様

`j5ik2o/pekko-persistence-effector` の `PersistenceMode.Persisted` における、スナップショット保存（イベント随伴保存およびイベントなし `persistSnapshot(snapshot, force = true / false)` の同一 `seqNr` 再保存・スキップ経路）・リテンション削除（`RetentionCriteria` / `RetentionHelper` の境界と保持数）・ストア障害/停止/再起動からのリカバリ整合をモデル化した Quint 仕様（Quint `0.32.0`）。

- 本番コード基点：`origin/main` `d52bbfcbb7c14f10613f6bb109f064907a151460`
- 関連仕様：[`specs/effector-core/`](../effector-core/README.md)（親・子ストアの基本協調・stash FIFO・ウェッジ防止）
- Quint CI 基盤設計：[`docs/design/effector-quint-ci.md`](../../docs/design/effector-quint-ci.md)

## ファイル構成

| ファイル | 役割 |
| :-- | :-- |
| `retention_recovery.qnt` | 本体モデル（`retentionRecoveryTypes`, `retentionRecovery(IMPL, SNAPSHOT_EVERY, KEEP_N_SNAPSHOTS)`）と 9 つのインスタンスモジュール（本番 `retentionRecoveryProd` / `retentionRecoveryKeep2` + ミュータント 7 種） |
| `retention_recovery_test.qnt` | 9 モジュール計 14 本の決定的シナリオ・境界検証・到達性・ミュータント検証テスト |
| `ci-runs.txt` | `tools/quint-check-specs.sh` が実行する `quint run` 一覧（通常仕様 2 本 + ミュータント 7 本） |

---

## (a) 不変条件とミュータント `[violation]` 実証

### 不変条件（除外なし）

| 名前 | 種別 | 定義の要点 | 意味 |
| :-- | :-- | :-- | :-- |
| `retentionBoundarySafety` | 安全性（主要） | `(deletedSnapshotsUpTo == 0) or (snapshots.keys().size() > 0 and deletedSnapshotsUpTo < maxIntSet(snapshots.keys()))`、かつ `deletedSnapshotsUpTo <= allowedMaxDel`、かつ保持対象ウィンドウ内（`k > allowedMaxDel`）の定期スナップショットがすべて `snapshots` に残存 | リテンション削除が最新スナップショットや保持数 `KEEP_N_SNAPSHOTS` 分の定期スナップショットを誤削除しない（`seqNr = 0` スナップショット時の `deletedSnapshotsUpTo == 0` 境界を含む） |
| `eventRetentionSafety` | 安全性（主要） | `deletedEventsUpTo == 0` | `PersistenceStoreActor` は `deleteSnapshots` のみを呼び出し `deleteMessages` を呼ばないため、ジャーナルイベント（特に最新スナップショット以降のイベント）が削除されて状態が欠損しない |
| `snapshotStateConsistency` | 安全性（主要） | 全 `k in snapshots.keys()` について `0 <= k <= eventHistory.length()`、`snapshots.get(k).state == prefixSum(eventHistory, k)`、`writes >= 1` | `persistSnapshot(snapshot, force = true)` の同一 `seqNr` 再保存・`seqNr = 0` 保存・非倍数 `seqNr` 保存を含め、全保存済みスナップショットの `seqNr` と状態が永続履歴と厳密一致する |
| `recoverableStateConsistency` | 安全性（主要） | 任意状態で `computeRecovery(IMPL, snapshots, eventHistory, deletedEventsUpTo)` が `{ state: prefixSum(eventHistory, len), seqNr: len }` を返し、かつ `parentPhase == Ready implies (parentState == expectedState and parentSeqNr == expectedSeq)` | 任意の時点（操作中・失敗直後・リテンション削除後・再保存後）で再起動しても最新有効状態と `lastSequenceNr` が完全復元でき、イベント永続化失敗時の先行 `parentSeqNr` インクリメントも再起動後に破棄される |
| `noWedgeOnFailure` | 安全性（主要） | `storePhase == StoreStopped and parentPhase != ParentFailed` なら `terminatedQueued or storeReply == ReplyEventsFailure`、かつ全待機相（`Recovering` / `WaitingEvent` / `WaitingSnapshot` / `WaitingDeleteSnapshots`）に生存ストア処理・返信・`Terminated` のいずれかが存在 | ストア停止やイベント/スナップショット/削除失敗後に親アクターが応答待ちで詰まらない |
| `inFlightCleanupOnFailure` | 安全性（主要） | `parentPhase == ParentFailed implies (not(hasCurrentOp) and parentStash.length() == 0)`、`parentPhase == Ready implies (not(hasCurrentOp) and storePhase in {StoreIdle, StoreStopped})`、`0 <= inFlightOps <= 1` | 障害停止時に未完了操作と stash が `failStore` で確実に破棄され、単一インフライト性を保つ |
| `bookkeeping` | モデル自己検査 | `completedOps + discardedOps + parentStash.length() + (if (hasCurrentOp) 1 else 0) == nextOpId - 1` かつ `deletedSnapshotsUpTo >= 0` かつ `0 <= restarts <= MAX_RESTARTS` | 操作件数保存則とカウンタ境界（モデルの記述ミス検出用であり、業務不変条件ではない） |

### ミュータントによる恒真でないことの実証（`quint run` / `quint test`）

主要 6 不変条件すべてについて、意図的に 1 箇所だけ壊した 7 つのミュータントモジュールで `quint run` が `[violation]`（`Invariant violated`、反例に `[State 1]` を含む、exit 1）で落ちることを実測済み。`ci-runs.txt` に `violation` 行として固定する。

| 対象不変条件 | ミュータント（`--main`） | 壊した点 | `quint run` 実測（`--seed 0x7 --max-samples 20000 --max-steps 50`） | `quint test` 実測 |
| :-- | :-- | :-- | :-- | :-- |
| `retentionBoundarySafety` | `retentionOverDelete`（`IMPL = OverDeleteSnapshots`） | `calcMaxDeleteSeqNr` が `oldestKept - SNAPSHOT_EVERY` ではなく `oldestKept` まで削除し、保持対象スナップショットを消す | `[violation]`（763ms, `[State 1]` あり, exit 1） | `retentionOverDeleteTest::overDeleteViolatesRetentionBoundaryTest`（1 passing） |
| `eventRetentionSafety` | `retentionDeleteEventsOnRetention`（`IMPL = DeleteEventsOnRetention`） | `storeDeleteSnapshotsSucceed` 時に `deletedEventsUpTo` も進め、ジャーナルイベントを誤削除する | `[violation]`（794ms, `[State 1]` あり, exit 1） | `retentionDeleteEventsOnRetentionTest::deleteEventsViolatesEventRetentionTest`（1 passing） |
| `snapshotStateConsistency` | `retentionForceSnapAdvancesSeqNr`（`IMPL = ForceSnapAdvancesSeqNr`） | イベントなし `persistSnapshot(force = true)` で誤って `parentSeqNr` を +1 進める | `[violation]`（28ms, `[State 1]` あり, exit 1） | `retentionForceSnapAdvancesSeqNrTest::forceSnapAdvanceViolatesSnapshotConsistencyTest`（1 passing） |
| `snapshotStateConsistency` | `retentionStaleForceSnapshot`（`IMPL = StaleForceSnapshot`） | `persistSnapshot(force = true)` が古い状態（`parentState - 1`）でスナップショットを再保存する | `[violation]`（335ms, `[State 1]` あり, exit 1） | `retentionStaleForceSnapshotTest::staleForceSnapViolatesSnapshotConsistencyTest`（1 passing） |
| `recoverableStateConsistency` | `retentionBadRecoveryReplay`（`IMPL = BadRecoveryReplay`） | `computeRecovery` が `SnapshotOffer` 後のイベント再生を省略し、スナップショット時点の状態で止める | `[violation]`（372ms, `[State 1]` あり, exit 1） | `retentionBadRecoveryReplayTest::badRecoveryReplayViolatesRecoverableStateTest`（1 passing） |
| `noWedgeOnFailure` | `retentionIgnoreCrashInSnapshot`（`IMPL = IgnoreCrashInSnapshot`） | `WaitingSnapshot` / `WaitingDeleteSnapshots` 中の `Terminated` を無視してウェッジさせる | `[violation]`（26ms, `[State 1]` あり, exit 1） | `retentionIgnoreCrashInSnapshotTest::ignoreCrashInSnapshotWedgesTest`（1 passing） |
| `inFlightCleanupOnFailure` | `retentionLeakInFlightOnFailure`（`IMPL = LeakInFlightOnFailure`） | `failParent` で `hasCurrentOp` と `parentStash` を破棄せず残す | `[violation]`（28ms, `[State 1]` あり, exit 1） | `retentionLeakInFlightOnFailureTest::leakInFlightViolatesCleanupTest`（1 passing） |

通常仕様の実測：
- `retentionRecoveryProd`（`SNAPSHOT_EVERY = 2, KEEP_N_SNAPSHOTS = 1`, 20,000 samples, 50 steps, `--seed 0x7`）：`[ok] No violation found (14168ms)`、`Trace length statistics: max=32, min=9, average=17.03`、全 7 不変条件違反 0 件。
- `retentionRecoveryKeep2`（`SNAPSHOT_EVERY = 2, KEEP_N_SNAPSHOTS = 2`, 10,000 samples, 50 steps, `--seed 0x7`）：`[ok] No violation found (5936ms)`、`Trace length statistics: max=30, min=9, average=17.01`、全 7 不変条件違反 0 件。
- `quint test` 全 9 モジュール（`retentionRecoveryProdTest` 6 件 + `retentionRecoveryKeep2Test` 1 件 + ミュータント 7 モジュール各 1 件）：計 14 件全 pass。

---

## (b) 全 action / witness 到達性

`step` の全 19 action および重要状態・境界 7 種の witness（計 26 種）について、`quint test` と `quint run`（`retentionRecoveryProd`, `--seed 0x7 --max-samples 20000 --max-steps 50`）の双方で到達性を実証している（全 26 種が 6 回以上到達）。較正用 witness `wNeverOverMaxOps` は到達 0 回（0.00%）を確認済み。

| witness | 種別 | 到達条件 | `quint test` 実証箇所 | `quint run` 到達数（/ 20,000） |
| :-- | :-- | :-- | :-- | :-- |
| `wSubmitOp` | action | `lastAction == ASubmitOp` | `forceSnapshotAtZeroAndSameSeqNrResaveTest` | 19,645（98.22%） |
| `wUnstashNext` | action | `lastAction == AUnstashNext` | `stashUnstashAndCalibrationTest` | 5,571（27.86%） |
| `wStoreRecoverDone` | action | `lastAction == AStoreRecoverDone` | `forceSnapshotAtZeroAndSameSeqNrResaveTest` | 17,543（87.72%） |
| `wParentReceiveRecoveryDone` | action | `lastAction == AParentReceiveRecoveryDone` | `forceSnapshotAtZeroAndSameSeqNrResaveTest` | 11,508（57.54%） |
| `wStorePersistSucceed` | action | `lastAction == AStorePersistSucceed` | `retentionDeleteAndBoundaryTest` | 1,498（7.49%） |
| `wStorePersistFail` | action | `lastAction == AStorePersistFail` | `optimisticSeqNrRollbackOnPersistFailureTest` | 1,499（7.50%） |
| `wParentReceiveEventsSucceeded` | action | `lastAction == AParentReceiveEventsSucceeded` | `retentionDeleteAndBoundaryTest` | 723（3.62%） |
| `wParentReceiveEventsFailure` | action | `lastAction == AParentReceiveEventsFailure` | `optimisticSeqNrRollbackOnPersistFailureTest` | 776（3.88%） |
| `wStoreSnapshotSucceed` | action | `lastAction == AStoreSnapshotSucceed` | `forceSnapshotAtZeroAndSameSeqNrResaveTest` | 1,032（5.16%） |
| `wStoreSnapshotFail` | action | `lastAction == AStoreSnapshotFail` | `snapshotAndDeleteFailurePathsTest` | 993（4.96%） |
| `wParentReceiveSnapshotSucceeded` | action | `lastAction == AParentReceiveSnapshotSucceeded` | `forceSnapshotAtZeroAndSameSeqNrResaveTest` | 524（2.62%） |
| `wParentReceiveSnapshotFailed` | action | `lastAction == AParentReceiveSnapshotFailed` | `snapshotAndDeleteFailurePathsTest` | 509（2.54%） |
| `wStoreDeleteSnapshotsSucceed` | action | `lastAction == AStoreDeleteSnapshotsSucceed` | `retentionDeleteAndBoundaryTest` | 19（0.10%） |
| `wStoreDeleteSnapshotsFail` | action | `lastAction == AStoreDeleteSnapshotsFail` | `snapshotAndDeleteFailurePathsTest` | 20（0.10%） |
| `wParentReceiveDeleteSnapshotsSucceeded` | action | `lastAction == AParentReceiveDeleteSnapshotsSucceeded` | `retentionDeleteAndBoundaryTest` | 11（0.06%） |
| `wParentReceiveDeleteSnapshotsFailed` | action | `lastAction == AParentReceiveDeleteSnapshotsFailed` | `snapshotAndDeleteFailurePathsTest` | 8（0.04%） |
| `wStoreCrash` | action | `lastAction == AStoreCrash` | `recoverFromSnapshotPlusTailEventsTest` | 19,999（100.00%） |
| `wParentReceiveTerminated` | action | `lastAction == AParentReceiveTerminated` | `recoverFromSnapshotPlusTailEventsTest` | 19,999（100.00%） |
| `wRestartParent` | action | `lastAction == ARestartParent` | `recoverFromSnapshotPlusTailEventsTest` | 20,000（100.00%） |
| `wForceResavedSameSeqNr` | 重要状態・境界 | `resavedSameSeqNrCount > 0`（同一 `seqNr` への再保存） | `forceSnapshotAtZeroAndSameSeqNrResaveTest` | 44（0.22%） |
| `wSnapshotOnlySkipped` | 重要状態・境界 | `snapshotOnlySkippedCount > 0`（`force = false` 条件未達スキップ） | `forceSnapshotAtZeroAndSameSeqNrResaveTest` | 91（0.46%） |
| `wSnapshotAtSeqZero` | 重要状態・境界 | `0.in(snapshots.keys())`（イベント 0 件時のスナップショット保存） | `forceSnapshotAtZeroAndSameSeqNrResaveTest` | 915（4.58%） |
| `wSnapshotAtNonMultiple` | 重要状態・境界 | `snapshots.keys().exists(k => k > 0 and k % SNAPSHOT_EVERY != 0)` | `forceSnapshotAtZeroAndSameSeqNrResaveTest` | 30（0.15%） |
| `wRetentionDeleted` | 重要状態・境界 | `deletedSnapshotsUpTo > 0`（保持ポリシーによる実削除） | `retentionDeleteAndBoundaryTest` | 19（0.10%） |
| `wRecoveredFromSnapPlusTail` | 重要状態・境界 | `parentPhase == Ready and restarts > 0 and snapshots.keys().size() > 0 and eventHistory.length() > maxIntSet(snapshots.keys())` | `recoverFromSnapshotPlusTailEventsTest` | 32（0.16%） |
| `wMultiSnapshotsKept` | 重要状態・境界 | `snapshots.keys().size() >= 2`（複数スナップショット同時保持） | `forceSnapshotAtZeroAndSameSeqNrResaveTest`, `keepTwoPeriodicSnapshotsBoundaryTest` | 6（0.03%） |
| `wNeverOverMaxOps` | 較正用（到達不可） | `nextOpId > MAX_OPS + 1` | `stashUnstashAndCalibrationTest` で `not(wNeverOverMaxOps)` を検証 | 0（0.00%・`ci-runs.txt` には含めない） |

---

## (c) 本番コードとの対応表（基点 `d52bbfc`）

### 状態・アクション・純粋関数と本番コードの対応

| モデル要素（`retention_recovery.qnt`） | 本番コード（ファイル・行番号・シンボル） | 備考 |
| :-- | :-- | :-- |
| `OpPersistSingle` / `dispatchFromReady` | `library/src/main/scala/com/github/j5ik2o/pekko/persistence/effector/internal/scalaimpl/DefaultPersistenceEffector.scala` `persistEvent`（L199–209）, `incrementSequenceNumber`（L46–51） | `PersistSingleEvent` 送信時に `sequenceNumbers` を先行 +1 |
| `OpPersistWithSnap` / `OpPersistMultiWithSnap` | `DefaultPersistenceEffector.scala` `persistEventWithSnapshot`（L242–262）, `persistEventsWithSnapshot`（L264–297） | イベント永続化完了後に `shouldTakeSnapshot` を評価し `handleSnapshotSave` へ遷移 |
| `OpPersistSnapshotForce` / `OpPersistSnapshotCriteria` | `DefaultPersistenceEffector.scala` `persistSnapshot`（L223–240） | イベント永続化なしで `force \|\| snapshotCriteria` を評価。`sequenceNumbers` を進めない（同一 `seqNr` 再保存・条件未達スキップを含む） |
| `shouldTakeSnapshot` | `library/src/main/scala/com/github/j5ik2o/pekko/persistence/effector/internal/scalaimpl/SnapshotHelper.scala` `shouldTakeSnapshot`（L36–60）、`library/src/main/scala/com/github/j5ik2o/pekko/persistence/effector/scaladsl/SnapshotCriteria.scala` `CountBased.shouldTakeSnapshot`（L47–54） | `force` 優先、そうでなければ `sequenceNumber % every == 0`（`seqNr == 0` を含む） |
| `handleSnapshotSave` / `WaitingSnapshot` | `DefaultPersistenceEffector.scala` `handleSnapshotSave`（L183–197） | `PersistSnapshot` 送信 → `unwrapPersistedSnapshot` 待機 → `retentionCriteria` ありなら `deleteOldSnapshots` |
| `calcMaxDeleteSeqNr` | `library/src/main/scala/com/github/j5ik2o/pekko/persistence/effector/internal/scalaimpl/RetentionHelper.scala` `calculateMaxSequenceNumberToDelete`（L26–57）、`library/src/main/scala/com/github/j5ik2o/pekko/persistence/effector/scaladsl/RetentionCriteria.scala` `snapshotEvery`（L37–45） | `latestSnapshotSeqNr = cur - (cur % E)` → `oldestKept = latest - E * (K - 1)` → `maxDel = oldestKept - E`（`<= 0` なら `0`） |
| `WaitingDeleteSnapshots` / `parentReceiveSnapshotSucceeded` | `DefaultPersistenceEffector.scala` `deleteOldSnapshots`（L131–151） | `maxSequenceNumberToDelete > 0` のときのみ `DeleteSnapshots` を送信 |
| `storeSnapshotSucceed` / `storeSnapshotFail` | `library/src/main/scala/com/github/j5ik2o/pekko/persistence/effector/internal/scalaimpl/PersistenceStoreActor.scala` `receiveCommand` `PersistSnapshot`（L127–133）, `waitForSaveSnapshot`（L182–201） | `saveSnapshot` 実行と `SaveSnapshotSuccess` / `SaveSnapshotFailure` 返信 |
| `storeDeleteSnapshotsSucceed` / `storeDeleteSnapshotsFail` | `PersistenceStoreActor.scala` `receiveCommand` `DeleteSnapshots`（L134–140）, `waitForDeleteSnapshots`（L162–180） | `deleteSnapshots(SnapshotSelectionCriteria(maxSequenceNr = ...))` のみ実行（`deleteMessages` は呼ばない） |
| `storePersistSucceed` / `storePersistFail` | `PersistenceStoreActor.scala` `receiveCommand` `PersistSingleEvent` / `PersistMultipleEvents`（L103–126）, `onPersistFailure` / `onPersistRejected` / `replyFailure`（L145–160） | 失敗・拒否時は `PersistEventsFailure` を返信してストア停止 |
| `computeRecovery` / `storeRecoverDone` | `PersistenceStoreActor.scala` `receiveRecover`（L80–99） | 最新 `SnapshotOffer` を起点に後続イベントを `applyEvent` で再生し `RecoveryDone(state, lastSequenceNr)` を送信 |
| `parentReceiveRecoveryDone` | `library/src/main/scala/com/github/j5ik2o/pekko/persistence/effector/scaladsl/PersistenceEffector.scala` `buildPersisted` / `awaitRecovery`（L310–377） | `RecoveryCompletedInternal(state, sequenceNr)` 受理で `DefaultPersistenceEffector(..., sequenceNr)` を構築し `unstashAll` |
| `parentReceiveSnapshotFailed` / `parentReceiveDeleteSnapshotsFailed` | `PersistenceEffector.scala` `adapter`（L333–343、特に L338–339, L341–342） | `PersistSnapshotFailed` / `DeleteSnapshotsFailed` 受信時に `IllegalStateException` を送出して親を失敗させる |
| `failParent` / `parentReceiveEventsFailure` / `parentReceiveTerminated` | `DefaultPersistenceEffector.scala` `waitForMessage`（L99–101）, `failStore`（L306–317）, `failOnStoreStopped` / `onStoreStopped`（L324–360） | `ctx.unwatch(persistenceRef)`、stash 破棄、`PersistenceStoreException` / `PersistenceStoreStoppedException` 送出 |

### 対応しない抽象化とその理由

| 要素 | 方向 | 理由 |
| :-- | :-- | :-- |
| `OverDeleteSnapshots` 他 7 種のミュータント | モデルのみ（本番にない） | 主要 6 不変条件が恒真でないことを実証するための負の対照 |
| `periodicSnapshotsTaken`, `resavedSameSeqNrCount`, `snapshotOnlySkippedCount`, `nextOpId`, `completedOps`, `discardedOps`, `restarts`, `lastAction`, `bookkeeping`, `w*` | モデルのみ（本番にない） | リテンション境界検査・再保存観測・モデル自己検査・到達性計測のための補助状態 |
| `SnapshotCriteria.EventBased` / `Combined` の任意述語、および `RetentionCriteria.Default`（未設定） | 本番のみ（モデルにない） | 本モデルは `CountBased(SNAPSHOT_EVERY)` と `RetentionCriteria.snapshotEvery(SNAPSHOT_EVERY, KEEP_N_SNAPSHOTS)` を対象とする。`RetentionCriteria.Default` は常に `0L` を返して削除をスキップするため自明に安全であり、単体テスト（`RetentionHelperSpec`）で担保する |
| 呼び出し側が意図的に不整合な `snapshot` 値（`applyEvent` の結果と一致しない任意値）を `persistSnapshot(snapshot, force = true)` へ渡す誤用 | 本番のみ（モデルにない） | `DefaultPersistenceEffector` はユーザー状態 `S` の意味的妥当性を検査しない（型パラメータ `S` に対して多相）。本モデルは正当な呼び出し側が現在状態 `parentState` を渡す前提で `DefaultPersistenceEffector` と `PersistenceStoreActor` の整合性を検証する（不整合値の混入影響は `StaleForceSnapshot` ミュータントで検出可能であることを確認済み） |
| `PersistenceMode.Ephemeral`（`InMemoryEffector`）・`PersistenceMode.Deferred`（`DeferredEffector`） | 本番のみ（モデルにない） | 非同期ストアアクター・Pekko Persistence リカバリを持たないため対象外 |
| `BackoffConfig`（`BackoffSupervisor`）の再起動遅延・`replay-batch-size` ウィンドウ分割再生 | 本番のみ（モデルにない） | 遅延タイマーは `restartParent` として時刻抽象化。ウィンドウ分割再生の実装固有挙動は `WindowedReplayRecoverySpec` で担保する |
| `PersistenceStoreActor` 内の `waitForSaveSnapshot` / `waitForDeleteSnapshots` の子側 `stash()` 競合 | 本番のみ（モデルにない） | 親側 `DefaultPersistenceEffector` の `waitForMessage` により単一インフライト（`inFlightOps <= 1`）が保たれるため、正常系では子側へ後続要求が重ならない |

---

## (d) 検査範囲の上限と限界・除外範囲

### 検査範囲の上限

| パラメータ | 値（`ci-runs.txt`） | 備考 |
| :-- | :-- | :-- |
| エンティティ数（`persistenceId`） | 1 | 単一親アクター＋単一子 `PersistenceStoreActor` |
| 操作投入上限（`MAX_OPS`） | 8 | 5 種の `OpKind`（単発・スナップショット付き単発・4 イベントバッチ・`force=true` 単独・`force=false` 単独）の任意組合せ |
| 再起動上限（`MAX_RESTARTS`） | 2 | 親失敗後のスーパーバイザ再起動を最大 2 回まで探索 |
| スナップショット／保持設定 | `retentionRecoveryProd`: `SNAPSHOT_EVERY = 2, KEEP_N_SNAPSHOTS = 1`<br>`retentionRecoveryKeep2`: `SNAPSHOT_EVERY = 2, KEEP_N_SNAPSHOTS = 2` | 非倍数 `seqNr`・保持数 1 と 2 の両方・削除境界を少ない手数で探索するための縮小定数 |
| `retentionRecoveryProd` | `--max-samples 20000 --max-steps 50 --seed 0x7` | 実測トレース長 `max=32, min=9, average=17.03` |
| `retentionRecoveryKeep2` | `--max-samples 10000 --max-steps 50 --seed 0x7` | 実測トレース長 `max=30, min=9, average=17.01` |
| ミュータント 7 本 | `--max-samples 20000 --max-steps 50 --seed 0x7` | いずれも 26〜794ms で `[violation]`（`[State 1]` あり、exit 1）に到達 |
| `quint test` | `--seed 0x7 --max-samples 10000` | 全 9 モジュール 14 テスト |

### 限界と除外範囲

- **乱択検査であり網羅証明ではない**: `quint run` は固定シードによる乱択探索であり、`quint verify`（Apalache による網羅モデル検査）は実行していない。違反 0 は「検査した範囲で反例が見つからなかった」ことを示す。
- **未検証事項と担保先**:
  1. **スナップショットストア・ジャーナル実装固有の障害**（LevelDB / RDBMS / DynamoDB の部分書き込み・同一 `seqNr` に対するタイムスタンプ順のプラグイン差異・ネットワーク分断）はモデル外であり、統合テスト（`sbt testFull`）で担保する。
  2. **Pekko 内部のリカバリ失敗再試行・`RecoveryFailure` 処理・スナップショット破損時のフォールバック**はモデル化していない。
  3. **有限 `stashSize` 上限超過（`StashOverflowException`）**はモデル外（既定値 `Int.MaxValue` 前提）。
  4. **実装と仕様の自動照合**は行っていない。本番 Scala コードの挙動は `RetentionHelperSpec`・`SnapshotCriteriaIntegrationSpec`・`PersistenceStoreFailureSpec`・`WindowedReplayRecoverySpec` 等のテストスイートで検証する。

---

## 手元での検証コマンド

リポジトリ直下で既存 CI と同一のコマンドを実行する：

```sh
# 1. Quint 全仕様（specs/effector-core + specs/retention-recovery）一括検査
bash tools/quint-check-specs.sh

# 2. チェックスクリプト自体のユニットテスト（20 件）
python3 -B -m unittest discover -s tools/tests -p 'test_quint_*.py' -v
```
