# `specs/effector-core/` — `pekko-persistence-effector` 中核状態機械 Quint 仕様

`j5ik2o/pekko-persistence-effector` の `PersistenceMode.Persisted` における親アクター（`PersistenceEffector` / `DefaultPersistenceEffector`）と子ストアアクター（`PersistenceStoreActor`）のコマンド処理・永続化・stash・リカバリ・障害停止状態機械をモデル化した Quint 仕様（Quint `0.32.0`）。

- 本番コード基点：`origin/main` `98a4ffc`
- Quint CI 基盤設計：[`docs/design/effector-quint-ci.md`](../../docs/design/effector-quint-ci.md)

## ファイル構成

| ファイル | 役割 |
| :-- | :-- |
| `effector_core.qnt` | 本体モデル（`effectorCoreTypes`, `effectorCore(IMPL)`）と 7 つのインスタンスモジュール（本番 `effectorCoreProd` + ミュータント 6 種） |
| `effector_core_test.qnt` | 7 モジュール計 12 本の決定的シナリオ・全 action / witness 到達性・ミュータント検証テスト |
| `ci-runs.txt` | `tools/quint-check-specs.sh` が実行する `quint run` 一覧（通常仕様 1 本 + ミュータント 6 本） |

---

## (a) 不変条件とミュータント `[violation]` 実証

### 不変条件

| 名前 | 種別 | 定義 | 意味 |
| :-- | :-- | :-- | :-- |
| `noWedge` | 安全性（主要） | `(storePhase == StoreStopped and parentPhase != ParentFailed) implies (terminatedQueued or storeReply == ReplyEventsFailure)` および各待機相（`Recovering` / `WaitingEvent` / `WaitingSnapshot` / `WaitingDeleteSnapshots`）に対応するストア処理・返信・`Terminated` の存在 | ストア停止や永続化失敗後に親アクターが応答待ち・アイドル状態で詰まらない（#231, #233） |
| `singleInFlightPersist` | 安全性（主要） | `inFlightOps <= 1` | ストアへの未完了永続化要求（イベント・スナップショット・削除）は常に高々 1 件 |
| `stateConsistentWithJournal` | 安全性（主要） | `parentPhase == Ready implies (parentState == journalState and parentSeqNr == journalSeqNr)` | `Ready` 状態の親アクターの状態・シーケンス番号は永続 journal と完全一致する（単一実行・復元整合性） |
| `fifoCommandOrder` | 安全性（主要） | `0.to(completedOrder.length() - 2).forall(i => completedOrder[i] < completedOrder[i + 1])` | 完了したコマンドの順序は到着順（FIFO）を保つ（`StashBuffer.unstashAll` の順序保存） |
| `retentionSafety` | 安全性（主要） | `latestSnapshotSeqNr == 0 or deletedUpToSeqNr < latestSnapshotSeqNr` | 保持ポリシーによる古いスナップショット削除が最新スナップショットを削除しない |
| `bookkeeping` | モデル自己検査 | `completedOrder.length() + discardedCount + parentStash.length() + (if (hasCurrentOp) 1 else 0) == nextCmdId - 1` | 送信済み全コマンドの件数保存則（モデルの書き損じ検出用であり、業務不変条件ではない） |

### ミュータントによる恒真でないことの実証（`quint run` / `quint test`）

主要 5 不変条件すべてについて、意図的に壊した 6 つのミュータントモジュールで `quint run` が `[violation]`（`Invariant violated`、反例に `[State 1]` を含む）を捉えることを実証済み。`ci-runs.txt` に `violation` 行として固定する。

