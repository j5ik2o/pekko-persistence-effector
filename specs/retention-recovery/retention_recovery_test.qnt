// pekko-persistence-effector スナップショット・リテンション削除・障害リカバリの
// 決定的シナリオ・到達性・ミュータント検証テスト
//
// tools/quint-check-specs.sh の規約に従い、全テストモジュールの全 run 名を *Test で終える。

module retentionRecoveryProdTest {
  import retentionRecoveryTypes.* from "./retention_recovery"
  import retentionRecovery(IMPL = Prod, SNAPSHOT_EVERY = 2, KEEP_N_SNAPSHOTS = 1).* from "./retention_recovery"

  // 1. イベントなし persistSnapshot(force = true / false) の seqNr=0・非倍数・同一 seqNr 再保存・スキップ経路
  run forceSnapshotAtZeroAndSameSeqNrResaveTest =
    init
      .then(storeRecoverDone)
      .then(parentReceiveRecoveryDone)
      // seqNr = 0 で force = true スナップショット保存
      .then(submitOp(OpPersistSnapshotForce))
      .expect(wSubmitOp and parentPhase == WaitingSnapshot and parentSeqNr == 0)
      .then(storeSnapshotSucceed)
      .expect(wStoreSnapshotSucceed and wSnapshotAtSeqZero and snapshots.get(0).writes == 1 and snapshotStateConsistency)
      .then(parentReceiveSnapshotSucceeded)
      .expect(wParentReceiveSnapshotSucceeded and parentPhase == Ready and parentSeqNr == 0)
      // 同一 seqNr = 0 へ再度 force = true で再保存（seqNr は進まず writes == 2）
      .then(submitOp(OpPersistSnapshotForce))
      .then(storeSnapshotSucceed)
      .expect(wForceResavedSameSeqNr and snapshots.get(0).writes == 2 and parentSeqNr == 0 and snapshotStateConsistency)
      .then(parentReceiveSnapshotSucceeded)
      // 1 イベント永続化（seqNr = 1, state = 1）
      .then(submitOp(OpPersistSingle))
      .then(storePersistSucceed)
      .then(parentReceiveEventsSucceeded)
      .expect(parentPhase == Ready and parentSeqNr == 1 and parentState == 1)
      // seqNr = 1（非倍数）で force = false の persistSnapshot -> スキップされて即 Ready
      .then(submitOp(OpPersistSnapshotCriteria))
      .expect(wSnapshotOnlySkipped and parentPhase == Ready and parentSeqNr == 1 and snapshotOnlySkippedCount == 1)
      // seqNr = 1（非倍数）で force = true の persistSnapshot -> 非倍数 seqNr に保存
      .then(submitOp(OpPersistSnapshotForce))
      .then(storeSnapshotSucceed)
      .expect(wSnapshotAtNonMultiple and wMultiSnapshotsKept and snapshots.get(1).state == 1 and snapshots.get(1).writes == 1)
      .then(parentReceiveSnapshotSucceeded)
      // 同一 seqNr = 1 へ再保存
      .then(submitOp(OpPersistSnapshotForce))
      .then(storeSnapshotSucceed)
      .expect(snapshots.get(1).writes == 2 and snapshots.get(1).state == 1 and snapshotStateConsistency and recoverableStateConsistency and bookkeeping)
      .then(parentReceiveSnapshotSucceeded)
      .expect(parentPhase == Ready and parentSeqNr == 1 and parentState == 1 and retentionBoundarySafety and bookkeeping)

