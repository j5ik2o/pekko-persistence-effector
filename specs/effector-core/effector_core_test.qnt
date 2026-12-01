// pekko-persistence-effector 中核状態機械の決定的シナリオ・到達性・ミュータント検証テスト
//
// tools/quint-check-specs.sh の規約に従い、全テストモジュールの全 run 名を *Test で終える。

module effectorCoreProdTest {
  import effectorCoreTypes.* from "./effector_core"
  import effectorCore(IMPL = Prod).* from "./effector_core"

  // 1. Recovering 中の stash -> 復元完了 -> FIFO 順での unstashAll と永続化
  run recoveryStashFifoAndPersistTest =
    init
      .then(sendCmd(CmdRead))
      .expect(wSendCmd and wStashedDuringRecovery and noWedge and bookkeeping)
      .then(sendCmd(CmdPersistSingle))
      .then(sendCmd(CmdRead))
      .then(storeRecoverDone)
      .expect(wStoreRecoverDone and noWedge)
      .then(parentReceiveRecoveryDone)
      .expect(wParentReceiveRecoveryDone and parentPhase == Ready and stateConsistentWithJournal)
      // stash = [1:Read, 2:PersistSingle, 3:Read] -> 1 を即時完了
      .then(unstashNext)
      .expect(wUnstashNext and completedOrder == List(1) and fifoCommandOrder)
      // 2 を永続化開始
      .then(unstashNext)
      .expect(parentPhase == WaitingEvent and singleInFlightPersist)
      .then(storePersistSucceed)
      .expect(wStorePersistSucceed)
      .then(parentReceiveEventsSucceeded)
      .expect(wParentReceiveEventsSucceeded and completedOrder == List(1, 2) and parentState == 1 and parentSeqNr == 1)
      // 3 を即時完了
      .then(unstashNext)
      .expect(completedOrder == List(1, 2, 3) and parentStash == List() and fifoCommandOrder and stateConsistentWithJournal and bookkeeping)

  // 2. イベント永続化 -> スナップショット保存 -> 古いスナップショット削除のパイプライン + 永続化中の stash
  run snapshotAndRetentionPipelineTest =
    init
      .then(storeRecoverDone)
      .then(parentReceiveRecoveryDone)
      // cmd 1: CmdPersistWithSnapshot (seqNr = 1 -> snapshot 1, maxDel = 0)
      .then(sendCmd(CmdPersistWithSnapshot))
      // WaitingEvent 中に cmd 2 (CmdPersistMulti) を到着させて stash
      .then(sendCmd(CmdPersistMulti))
      .expect(wStashedDuringPersist and singleInFlightPersist)
      .then(storePersistSucceed)
      .then(parentReceiveEventsSucceeded)
      .expect(parentPhase == WaitingSnapshot)
      .then(storeSnapshotSucceed)
      .expect(wStoreSnapshotSucceed and wSnapshotTaken and latestSnapshotSeqNr == 1)
      .then(parentReceiveSnapshotSucceeded)
      .expect(wParentReceiveSnapshotSucceeded and parentPhase == Ready and deletedUpToSeqNr == 0)
      // cmd 2 を unstash: seqNr = 3 -> snapshot 3 -> maxDel = 2 > 0 -> DeleteSnapshots(2)
      .then(unstashNext)
      .expect(parentPhase == WaitingEvent)
      .then(storePersistSucceed)
      .then(parentReceiveEventsSucceeded)
      .expect(parentPhase == WaitingSnapshot)
      .then(storeSnapshotSucceed)
      .expect(latestSnapshotSeqNr == 3)
      .then(parentReceiveSnapshotSucceeded)
      .expect(parentPhase == WaitingDeleteSnapshots)
      .then(storeDeleteSnapshotsSucceed)
      .expect(wStoreDeleteSnapshotsSucceed and wSnapshotDeleted and deletedUpToSeqNr == 2 and retentionSafety)
      .then(parentReceiveDeleteSnapshotsSucceeded)
      .expect(wParentReceiveDeleteSnapshotsSucceeded and parentPhase == Ready and completedOrder == List(1, 2) and stateConsistentWithJournal and retentionSafety and bookkeeping)