| 対象不変条件 | ミュータント（`--main`） | 壊した点 | `quint run` 実測（`--seed 0x7 --max-samples 20000 --max-steps 40`） | `quint test` 実測 |
| :-- | :-- | :-- | :-- | :-- |
| `noWedge` | `effectorNoIdleWatch`（`IMPL = NoIdleWatch`） | `Ready` 中の `Terminated` を無視（#233 修正前相当） | `[violation]`（34ms, `[State 1]` あり, exit 1） | `effectorNoIdleWatchTest::noIdleWatchWedgesOnIdleCrashTest`（1 passing） |
| `noWedge` | `effectorIgnorePersistFailure`（`IMPL = IgnorePersistFailure`） | `WaitingEvent` 中の `PersistEventsFailure` と `Terminated` を無視（#231 修正前相当） | `[violation]`（29ms, `[State 1]` あり, exit 1） | `effectorIgnorePersistFailureTest::ignorePersistFailureWedgesTest`（1 passing） |
| `singleInFlightPersist` | `effectorNoStashDuringPersist`（`IMPL = NoStashDuringPersist`） | `WaitingEvent` 中に到着した永続化コマンドを stash せず 2 件目の永続化を開始 | `[violation]`（30ms, `[State 1]` あり, exit 1） | `effectorNoStashDuringPersistTest::noStashViolatesSingleInFlightTest`（1 passing） |
| `stateConsistentWithJournal` | `effectorBadRecovery`（`IMPL = BadRecovery`） | `parentReceiveRecoveryDone` で復元済み `state` / `seqNr` を捨てて `0` に戻す | `[violation]`（35ms, `[State 1]` あり, exit 1） | `effectorBadRecoveryTest::badRecoveryViolatesStateConsistencyTest`（1 passing） |
| `fifoCommandOrder` | `effectorLifoStash`（`IMPL = LifoStash`） | `unstashNext` が `parentStash` を FIFO ではなく LIFO で排出する | `[violation]`（46ms, `[State 1]` あり, exit 1） | `effectorLifoStashTest::lifoStashViolatesFifoOrderTest`（1 passing） |
| `retentionSafety` | `effectorOverDeleteSnapshots`（`IMPL = OverDeleteSnapshots`） | `calcMaxDeleteSeqNr` が `currentSeqNr` まで削除し最新スナップショットを消す | `[violation]`（208ms, `[State 1]` あり, exit 1） | `effectorOverDeleteSnapshotsTest::overDeleteViolatesRetentionSafetyTest`（1 passing） |

通常仕様（`effectorCoreProd`）の実測（全 6 不変条件を 1 回の `quint run` に集約）：
- `quint run specs/effector-core/effector_core.qnt --main effectorCoreProd --invariants noWedge singleInFlightPersist stateConsistentWithJournal fifoCommandOrder retentionSafety bookkeeping --max-samples 20000 --max-steps 40 --seed 0x7`: `[ok] No violation found (8795ms)`、`Trace length statistics: max=28, min=9, average=15.68`、違反 0 件。
- `quint test` 全 7 モジュール（`effectorCoreProdTest` 6 件 + ミュータント 6 モジュール各 1 件）：計 12 件全 pass。

---

## (b) 全 action / witness 到達性

`step` の全 19 action および重要状態 5 種の witness（計 24 種）について、`quint test`（`effectorCoreProdTest`）と `quint run`（`effectorCoreProd`, `--seed 0x7 --max-samples 20000 --max-steps 40`）の双方で到達性を実証している（全 24 種が 13 回以上到達）。