  // 2. リテンション削除パイプラインと境界整合（SNAPSHOT_EVERY = 2, KEEP_N_SNAPSHOTS = 1）
  run retentionDeleteAndBoundaryTest =
    init
      .then(storeRecoverDone)
      .then(parentReceiveRecoveryDone)
      // 1 回目: seqNr = 1 (delta=1)
      .then(submitOp(OpPersistSingle))
      .then(storePersistSucceed)
      .then(parentReceiveEventsSucceeded)
      // 2 回目: seqNr = 2 (delta=2, state=3) -> 定期スナップショット 2 保存、maxDel = 0
      .then(submitOp(OpPersistWithSnap))
      .then(storePersistSucceed)
      .then(parentReceiveEventsSucceeded)
      .expect(parentPhase == WaitingSnapshot)
      .then(storeSnapshotSucceed)
      .then(parentReceiveSnapshotSucceeded)
      .expect(parentPhase == Ready and deletedSnapshotsUpTo == 0 and 2.in(snapshots.keys()))
      // 3 回目: 4 イベントバッチ -> seqNr = 6, state = 9 -> スナップショット 6 -> maxDel = 4 -> DeleteSnapshots(4)
      .then(submitOp(OpPersistMultiWithSnap))
      .then(storePersistSucceed)
      .then(parentReceiveEventsSucceeded)
      .expect(parentPhase == WaitingSnapshot)
      .then(storeSnapshotSucceed)
      .then(parentReceiveSnapshotSucceeded)
      .expect(parentPhase == WaitingDeleteSnapshots and storeReqDeleteUpTo == 4)
      .then(storeDeleteSnapshotsSucceed)
      .expect(wStoreDeleteSnapshotsSucceed and wRetentionDeleted and deletedSnapshotsUpTo == 4 and not(2.in(snapshots.keys())) and 6.in(snapshots.keys()) and retentionBoundarySafety and eventRetentionSafety)
      .then(parentReceiveDeleteSnapshotsSucceeded)
      .expect(wParentReceiveDeleteSnapshotsSucceeded and parentPhase == Ready and parentState == 9 and parentSeqNr == 6 and recoverableStateConsistency and bookkeeping)

  // 3. スナップショット + 後続イベントがある状態でのクラッシュ・再起動リカバリ整合
  run recoverFromSnapshotPlusTailEventsTest =
    init
      .then(storeRecoverDone)
      .then(parentReceiveRecoveryDone)
      // seqNr = 1 (state = 1)
      .then(submitOp(OpPersistSingle))
      .then(storePersistSucceed)
      .then(parentReceiveEventsSucceeded)
      // seqNr = 2 (state = 3) + snapshot at 2
      .then(submitOp(OpPersistWithSnap))
      .then(storePersistSucceed)
      .then(parentReceiveEventsSucceeded)
      .then(storeSnapshotSucceed)
      .then(parentReceiveSnapshotSucceeded)
      // seqNr = 3 (state = 4, スナップショットなし)
      .then(submitOp(OpPersistSingle))
      .then(storePersistSucceed)
      .then(parentReceiveEventsSucceeded)
      .expect(parentSeqNr == 3 and parentState == 4 and 2.in(snapshots.keys()))
      // ストア停止 -> 親失敗 -> 再起動 -> SnapshotOffer(2, state=3) + event(3, +1) = state 4
      .then(storeCrash)
      .expect(wStoreCrash and noWedgeOnFailure)
      .then(parentReceiveTerminated)
      .expect(wParentReceiveTerminated and parentPhase == ParentFailed and inFlightCleanupOnFailure)
      .then(restartParent)
      .expect(wRestartParent and parentPhase == Recovering)
      .then(storeRecoverDone)
      .then(parentReceiveRecoveryDone)
      .expect(wRecoveredFromSnapPlusTail and parentPhase == Ready and parentState == 4 and parentSeqNr == 3 and recoverableStateConsistency and bookkeeping)

  // 4. イベント永続化失敗時の先行インクリメント破棄と再起動復元
  run optimisticSeqNrRollbackOnPersistFailureTest =
    init
      .then(storeRecoverDone)
      .then(parentReceiveRecoveryDone)
      .then(submitOp(OpPersistSingle))
      .then(storePersistSucceed)
      .then(parentReceiveEventsSucceeded)
      .expect(parentSeqNr == 1 and parentState == 1)
      // 2 件目送信で parentSeqNr は先行して 2 になるが永続化失敗
      .then(submitOp(OpPersistSingle))
      .expect(parentPhase == WaitingEvent and parentSeqNr == 2)
      .then(storePersistFail)
      .expect(wStorePersistFail and noWedgeOnFailure)
      .then(parentReceiveEventsFailure)
      .expect(wParentReceiveEventsFailure and parentPhase == ParentFailed and inFlightCleanupOnFailure)
      .then(restartParent)
      .then(storeRecoverDone)
      .then(parentReceiveRecoveryDone)
      // 再起動後は永続済み seqNr = 1, state = 1 に厳密復元
      .expect(parentPhase == Ready and parentSeqNr == 1 and parentState == 1 and recoverableStateConsistency and bookkeeping)