  // 3. 永続化失敗（#231）による親の失敗と、再起動後の非空 journal からの復元
  run persistFailureAndRecoveryTest =
    init
      .then(storeRecoverDone)
      .then(parentReceiveRecoveryDone)
      // まず 1 件永続化成功（journalSeqNr = 1, journalState = 1）
      .then(sendCmd(CmdPersistSingle))
      .then(storePersistSucceed)
      .then(parentReceiveEventsSucceeded)
      .expect(journalSeqNr == 1 and parentState == 1)
      // 2 件目で永続化失敗 -> 親が失敗 -> 再起動して復元
      .then(sendCmd(CmdPersistSingle))
      .then(storePersistFail)
      .expect(wStorePersistFail and noWedge)
      .then(parentReceiveEventsFailure)
      .expect(wParentReceiveEventsFailure and parentPhase == ParentFailed and noWedge and bookkeeping)
      .then(restartParent)
      .expect(wRestartParent and parentPhase == Recovering)
      .then(storeRecoverDone)
      .then(parentReceiveRecoveryDone)
      .expect(wRecoveredNonEmptyJournal and parentState == 1 and parentSeqNr == 1 and stateConsistentWithJournal and noWedge and bookkeeping)

  // 4. Ready（アイドル）中および WaitingEvent 中のストア停止（#233）で詰まらず ParentFailed へ遷移
  run storeCrashWhileIdleAndWaitingTest =
    init
      .then(storeRecoverDone)
      .then(parentReceiveRecoveryDone)
      .expect(parentPhase == Ready)
      // アイドル中にストア停止
      .then(storeCrash)
      .expect(wStoreCrash and noWedge)
      .then(parentReceiveTerminated)
      .expect(wParentReceiveTerminated and parentPhase == ParentFailed and noWedge)
      // 再起動後に WaitingEvent 中でストア停止
      .then(restartParent)
      .then(storeRecoverDone)
      .then(parentReceiveRecoveryDone)
      .then(sendCmd(CmdPersistSingle))
      .then(storeCrash)
      .expect(noWedge)
      .then(parentReceiveTerminated)
      .expect(parentPhase == ParentFailed and discardedCount == 1 and noWedge and bookkeeping)

  // 5. スナップショット保存失敗・削除失敗で adapter が親を失敗させる経路
  run snapshotAndDeleteFailurePathsTest =
    init
      .then(storeRecoverDone)
      .then(parentReceiveRecoveryDone)
      // cmd 1: PersistSnapshotFailed
      .then(sendCmd(CmdPersistWithSnapshot))
      .then(storePersistSucceed)
      .then(parentReceiveEventsSucceeded)
      .then(storeSnapshotFail)
      .expect(wStoreSnapshotFail and noWedge)
      .then(parentReceiveSnapshotFailed)
      .expect(wParentReceiveSnapshotFailed and parentPhase == ParentFailed and noWedge)
      // 再起動して cmd 2: seqNr = 1 -> +2 = 3 -> snapshot 成功 -> DeleteSnapshotsFailed
      .then(restartParent)
      .then(storeRecoverDone)
      .then(parentReceiveRecoveryDone)
      .then(sendCmd(CmdPersistMulti))
      .then(storePersistSucceed)
      .then(parentReceiveEventsSucceeded)
      .then(storeSnapshotSucceed)
      .then(parentReceiveSnapshotSucceeded)
      .expect(parentPhase == WaitingDeleteSnapshots)
      .then(storeDeleteSnapshotsFail)
      .expect(wStoreDeleteSnapshotsFail and noWedge)
      .then(parentReceiveDeleteSnapshotsFailed)
      .expect(wParentReceiveDeleteSnapshotsFailed and parentPhase == ParentFailed and noWedge and bookkeeping)