| witness | 種別 | 到達条件 | `quint test` 実証箇所 | `quint run` 到達数（/ 20,000） |
| :-- | :-- | :-- | :-- | :-- |
| `wSendCmd` | action | `lastAction == ASendCmd` | `recoveryStashFifoAndPersistTest` | 19,698（98.49%） |
| `wUnstashNext` | action | `lastAction == AUnstashNext` | `recoveryStashFifoAndPersistTest` | 6,540（32.70%） |
| `wStoreRecoverDone` | action | `lastAction == AStoreRecoverDone` | `recoveryStashFifoAndPersistTest` | 17,560（87.80%） |
| `wParentReceiveRecoveryDone` | action | `lastAction == AParentReceiveRecoveryDone` | `recoveryStashFifoAndPersistTest` | 15,098（75.49%） |
| `wStorePersistSucceed` | action | `lastAction == AStorePersistSucceed` | `recoveryStashFifoAndPersistTest` | 1,624（8.12%） |
| `wStorePersistFail` | action | `lastAction == AStorePersistFail` | `persistFailureAndRecoveryTest` | 1,688（8.44%） |
| `wParentReceiveEventsSucceeded` | action | `lastAction == AParentReceiveEventsSucceeded` | `recoveryStashFifoAndPersistTest` | 1,223（6.12%） |
| `wParentReceiveEventsFailure` | action | `lastAction == AParentReceiveEventsFailure` | `persistFailureAndRecoveryTest` | 844（4.22%） |
| `wStoreSnapshotSucceed` | action | `lastAction == AStoreSnapshotSucceed` | `snapshotAndRetentionPipelineTest` | 200（1.00%） |
| `wStoreSnapshotFail` | action | `lastAction == AStoreSnapshotFail` | `snapshotAndDeleteFailurePathsTest` | 192（0.96%） |
| `wParentReceiveSnapshotSucceeded` | action | `lastAction == AParentReceiveSnapshotSucceeded` | `snapshotAndRetentionPipelineTest` | 147（0.73%） |
| `wParentReceiveSnapshotFailed` | action | `lastAction == AParentReceiveSnapshotFailed` | `snapshotAndDeleteFailurePathsTest` | 146（0.73%） |
| `wStoreDeleteSnapshotsSucceed` | action | `lastAction == AStoreDeleteSnapshotsSucceed` | `snapshotAndRetentionPipelineTest` | 19（0.10%） |
| `wStoreDeleteSnapshotsFail` | action | `lastAction == AStoreDeleteSnapshotsFail` | `snapshotAndDeleteFailurePathsTest` | 15（0.07%） |
| `wParentReceiveDeleteSnapshotsSucceeded` | action | `lastAction == AParentReceiveDeleteSnapshotsSucceeded` | `snapshotAndRetentionPipelineTest` | 17（0.08%） |
| `wParentReceiveDeleteSnapshotsFailed` | action | `lastAction == AParentReceiveDeleteSnapshotsFailed` | `snapshotAndDeleteFailurePathsTest` | 13（0.07%） |
| `wStoreCrash` | action | `lastAction == AStoreCrash` | `storeCrashWhileIdleAndWaitingTest` | 20,000（100.00%） |
| `wParentReceiveTerminated` | action | `lastAction == AParentReceiveTerminated` | `storeCrashWhileIdleAndWaitingTest` | 20,000（100.00%） |
| `wRestartParent` | action | `lastAction == ARestartParent` | `persistFailureAndRecoveryTest` | 20,000（100.00%） |
| `wStashedDuringRecovery` | 重要状態 | `parentPhase == Recovering and parentStash.length() > 0` | `recoveryStashFifoAndPersistTest` | 18,689（93.44%） |
| `wStashedDuringPersist` | 重要状態 | `parentPhase == WaitingEvent and parentStash.length() > 0` | `snapshotAndRetentionPipelineTest` | 6,106（30.53%） |
| `wSnapshotTaken` | 重要状態 | `latestSnapshotSeqNr > 0` | `snapshotAndRetentionPipelineTest` | 200（1.00%） |
| `wSnapshotDeleted` | 重要状態 | `deletedUpToSeqNr > 0` | `snapshotAndRetentionPipelineTest` | 19（0.10%） |
| `wRecoveredNonEmptyJournal` | 重要状態 | `parentPhase == Ready and restarts > 0 and journalSeqNr > 0` | `persistFailureAndRecoveryTest` | 841（4.21%） |
| `wNeverOverMaxCmds` | 較正用（到達不可） | `nextCmdId > MAX_CMDS + 1` | `calibrationNeverOverMaxCmdsTest` で `not(wNeverOverMaxCmds)` を検証 | 0（0.00%・`ci-runs.txt` には含めない） |

---

## (c) 本番コードとの対応表（基点 `98a4ffc`）

### 状態・アクション・不変条件と本番コードの対応