  // 5. スナップショット保存失敗・削除失敗時の親失敗と永続データ保護
  run snapshotAndDeleteFailurePathsTest =
    init
      .then(storeRecoverDone)
      .then(parentReceiveRecoveryDone)
      // 4 イベント永続化成功後、スナップショット保存が失敗 -> イベント 4 件はジャーナルに残存
      .then(submitOp(OpPersistMultiWithSnap))
      .then(storePersistSucceed)
      .then(parentReceiveEventsSucceeded)
      .expect(parentPhase == WaitingSnapshot)
      .then(storeSnapshotFail)
      .expect(wStoreSnapshotFail and noWedgeOnFailure)
      .then(parentReceiveSnapshotFailed)
      .expect(wParentReceiveSnapshotFailed and parentPhase == ParentFailed and inFlightCleanupOnFailure)
      // 再起動で 4 イベント分 (state = 6, seqNr = 4) を復元
      .then(restartParent)
      .then(storeRecoverDone)
      .then(parentReceiveRecoveryDone)
      .expect(parentSeqNr == 4 and parentState == 6 and recoverableStateConsistency)
      // seqNr = 4 で force スナップショット成功 -> maxDel = 2 -> DeleteSnapshots 失敗
      .then(submitOp(OpPersistSnapshotForce))
      .then(storeSnapshotSucceed)
      .then(parentReceiveSnapshotSucceeded)
      .expect(parentPhase == WaitingDeleteSnapshots and storeReqDeleteUpTo == 2)
      .then(storeDeleteSnapshotsFail)
      .expect(wStoreDeleteSnapshotsFail and noWedgeOnFailure)
      .then(parentReceiveDeleteSnapshotsFailed)
      .expect(wParentReceiveDeleteSnapshotsFailed and parentPhase == ParentFailed and 4.in(snapshots.keys()) and inFlightCleanupOnFailure and bookkeeping)

  // 6. stash/unstash と較正用 witness（wNeverOverMaxOps）の不達検証
  run stashUnstashAndCalibrationTest =
    init
      .then(submitOp(OpPersistSingle))
      .then(submitOp(OpPersistSnapshotCriteria))
      .then(storeRecoverDone)
      .then(parentReceiveRecoveryDone)
      .then(unstashNext)
      .expect(wUnstashNext and parentPhase == WaitingEvent)
      .then(storePersistSucceed)
      .then(parentReceiveEventsSucceeded)
      // op 2 (OpPersistSnapshotCriteria at seqNr=1) はスキップ完了
      .then(unstashNext)
      .expect(parentPhase == Ready and wSnapshotOnlySkipped and completedOps == 2)
      // 残り 6 件（計 MAX_OPS = 8 件）をスキップ完了させて上限到達を確認
      .then(submitOp(OpPersistSnapshotCriteria))
      .then(submitOp(OpPersistSnapshotCriteria))
      .then(submitOp(OpPersistSnapshotCriteria))
      .then(submitOp(OpPersistSnapshotCriteria))
      .then(submitOp(OpPersistSnapshotCriteria))
      .then(submitOp(OpPersistSnapshotCriteria))
      .expect(nextOpId == MAX_OPS + 1 and not(wNeverOverMaxOps) and completedOps == 8 and bookkeeping)
      .then(submitOp(OpPersistSnapshotCriteria).fail())
}

// ---- KEEP_N_SNAPSHOTS = 2 の保持数境界シナリオ検証 ----

module retentionRecoveryKeep2Test {
  import retentionRecoveryTypes.* from "./retention_recovery"
  import retentionRecovery(IMPL = Prod, SNAPSHOT_EVERY = 2, KEEP_N_SNAPSHOTS = 2).* from "./retention_recovery"