  // 6. 較正用 witness（wNeverOverMaxCmds）が MAX_CMDS 到達後も常に偽であり、5 件目が拒否されることを検証
  run calibrationNeverOverMaxCmdsTest =
    init
      .then(storeRecoverDone)
      .then(parentReceiveRecoveryDone)
      .then(sendCmd(CmdRead))
      .then(sendCmd(CmdRead))
      .then(sendCmd(CmdRead))
      .then(sendCmd(CmdRead))
      .expect(nextCmdId == MAX_CMDS + 1 and not(wNeverOverMaxCmds) and completedOrder == List(1, 2, 3, 4) and bookkeeping)
      .then(sendCmd(CmdRead).fail())
}

// ---- ミュータント検証テスト（各不変条件が恒真でないことを決定的シナリオでも実証） ----

module effectorNoIdleWatchTest {
  import effectorCoreTypes.* from "./effector_core"
  import effectorCore(IMPL = NoIdleWatch).* from "./effector_core"

  run noIdleWatchWedgesOnIdleCrashTest =
    init
      .then(storeRecoverDone)
      .then(parentReceiveRecoveryDone)
      .then(storeCrash)
      .then(parentReceiveTerminated)
      .expect(parentPhase == Ready and storePhase == StoreStopped and not(noWedge))
}

module effectorIgnorePersistFailureTest {
  import effectorCoreTypes.* from "./effector_core"
  import effectorCore(IMPL = IgnorePersistFailure).* from "./effector_core"

  run ignorePersistFailureWedgesTest =
    init
      .then(storeRecoverDone)
      .then(parentReceiveRecoveryDone)
      .then(sendCmd(CmdPersistSingle))
      .then(storePersistFail)
      .then(parentReceiveEventsFailure)
      .expect(parentPhase == WaitingEvent and storePhase == StoreStopped and not(noWedge))
}

module effectorNoStashDuringPersistTest {
  import effectorCoreTypes.* from "./effector_core"
  import effectorCore(IMPL = NoStashDuringPersist).* from "./effector_core"

  run noStashViolatesSingleInFlightTest =
    init
      .then(storeRecoverDone)
      .then(parentReceiveRecoveryDone)
      .then(sendCmd(CmdPersistSingle))
      .then(sendCmd(CmdPersistSingle))
      .expect(inFlightOps == 2 and not(singleInFlightPersist))
}

module effectorBadRecoveryTest {
  import effectorCoreTypes.* from "./effector_core"
  import effectorCore(IMPL = BadRecovery).* from "./effector_core"

  run badRecoveryViolatesStateConsistencyTest =
    init
      .then(storeRecoverDone)
      .then(parentReceiveRecoveryDone)
      .then(sendCmd(CmdPersistSingle))
      .then(storePersistSucceed)
      .then(parentReceiveEventsSucceeded)
      .then(storeCrash)
      .then(parentReceiveTerminated)
      .then(restartParent)
      .then(storeRecoverDone)
      .then(parentReceiveRecoveryDone)
      .expect(parentPhase == Ready and journalState == 1 and parentState == 0 and not(stateConsistentWithJournal))
}

module effectorLifoStashTest {
  import effectorCoreTypes.* from "./effector_core"
  import effectorCore(IMPL = LifoStash).* from "./effector_core"

  run lifoStashViolatesFifoOrderTest =
    init
      .then(sendCmd(CmdRead))
      .then(sendCmd(CmdRead))
      .then(storeRecoverDone)
      .then(parentReceiveRecoveryDone)
      .then(unstashNext)
      .then(unstashNext)
      .expect(completedOrder == List(2, 1) and not(fifoCommandOrder))
}

module effectorOverDeleteSnapshotsTest {
  import effectorCoreTypes.* from "./effector_core"
  import effectorCore(IMPL = OverDeleteSnapshots).* from "./effector_core"

  run overDeleteViolatesRetentionSafetyTest =
    init
      .then(storeRecoverDone)
      .then(parentReceiveRecoveryDone)
      .then(sendCmd(CmdPersistWithSnapshot))
      .then(storePersistSucceed)
      .then(parentReceiveEventsSucceeded)
      .then(storeSnapshotSucceed)
      .then(parentReceiveSnapshotSucceeded)
      .then(storeDeleteSnapshotsSucceed)
      .expect(latestSnapshotSeqNr == 1 and deletedUpToSeqNr == 1 and not(retentionSafety))
}