| モデル要素（`effector_core.qnt`） | 本番コード（ファイル・行番号・メソッド） | 備考 |
| :-- | :-- | :-- |
| `parentPhase = Recovering` | `library/.../scaladsl/PersistenceEffector.scala` `buildPersisted` / `awaitRecovery`（L310–376） | `context.watch(persistenceRef)`（L331）＋ `failOnStoreStopped`（L347）＋ `stashBuffer.stash`（L369） |
| `parentPhase = Ready` | `PersistenceEffector.scala` `onReady(state, effector)`（L366）および `onPersisted` が返すユーザー `Behavior[M]` | コマンド受理可能状態（`failOnStoreStopped` の `BehaviorInterceptor` が継続適用） |
| `parentPhase = WaitingEvent` | `library/.../internal/scalaimpl/DefaultPersistenceEffector.scala` `waitForMessage`（L91–111）、`persistEvent`（L199–209）、`persistEvents`（L211–221）、`persistEventWithSnapshot`（L242–262）、`persistEventsWithSnapshot`（L264–297） | イベント永続化完了待ち。到着コマンドは `stashBuffer.stash`（L108） |
| `parentPhase = WaitingSnapshot` | `DefaultPersistenceEffector.scala` `handleSnapshotSave`（L183–197） | `PersistSnapshot` 送信後に `waitForMessage(unwrapPersistedSnapshot, ...)` で待機 |
| `parentPhase = WaitingDeleteSnapshots` | `DefaultPersistenceEffector.scala` `deleteOldSnapshots`（L131–151） | `DeleteSnapshots` 送信後に `waitForMessage(unwrapDeleteSnapshots, ...)` で待機 |
| `parentPhase = ParentFailed` | `DefaultPersistenceEffector.scala` `failStore`（L306–317）、`PersistenceEffector.scala` `adapter`（L338–342） | `ctx.unwatch(persistenceRef)` して stash を破棄し例外送出 |
| `parentSeqNr` | `DefaultPersistenceEffector.scala` `sequenceNumbers` / `incrementSequenceNumber`（L39–51） | `persistEvent*` 送信時に先行インクリメント、復元時に `initialSequenceNr` で初期化 |
| `parentStash` / `unstashNext` | `PersistenceEffector.scala` L346, L366, L369、`DefaultPersistenceEffector.scala` L105, L108, L256, L258, L291, L293 | `StashBuffer` の FIFO 退避・`unstashAll` 排出 |
| `storePhase = StoreRecovering` / `storeRecoverDone` | `library/.../internal/scalaimpl/PersistenceStoreActor.scala` `receiveRecover`（L80–99） | `SnapshotOffer`・イベント再生後に `RecoveryDone(state, lastSequenceNr)` を送信 |
| `storePhase = StorePersistingEvent` / `storePersistSucceed` | `PersistenceStoreActor.scala` `receiveCommand` `PersistSingleEvent` / `PersistMultipleEvents`（L103–126） | `persist` / `persistAll` 完了後に `PersistSingleEventSucceeded` / `PersistMultipleEventsSucceeded` 返信 |
| `storePersistFail` / `parentReceiveEventsFailure` | `PersistenceStoreActor.scala` `onPersistFailure` / `onPersistRejected` / `replyFailure`（L145–160）、`DefaultPersistenceEffector.scala` L100–101, L113–119 | 失敗返信を送った後ストア停止（#231）、親は `failStore` で例外終了 |
| `storeSnapshotSucceed` / `storeSnapshotFail` | `PersistenceStoreActor.scala` `waitForSaveSnapshot`（L182–201）、`PersistenceEffector.scala` L337–339 | `SaveSnapshotSuccess` / `SaveSnapshotFailure` の返信と `adapter` 処理 |
| `storeDeleteSnapshotsSucceed` / `storeDeleteSnapshotsFail` | `PersistenceStoreActor.scala` `waitForDeleteSnapshots`（L162–180）、`PersistenceEffector.scala` L340–342 | `DeleteSnapshotsSuccess` / `DeleteSnapshotsFailure` の返信と `adapter` 処理 |
| `shouldTakeSnapshot` | `library/.../internal/scalaimpl/SnapshotHelper.scala` `shouldTakeSnapshot`（L36–60） | `SnapshotCriteria.every(SNAPSHOT_EVERY)` 相当 |
| `calcMaxDeleteSeqNr` | `library/.../internal/scalaimpl/RetentionHelper.scala` `calculateMaxSequenceNumberToDelete`（L26–57） | `RetentionCriteria.snapshotEvery(SNAPSHOT_EVERY, KEEP_N_SNAPSHOTS)` の保持計算 |
| `storeCrash` / `parentReceiveTerminated` | `DefaultPersistenceEffector.scala` `failOnStoreStopped` / `onStoreStopped`（L324–360） | 全相で `Terminated(persistenceRef)` を捕捉し `PersistenceStoreStoppedException` を送出（#233） |