  // SNAPSHOT_EVERY = 2, KEEP_N_SNAPSHOTS = 2:
  //   seqNr = 2 -> maxDel = 0 (保持 {2})
  //   seqNr = 4 -> maxDel = 0 (保持 {2, 4})
  //   seqNr = 6 -> maxDel = 2 (2 を削除し {4, 6} の 2 個を保持)
  //   seqNr = 7 + force = true -> maxDel = 2 ({4, 6, 7} を保持)
  run keepTwoPeriodicSnapshotsBoundaryTest =
    init
      .then(storeRecoverDone)
      .then(parentReceiveRecoveryDone)
      // seqNr = 2 (snap at 2)
      .then(submitOp(OpPersistSingle))
      .then(storePersistSucceed)
      .then(parentReceiveEventsSucceeded)
      .then(submitOp(OpPersistWithSnap))
      .then(storePersistSucceed)
      .then(parentReceiveEventsSucceeded)
      .then(storeSnapshotSucceed)
      .then(parentReceiveSnapshotSucceeded)
      .expect(parentPhase == Ready and deletedSnapshotsUpTo == 0 and snapshots.keys() == Set(2))
      // seqNr = 4 (snap at 4, maxDel まだ 0 -> {2, 4} を保持)
      .then(submitOp(OpPersistSingle))
      .then(storePersistSucceed)
      .then(parentReceiveEventsSucceeded)
      .then(submitOp(OpPersistWithSnap))
      .then(storePersistSucceed)
      .then(parentReceiveEventsSucceeded)
      .then(storeSnapshotSucceed)
      .then(parentReceiveSnapshotSucceeded)
      .expect(parentPhase == Ready and deletedSnapshotsUpTo == 0 and snapshots.keys() == Set(2, 4) and retentionBoundarySafety)
      // seqNr = 6 (snap at 6, maxDel = 2 -> 2 を削除し {4, 6} を保持)
      .then(submitOp(OpPersistSingle))
      .then(storePersistSucceed)
      .then(parentReceiveEventsSucceeded)
      .then(submitOp(OpPersistWithSnap))
      .then(storePersistSucceed)
      .then(parentReceiveEventsSucceeded)
      .then(storeSnapshotSucceed)
      .then(parentReceiveSnapshotSucceeded)
      .expect(parentPhase == WaitingDeleteSnapshots and storeReqDeleteUpTo == 2)
      .then(storeDeleteSnapshotsSucceed)
      .then(parentReceiveDeleteSnapshotsSucceeded)
      .expect(parentPhase == Ready and deletedSnapshotsUpTo == 2 and snapshots.keys() == Set(4, 6) and retentionBoundarySafety)
      // seqNr = 7 + force = true 再保存 -> maxDel = 2、{4, 6, 7} を保持
      .then(submitOp(OpPersistSingle))
      .then(storePersistSucceed)
      .then(parentReceiveEventsSucceeded)
      .then(submitOp(OpPersistSnapshotForce))
      .then(storeSnapshotSucceed)
      .then(parentReceiveSnapshotSucceeded)
      .expect(parentPhase == WaitingDeleteSnapshots and storeReqDeleteUpTo == 2)
      .then(storeDeleteSnapshotsSucceed)
      .then(parentReceiveDeleteSnapshotsSucceeded)
      .expect(parentPhase == Ready and snapshots.keys() == Set(4, 6, 7) and retentionBoundarySafety and snapshotStateConsistency and recoverableStateConsistency and bookkeeping)
}

// ---- ミュータント検証テスト（全 7 ミュータントで対応する不変条件違反を決定的にも実証） ----

module retentionOverDeleteTest {
  import retentionRecoveryTypes.* from "./retention_recovery"
  import retentionRecovery(IMPL = OverDeleteSnapshots, SNAPSHOT_EVERY = 2, KEEP_N_SNAPSHOTS = 1).* from "./retention_recovery"

  run overDeleteViolatesRetentionBoundaryTest =
    init
      .then(storeRecoverDone)
      .then(parentReceiveRecoveryDone)
      .then(submitOp(OpPersistSingle))
      .then(storePersistSucceed)
      .then(parentReceiveEventsSucceeded)
      .then(submitOp(OpPersistWithSnap))
      .then(storePersistSucceed)
      .then(parentReceiveEventsSucceeded)
      .then(storeSnapshotSucceed)
      .then(parentReceiveSnapshotSucceeded)
      .expect(parentPhase == WaitingDeleteSnapshots and storeReqDeleteUpTo == 2)
      .then(storeDeleteSnapshotsSucceed)
      .expect(deletedSnapshotsUpTo == 2 and snapshots.keys() == Set() and not(retentionBoundarySafety))
}

module retentionDeleteEventsOnRetentionTest {
  import retentionRecoveryTypes.* from "./retention_recovery"
  import retentionRecovery(IMPL = DeleteEventsOnRetention, SNAPSHOT_EVERY = 2, KEEP_N_SNAPSHOTS = 1).* from "./retention_recovery"