### 対応しない抽象化とその理由

| 要素 | 方向 | 理由 |
| :-- | :-- | :-- |
| `NoIdleWatch`, `IgnorePersistFailure`, `NoStashDuringPersist`, `BadRecovery`, `LifoStash`, `OverDeleteSnapshots` | モデルのみ（本番にない） | 主要 5 不変条件が恒真でないことを実証するための負の対照（ミュータント） |
| `nextCmdId`, `completedOrder`, `discardedCount`, `restarts`, `lastAction`, `bookkeeping`, `w*` | モデルのみ（本番にない） | FIFO 順序検査・モデル自己検査・到達性計測のための観測用状態 |
| `PersistenceMode.Ephemeral`（`InMemoryEffector`）および `PersistenceMode.Deferred`（`DeferredEffector`） | 本番のみ（モデルにない） | どちらも子ストアアクター・非同期回復・非同期永続化待ちを持たず同期実行で完了するため、非同期状態機械の競合・ウェッジ対象は `PersistenceMode.Persisted` に集中する |
| `BackoffConfig`（`BackoffSupervisor`）の遅延・再試行タイミング | 本番のみ（モデルにない） | `PersistenceStoreActor.props`（L48–58）は子障害時の再起動遅延を扱う。本モデルでは親の `restartParent` として再起動を時刻抽象化しており、指数バックオフのタイマー計算はモデル外 |
| `stashSize` 上限超過（`StashOverflowException`） | 本番のみ（モデルにない） | 既定値は `Int.MaxValue`（`PersistenceEffector.scala` L190）。有限上限指定時のオーバーフロー例外は単体テストで検証する対象とし、本モデルでは `MAX_CMDS = 4` の範囲で溢れない前提 |
| `MessageConverter` の型変換・`javadsl` ラッパー（`PersistenceEffectorWrapper`） | 本番のみ（モデルにない） | 型アダプタ層であり、状態遷移は `DefaultPersistenceEffector` に委譲される |
| `persistSnapshot` 単独呼び出し（イベントなし） | 本番のみ（モデルにない） | 本番のみの入口であり、特に `persistSnapshot(snapshot, force = true)` はイベント永続化を伴わずに同一シーケンス番号へスナップショットを再保存し得る。本モデルにはこの入口を持たないため、単独呼び出しによる到達状態の増減は未検証であり、挙動は Scala の単体・統合テスト（`sbt testFull`）で担保する |

---

## (d) 検査範囲の上限と限界・除外範囲

### 検査範囲の上限

| パラメータ | 値（`ci-runs.txt`） | 備考 |
| :-- | :-- | :-- |
| エンティティ数（`persistenceId`） | 1 | 単一親アクター＋単一子 `PersistenceStoreActor` の協調 |
| コマンド送信上限（`MAX_CMDS`） | 4 | `CmdRead`, `CmdPersistSingle`, `CmdPersistMulti`, `CmdPersistWithSnapshot` の任意組合せ |
| 再起動上限（`MAX_RESTARTS`） | 2 | 親失敗後のスーパーバイザ再起動を最大 2 回まで探索 |
| スナップショット／保持設定 | `SNAPSHOT_EVERY = 1`, `KEEP_N_SNAPSHOTS = 1` | 少ない手数でスナップショット保存と古いスナップショット削除の両経路を確実に到達させるための縮小定数 |
| `effectorCoreProd`（通常仕様） | `--max-samples 20000 --max-steps 40 --seed 0x7` | 実測トレース長 `max=28, min=9, average=15.68` |
| ミュータント 6 本 | `--max-samples 20000 --max-steps 40 --seed 0x7` | いずれも 29〜208ms で `[violation]`（`[State 1]` あり）に到達 |
| `quint test` | `--seed 0x7 --max-samples 10000` | 全 7 モジュール 12 テスト |

### 限界と除外範囲

- **乱択検査であり網羅証明ではない**: `quint run` は固定シードによる乱択探索であり、`quint verify`（Apalache による網羅モデル検査）は実行していない。違反 0 は「検査した範囲で反例が見つからなかった」ことを示す。
- **除外した事象と担保先**:
  1. **Pekko 内部の `PersistentActor` リカバリ失敗再送・ジャーナル実装固有の異常**: ジャーナル破損やネットワーク分断は `storeCrash` / `storePersistFail` に抽象化しており、具体の LevelDB / DynamoDB 挙動は統合テスト（`sbt testFull`）で担保する。
  2. **複数エンティティ間の干渉・Cluster Sharding のパッシベーション**: 本仕様は `pekko-persistence-effector` 単体の状態機械を対象とし、Cluster Sharding 側のパッシベーション協調は利用側リポジトリ（`pekko-cqrs-es-example/specs/passivation/`）で検証する。
  3. **実装と仕様の自動照合**: Quint CI は仕様の内部整合性・witness 到達性・ミュータント検出を検査する。本番 Scala コードの振る舞いは `sbt testFull` のテストスイートで検証する。

---

## 手元での検証コマンド

```sh
# 1. 型検査
quint typecheck specs/effector-core/effector_core.qnt
quint typecheck specs/effector-core/effector_core_test.qnt

# 2. テスト（全 7 モジュール・12 テスト）
for m in effectorCoreProdTest effectorNoIdleWatchTest effectorIgnorePersistFailureTest effectorNoStashDuringPersistTest effectorBadRecoveryTest effectorLifoStashTest effectorOverDeleteSnapshotsTest; do
  quint test specs/effector-core/effector_core_test.qnt --main "$m" --seed 0x7 --max-samples 10000
done

# 3. 通常仕様 run（全 6 不変条件 + 全 24 到達 witness）
quint run specs/effector-core/effector_core.qnt --main effectorCoreProd \
  --invariants noWedge singleInFlightPersist stateConsistentWithJournal fifoCommandOrder retentionSafety bookkeeping \
  --witnesses wSendCmd wUnstashNext wStoreRecoverDone wParentReceiveRecoveryDone \
    wStorePersistSucceed wStorePersistFail wParentReceiveEventsSucceeded wParentReceiveEventsFailure \
    wStoreSnapshotSucceed wStoreSnapshotFail wParentReceiveSnapshotSucceeded wParentReceiveSnapshotFailed \
    wStoreDeleteSnapshotsSucceed wStoreDeleteSnapshotsFail wParentReceiveDeleteSnapshotsSucceeded wParentReceiveDeleteSnapshotsFailed \
    wStoreCrash wParentReceiveTerminated wRestartParent \
    wStashedDuringRecovery wStashedDuringPersist wSnapshotTaken wSnapshotDeleted wRecoveredNonEmptyJournal \
  --max-samples 20000 --max-steps 40 --seed 0x7 --verbosity=2

# 4. ミュータント [violation] 確認（6 本）
quint run specs/effector-core/effector_core.qnt --main effectorNoIdleWatch --invariant noWedge --max-samples 20000 --max-steps 40 --seed 0x7 --verbosity=2
quint run specs/effector-core/effector_core.qnt --main effectorIgnorePersistFailure --invariant noWedge --max-samples 20000 --max-steps 40 --seed 0x7 --verbosity=2
quint run specs/effector-core/effector_core.qnt --main effectorNoStashDuringPersist --invariant singleInFlightPersist --max-samples 20000 --max-steps 40 --seed 0x7 --verbosity=2
quint run specs/effector-core/effector_core.qnt --main effectorBadRecovery --invariant stateConsistentWithJournal --max-samples 20000 --max-steps 40 --seed 0x7 --verbosity=2
quint run specs/effector-core/effector_core.qnt --main effectorLifoStash --invariant fifoCommandOrder --max-samples 20000 --max-steps 40 --seed 0x7 --verbosity=2
quint run specs/effector-core/effector_core.qnt --main effectorOverDeleteSnapshots --invariant retentionSafety --max-samples 20000 --max-steps 40 --seed 0x7 --verbosity=2
```

CI 組込後（`tools/quint-check-specs.sh` 実装後）はリポジトリ直下で以下 1 コマンドで全項目を検査する：

```sh
bash tools/quint-check-specs.sh
```