  run deleteEventsViolatesEventRetentionTest =
    init
      .then(storeRecoverDone)
      .then(parentReceiveRecoveryDone)
      .then(submitOp(OpPersistMultiWithSnap))
      .then(storePersistSucceed)
      .then(parentReceiveEventsSucceeded)
      .then(storeSnapshotSucceed)
      .then(parentReceiveSnapshotSucceeded)
      .then(storeDeleteSnapshotsSucceed)
      .expect(deletedEventsUpTo == 2 and not(eventRetentionSafety))
}

module retentionForceSnapAdvancesSeqNrTest {
  import retentionRecoveryTypes.* from "./retention_recovery"
  import retentionRecovery(IMPL = ForceSnapAdvancesSeqNr, SNAPSHOT_EVERY = 2, KEEP_N_SNAPSHOTS = 1).* from "./retention_recovery"

  run forceSnapAdvanceViolatesSnapshotConsistencyTest =
    init
      .then(storeRecoverDone)
      .then(parentReceiveRecoveryDone)
      .then(submitOp(OpPersistSnapshotForce))
      .then(storeSnapshotSucceed)
      .expect(1.in(snapshots.keys()) and eventHistory.length() == 0 and not(snapshotStateConsistency))
}

module retentionStaleForceSnapshotTest {
  import retentionRecoveryTypes.* from "./retention_recovery"
  import retentionRecovery(IMPL = StaleForceSnapshot, SNAPSHOT_EVERY = 2, KEEP_N_SNAPSHOTS = 1).* from "./retention_recovery"

  run staleForceSnapViolatesSnapshotConsistencyTest =
    init
      .then(storeRecoverDone)
      .then(parentReceiveRecoveryDone)
      .then(submitOp(OpPersistSingle))
      .then(storePersistSucceed)
      .then(parentReceiveEventsSucceeded)
      .then(submitOp(OpPersistSnapshotForce))
      .then(storeSnapshotSucceed)
      .expect(snapshots.get(1).state == 0 and prefixSum(eventHistory, 1) == 1 and not(snapshotStateConsistency))
}

module retentionBadRecoveryReplayTest {
  import retentionRecoveryTypes.* from "./retention_recovery"
  import retentionRecovery(IMPL = BadRecoveryReplay, SNAPSHOT_EVERY = 2, KEEP_N_SNAPSHOTS = 1).* from "./retention_recovery"

  run badRecoveryReplayViolatesRecoverableStateTest =
    init
      .then(storeRecoverDone)
      .then(parentReceiveRecoveryDone)
      // seqNr = 0 にスナップショット保存後、1 イベント永続化 -> SnapshotOffer(0) のみで後続イベントを再生しない
      .then(submitOp(OpPersistSnapshotForce))
      .then(storeSnapshotSucceed)
      .then(parentReceiveSnapshotSucceeded)
      .then(submitOp(OpPersistSingle))
      .then(storePersistSucceed)
      .expect(not(recoverableStateConsistency))
}

module retentionIgnoreCrashInSnapshotTest {
  import retentionRecoveryTypes.* from "./retention_recovery"
  import retentionRecovery(IMPL = IgnoreCrashInSnapshot, SNAPSHOT_EVERY = 2, KEEP_N_SNAPSHOTS = 1).* from "./retention_recovery"

  run ignoreCrashInSnapshotWedgesTest =
    init
      .then(storeRecoverDone)
      .then(parentReceiveRecoveryDone)
      .then(submitOp(OpPersistSnapshotForce))
      .then(storeCrash)
      .then(parentReceiveTerminated)
      .expect(parentPhase == WaitingSnapshot and storePhase == StoreStopped and not(noWedgeOnFailure))
}

module retentionLeakInFlightOnFailureTest {
  import retentionRecoveryTypes.* from "./retention_recovery"
  import retentionRecovery(IMPL = LeakInFlightOnFailure, SNAPSHOT_EVERY = 2, KEEP_N_SNAPSHOTS = 1).* from "./retention_recovery"

  run leakInFlightViolatesCleanupTest =
    init
      .then(storeRecoverDone)
      .then(parentReceiveRecoveryDone)
      .then(submitOp(OpPersistSingle))
      .then(storePersistFail)
      .then(parentReceiveEventsFailure)
      .expect(parentPhase == ParentFailed and hasCurrentOp and not(inFlightCleanupOnFailure))
}
