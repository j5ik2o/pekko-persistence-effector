// pekko-persistence-effector 中核状態機械の Quint 仕様
//
// PersistenceMode.Persisted における親アクター（PersistenceEffector / DefaultPersistenceEffector）と
// 子ストアアクター（PersistenceStoreActor）の協調状態機械を表す：
//   - リカバリ（awaitRecovery -> RecoveryCompletedInternal -> unstashAll）
//   - コマンド処理と永続化パイプライン（Ready -> WaitingEvent -> WaitingSnapshot -> WaitingDeleteSnapshots -> Ready）
//   - StashBuffer による FIFO 退避・排出
//   - 永続化失敗（PersistEventsFailure, #231）およびストア停止（failOnStoreStopped / Terminated, #233）による親の失敗と再起動
//
// 本番コードとの対応・抽象化の理由・検査範囲の上限は specs/effector-core/README.md を参照。
//
// 実装バリアント（IMPL）:
//   Prod                 : 本番設計（origin/main 98a4ffc）
//   NoIdleWatch          : ミュータント 1（#233 修正前相当：Ready 中の Terminated を無視）
//   IgnorePersistFailure : ミュータント 2（#231 修正前相当：WaitingEvent 中の失敗・Terminated を無視）
//   NoStashDuringPersist : ミュータント 3（WaitingEvent 中の到着コマンドを stash せず二重永続化）
//   BadRecovery          : ミュータント 4（recoveryDone で復元状態・seqNr を捨てて 0 に戻す）
//   LifoStash            : ミュータント 5（unstashAll を FIFO ではなく LIFO で排出）
//   OverDeleteSnapshots  : ミュータント 6（保持ポリシー計算が最新スナップショットまで削除）

module effectorCoreTypes {
  type Impl =
    | Prod
    | NoIdleWatch
    | IgnorePersistFailure
    | NoStashDuringPersist
    | BadRecovery
    | LifoStash
    | OverDeleteSnapshots

  type ParentPhase =
    | Recovering
    | Ready
    | WaitingEvent
    | WaitingSnapshot
    | WaitingDeleteSnapshots
    | ParentFailed

  type StorePhase =
    | StoreRecovering
    | StoreIdle
    | StorePersistingEvent
    | StoreSavingSnapshot
    | StoreDeletingSnapshots
    | StoreStopped

  type CmdKind =
    | CmdRead
    | CmdPersistSingle
    | CmdPersistMulti
    | CmdPersistWithSnapshot

  type Cmd = {
    id: int,
    kind: CmdKind,
  }

  type PendingOp = {
    cmdId: int,
    eventCount: int,
    withSnapshot: bool,
    targetSeqNr: int,
    targetState: int,
  }

  type StoreReply =
    | ReplyNone
    | ReplyRecoveryDone({ state: int, seqNr: int })
    | ReplyEventsSucceeded({ eventCount: int })
    | ReplyEventsFailure
    | ReplySnapshotSucceeded({ snapshotSeqNr: int })
    | ReplySnapshotFailed
    | ReplyDeleteSnapshotsSucceeded({ deletedUpTo: int })
    | ReplyDeleteSnapshotsFailed

  type Act =
    | AInit
    | ASendCmd
    | AUnstashNext
    | AStoreRecoverDone
    | AParentReceiveRecoveryDone
    | AStorePersistSucceed
    | AStorePersistFail
    | AParentReceiveEventsSucceeded
    | AParentReceiveEventsFailure
    | AStoreSnapshotSucceed
    | AStoreSnapshotFail
    | AParentReceiveSnapshotSucceeded
    | AParentReceiveSnapshotFailed
    | AStoreDeleteSnapshotsSucceed
    | AStoreDeleteSnapshotsFail
    | AParentReceiveDeleteSnapshotsSucceeded
    | AParentReceiveDeleteSnapshotsFailed
    | AStoreCrash
    | AParentReceiveTerminated
    | ARestartParent
}

module effectorCore {
  import effectorCoreTypes.*

  const IMPL: Impl

  pure val MAX_CMDS = 4
  pure val MAX_RESTARTS = 2
  pure val SNAPSHOT_EVERY = 1
  pure val KEEP_N_SNAPSHOTS = 1

  pure val EMPTY_OP: PendingOp = {
    cmdId: 0,
    eventCount: 0,
    withSnapshot: false,
    targetSeqNr: 0,
    targetState: 0,
  }

  // ---- 永続ストレージ（クラッシュ・再起動を越えて残る） ----
  var journalSeqNr: int
  var journalState: int
  var latestSnapshotSeqNr: int
  var deletedUpToSeqNr: int

  // ---- 親アクター（PersistenceEffector / DefaultPersistenceEffector） ----
  var parentPhase: ParentPhase
  var parentState: int
  var parentSeqNr: int
  var parentStash: List[Cmd]
  var hasCurrentOp: bool
  var currentOp: PendingOp

  // ---- 子ストアアクター（PersistenceStoreActor）と通信路 ----
  var storePhase: StorePhase
  var storeReqEventCount: int
  var storeReqSnapshotSeqNr: int
  var storeReqDeleteUpTo: int
  var storeReply: StoreReply
  var terminatedQueued: bool
  var inFlightOps: int

  // ---- 観測用（コマンド採番・完了順・破棄数・再起動数・直前アクション） ----
  var nextCmdId: int
  var completedOrder: List[int]
  var discardedCount: int
  var restarts: int
  var lastAction: Act

  // ---- 純粋関数 ----

  pure def cmdEventCount(k: CmdKind): int = match k {
    | CmdRead => 0
    | CmdPersistSingle => 1
    | CmdPersistMulti => 2
    | CmdPersistWithSnapshot => 1
  }

  pure def cmdWithSnapshot(k: CmdKind): bool = match k {
    | CmdRead => false
    | CmdPersistSingle => false
    | CmdPersistMulti => true
    | CmdPersistWithSnapshot => true
  }

  // SnapshotHelper.shouldTakeSnapshot（SnapshotCriteria.every(SNAPSHOT_EVERY) 相当）
  pure def shouldTakeSnapshot(withSnap: bool, seqNr: int): bool =
    withSnap and seqNr > 0 and (seqNr % SNAPSHOT_EVERY == 0)

  // RetentionHelper.calculateMaxSequenceNumberToDelete
  pure def calcMaxDeleteSeqNr(impl: Impl, currentSeqNr: int): int = {
    if (impl == OverDeleteSnapshots) {
      currentSeqNr
    } else {
      val latestSnap = currentSeqNr - (currentSeqNr % SNAPSHOT_EVERY)
      if (latestSnap < SNAPSHOT_EVERY) {
        0
      } else {
        val oldestKept = latestSnap - (SNAPSHOT_EVERY * (KEEP_N_SNAPSHOTS - 1))
        if (oldestKept <= 0) {
          0
        } else {
          val maxDel = oldestKept - SNAPSHOT_EVERY
          if (maxDel <= 0) 0 else maxDel
        }
      }
    }
  }

  pure def isRecoveryReply(r: StoreReply): bool = match r {
    | ReplyRecoveryDone(_) => true
    | _ => false
  }

  pure def recoveryReplyState(r: StoreReply): int = match r {
    | ReplyRecoveryDone(rd) => rd.state
    | _ => 0
  }

  pure def recoveryReplySeqNr(r: StoreReply): int = match r {
    | ReplyRecoveryDone(rd) => rd.seqNr
    | _ => 0
  }

  pure def isEventsSucceededReply(r: StoreReply): bool = match r {
    | ReplyEventsSucceeded(_) => true
    | _ => false
  }

  pure def isEventReply(r: StoreReply): bool = match r {
    | ReplyEventsSucceeded(_) => true
    | ReplyEventsFailure => true
    | _ => false
  }

  pure def isSnapshotSucceededReply(r: StoreReply): bool = match r {
    | ReplySnapshotSucceeded(_) => true
    | _ => false
  }

  pure def isSnapshotReply(r: StoreReply): bool = match r {
    | ReplySnapshotSucceeded(_) => true
    | ReplySnapshotFailed => true
    | _ => false
  }

  pure def isDeleteSucceededReply(r: StoreReply): bool = match r {
    | ReplyDeleteSnapshotsSucceeded(_) => true
    | _ => false
  }

  pure def isDeleteReply(r: StoreReply): bool = match r {
    | ReplyDeleteSnapshotsSucceeded(_) => true
    | ReplyDeleteSnapshotsFailed => true
    | _ => false
  }

  // ---- 共通ヘルパー action ----

  // Ready 状態でコマンド 1 件を実行開始する（CmdRead は即時完了、永続化コマンドは WaitingEvent へ）
  action executeInReady(cmd: Cmd, nextStash: List[Cmd]): bool = {
    val evCount = cmdEventCount(cmd.kind)
    val withSnap = cmdWithSnapshot(cmd.kind)
    if (evCount == 0) all {
      parentPhase' = Ready,
      parentState' = parentState,
      parentSeqNr' = parentSeqNr,
      parentStash' = nextStash,
      hasCurrentOp' = false,
      currentOp' = EMPTY_OP,
      storePhase' = storePhase,
      storeReqEventCount' = storeReqEventCount,
      storeReqSnapshotSeqNr' = storeReqSnapshotSeqNr,
      storeReqDeleteUpTo' = storeReqDeleteUpTo,
      storeReply' = storeReply,
      terminatedQueued' = terminatedQueued,
      inFlightOps' = inFlightOps,
      completedOrder' = completedOrder.append(cmd.id),
      discardedCount' = discardedCount,
    } else {
      val newSeqNr = parentSeqNr + evCount
      val newState = parentState + evCount
      all {
        parentPhase' = WaitingEvent,
        parentState' = parentState,
        parentSeqNr' = newSeqNr,
        parentStash' = nextStash,
        hasCurrentOp' = true,
        currentOp' = {
          cmdId: cmd.id,
          eventCount: evCount,
          withSnapshot: withSnap,
          targetSeqNr: newSeqNr,
          targetState: newState,
        },
        storePhase' = if (storePhase == StoreIdle) StorePersistingEvent else storePhase,
        storeReqEventCount' = evCount,
        storeReqSnapshotSeqNr' = storeReqSnapshotSeqNr,
        storeReqDeleteUpTo' = storeReqDeleteUpTo,
        storeReply' = storeReply,
        terminatedQueued' = terminatedQueued,
        inFlightOps' = inFlightOps + 1,
        completedOrder' = completedOrder,
        discardedCount' = discardedCount,
      }
    }
  }

  // DefaultPersistenceEffector.failStore: unwatch して stash / 処理中コマンドを破棄し親を失敗させる
  action failParent(stopStore: bool): bool = {
    val lostNow = parentStash.length() + (if (hasCurrentOp) 1 else 0)
    all {
      parentPhase' = ParentFailed,
      parentState' = parentState,
      parentSeqNr' = parentSeqNr,
      parentStash' = List(),
      hasCurrentOp' = false,
      currentOp' = EMPTY_OP,
      storePhase' = if (stopStore) StoreStopped else storePhase,
      storeReqEventCount' = 0,
      storeReqSnapshotSeqNr' = 0,
      storeReqDeleteUpTo' = 0,
      storeReply' = ReplyNone,
      terminatedQueued' = false,
      inFlightOps' = 0,
      completedOrder' = completedOrder,
      discardedCount' = discardedCount + lostNow,
    }
  }

  // ---- 初期状態 ----

  action init = all {
    journalSeqNr' = 0,
    journalState' = 0,
    latestSnapshotSeqNr' = 0,
    deletedUpToSeqNr' = 0,
    parentPhase' = Recovering,
    parentState' = 0,
    parentSeqNr' = 0,
    parentStash' = List(),
    hasCurrentOp' = false,
    currentOp' = EMPTY_OP,
    storePhase' = StoreRecovering,
    storeReqEventCount' = 0,
    storeReqSnapshotSeqNr' = 0,
    storeReqDeleteUpTo' = 0,
    storeReply' = ReplyNone,
    terminatedQueued' = false,
    inFlightOps' = 0,
    nextCmdId' = 1,
    completedOrder' = List(),
    discardedCount' = 0,
    restarts' = 0,
    lastAction' = AInit,
  }

  // ---- 遷移（action） ----

  // 1. 外部からコマンドが親アクターに届く
  action sendCmd(kind: CmdKind): bool = all {
    nextCmdId <= MAX_CMDS,
    parentPhase != ParentFailed,
    val cmd = { id: nextCmdId, kind: kind }
    all {
      nextCmdId' = nextCmdId + 1,
      journalSeqNr' = journalSeqNr,
      journalState' = journalState,
      latestSnapshotSeqNr' = latestSnapshotSeqNr,
      deletedUpToSeqNr' = deletedUpToSeqNr,
      restarts' = restarts,
      lastAction' = ASendCmd,
      if (parentPhase == Ready and parentStash.length() == 0) {
        executeInReady(cmd, parentStash)
      } else if (IMPL == NoStashDuringPersist and parentPhase == WaitingEvent and cmdEventCount(kind) > 0) {
        // ミュータント：WaitingEvent 中なのに stash せず二重永続化を開始
        all {
          parentPhase' = WaitingEvent,
          parentState' = parentState,
          parentSeqNr' = parentSeqNr + cmdEventCount(kind),
          parentStash' = parentStash,
          hasCurrentOp' = hasCurrentOp,
          currentOp' = currentOp,
          storePhase' = storePhase,
          storeReqEventCount' = storeReqEventCount,
          storeReqSnapshotSeqNr' = storeReqSnapshotSeqNr,
          storeReqDeleteUpTo' = storeReqDeleteUpTo,
          storeReply' = storeReply,
          terminatedQueued' = terminatedQueued,
          inFlightOps' = inFlightOps + 1,
          completedOrder' = completedOrder,
          discardedCount' = discardedCount + 1,
        }
      } else {
        // Recovering / Waiting* または unstashAll 待ち：FIFO で stash 末尾へ積む
        all {
          parentPhase' = parentPhase,
          parentState' = parentState,
          parentSeqNr' = parentSeqNr,
          parentStash' = parentStash.append(cmd),
          hasCurrentOp' = hasCurrentOp,
          currentOp' = currentOp,
          storePhase' = storePhase,
          storeReqEventCount' = storeReqEventCount,
          storeReqSnapshotSeqNr' = storeReqSnapshotSeqNr,
          storeReqDeleteUpTo' = storeReqDeleteUpTo,
          storeReply' = storeReply,
          terminatedQueued' = terminatedQueued,
          inFlightOps' = inFlightOps,
          completedOrder' = completedOrder,
          discardedCount' = discardedCount,
        }
      }
    }
  }

  // 2. Ready 状態で stashBuffer.unstashAll により退避済みコマンドを 1 件取り出して実行する
  action unstashNext: bool = all {
    parentPhase == Ready,
    parentStash.length() > 0,
    val n = parentStash.length()
    val cmd = if (IMPL == LifoStash) parentStash[n - 1] else parentStash[0]
    val rest = if (IMPL == LifoStash) parentStash.slice(0, n - 1) else parentStash.slice(1, n)
    all {
      journalSeqNr' = journalSeqNr,
      journalState' = journalState,
      latestSnapshotSeqNr' = latestSnapshotSeqNr,
      deletedUpToSeqNr' = deletedUpToSeqNr,
      nextCmdId' = nextCmdId,
      restarts' = restarts,
      lastAction' = AUnstashNext,
      executeInReady(cmd, rest),
    }
  }

  // 3. PersistenceStoreActor.receiveRecover が RecoveryCompleted を受けて RecoveryDone を送る
  action storeRecoverDone: bool = all {
    storePhase == StoreRecovering,
    storeReply == ReplyNone,
    journalSeqNr' = journalSeqNr,
    journalState' = journalState,
    latestSnapshotSeqNr' = latestSnapshotSeqNr,
    deletedUpToSeqNr' = deletedUpToSeqNr,
    parentPhase' = parentPhase,
    parentState' = parentState,
    parentSeqNr' = parentSeqNr,
    parentStash' = parentStash,
    hasCurrentOp' = hasCurrentOp,
    currentOp' = currentOp,
    storePhase' = StoreIdle,
    storeReqEventCount' = storeReqEventCount,
    storeReqSnapshotSeqNr' = storeReqSnapshotSeqNr,
    storeReqDeleteUpTo' = storeReqDeleteUpTo,
    storeReply' = ReplyRecoveryDone({ state: journalState, seqNr: journalSeqNr }),
    terminatedQueued' = terminatedQueued,
    inFlightOps' = inFlightOps,
    nextCmdId' = nextCmdId,
    completedOrder' = completedOrder,
    discardedCount' = discardedCount,
    restarts' = restarts,
    lastAction' = AStoreRecoverDone,
  }

  // 4. PersistenceEffector.awaitRecovery が RecoveryCompletedInternal を受け取り Ready へ遷移
  action parentReceiveRecoveryDone: bool = all {
    parentPhase == Recovering,
    isRecoveryReply(storeReply),
    journalSeqNr' = journalSeqNr,
    journalState' = journalState,
    latestSnapshotSeqNr' = latestSnapshotSeqNr,
    deletedUpToSeqNr' = deletedUpToSeqNr,
    parentPhase' = Ready,
    parentState' = if (IMPL == BadRecovery) 0 else recoveryReplyState(storeReply),
    parentSeqNr' = if (IMPL == BadRecovery) 0 else recoveryReplySeqNr(storeReply),
    parentStash' = parentStash,
    hasCurrentOp' = false,
    currentOp' = EMPTY_OP,
    storePhase' = storePhase,
    storeReqEventCount' = storeReqEventCount,
    storeReqSnapshotSeqNr' = storeReqSnapshotSeqNr,
    storeReqDeleteUpTo' = storeReqDeleteUpTo,
    storeReply' = ReplyNone,
    terminatedQueued' = terminatedQueued,
    inFlightOps' = inFlightOps,
    nextCmdId' = nextCmdId,
    completedOrder' = completedOrder,
    discardedCount' = discardedCount,
    restarts' = restarts,
    lastAction' = AParentReceiveRecoveryDone,
  }

  // 5. PersistenceStoreActor がイベント永続化に成功し journal を更新して返信
  action storePersistSucceed: bool = all {
    storePhase == StorePersistingEvent,
    storeReply == ReplyNone,
    journalSeqNr' = journalSeqNr + storeReqEventCount,
    journalState' = journalState + storeReqEventCount,
    latestSnapshotSeqNr' = latestSnapshotSeqNr,
    deletedUpToSeqNr' = deletedUpToSeqNr,
    parentPhase' = parentPhase,
    parentState' = parentState,
    parentSeqNr' = parentSeqNr,
    parentStash' = parentStash,
    hasCurrentOp' = hasCurrentOp,
    currentOp' = currentOp,
    storePhase' = StoreIdle,
    storeReqEventCount' = 0,
    storeReqSnapshotSeqNr' = storeReqSnapshotSeqNr,
    storeReqDeleteUpTo' = storeReqDeleteUpTo,
    storeReply' = ReplyEventsSucceeded({ eventCount: storeReqEventCount }),
    terminatedQueued' = terminatedQueued,
    inFlightOps' = if (inFlightOps > 0) inFlightOps - 1 else 0,
    nextCmdId' = nextCmdId,
    completedOrder' = completedOrder,
    discardedCount' = discardedCount,
    restarts' = restarts,
    lastAction' = AStorePersistSucceed,
  }

  // 6. PersistenceStoreActor の onPersistFailure / onPersistRejected：失敗通知を送りストア停止
  action storePersistFail: bool = all {
    storePhase == StorePersistingEvent,
    storeReply == ReplyNone,
    journalSeqNr' = journalSeqNr,
    journalState' = journalState,
    latestSnapshotSeqNr' = latestSnapshotSeqNr,
    deletedUpToSeqNr' = deletedUpToSeqNr,
    parentPhase' = parentPhase,
    parentState' = parentState,
    parentSeqNr' = parentSeqNr,
    parentStash' = parentStash,
    hasCurrentOp' = hasCurrentOp,
    currentOp' = currentOp,
    storePhase' = StoreStopped,
    storeReqEventCount' = 0,
    storeReqSnapshotSeqNr' = 0,
    storeReqDeleteUpTo' = 0,
    storeReply' = ReplyEventsFailure,
    terminatedQueued' = true,
    inFlightOps' = 0,
    nextCmdId' = nextCmdId,
    completedOrder' = completedOrder,
    discardedCount' = discardedCount,
    restarts' = restarts,
    lastAction' = AStorePersistFail,
  }

  // 7. DefaultPersistenceEffector.waitForMessage が PersistEventsSucceeded を受信
  action parentReceiveEventsSucceeded: bool = all {
    parentPhase == WaitingEvent,
    hasCurrentOp,
    isEventsSucceededReply(storeReply),
    val takeSnap = shouldTakeSnapshot(currentOp.withSnapshot, currentOp.targetSeqNr)
    all {
      journalSeqNr' = journalSeqNr,
      journalState' = journalState,
      latestSnapshotSeqNr' = latestSnapshotSeqNr,
      deletedUpToSeqNr' = deletedUpToSeqNr,
      nextCmdId' = nextCmdId,
      restarts' = restarts,
      lastAction' = AParentReceiveEventsSucceeded,
      if (takeSnap) all {
        // handleSnapshotSave -> PersistSnapshot 送信、WaitingSnapshot へ
        parentPhase' = WaitingSnapshot,
        parentState' = parentState,
        parentSeqNr' = parentSeqNr,
        parentStash' = parentStash,
        hasCurrentOp' = true,
        currentOp' = currentOp,
        storePhase' = if (storePhase == StoreIdle) StoreSavingSnapshot else storePhase,
        storeReqEventCount' = storeReqEventCount,
        storeReqSnapshotSeqNr' = currentOp.targetSeqNr,
        storeReqDeleteUpTo' = storeReqDeleteUpTo,
        storeReply' = ReplyNone,
        terminatedQueued' = terminatedQueued,
        inFlightOps' = inFlightOps + 1,
        completedOrder' = completedOrder,
        discardedCount' = discardedCount,
      } else all {
        // onPersisted 完了：親の状態を更新して Ready へ（stash は unstashNext で排出）
        parentPhase' = Ready,
        parentState' = currentOp.targetState,
        parentSeqNr' = parentSeqNr,
        parentStash' = parentStash,
        hasCurrentOp' = false,
        currentOp' = EMPTY_OP,
        storePhase' = storePhase,
        storeReqEventCount' = storeReqEventCount,
        storeReqSnapshotSeqNr' = storeReqSnapshotSeqNr,
        storeReqDeleteUpTo' = storeReqDeleteUpTo,
        storeReply' = ReplyNone,
        terminatedQueued' = terminatedQueued,
        inFlightOps' = inFlightOps,
        completedOrder' = completedOrder.append(currentOp.cmdId),
        discardedCount' = discardedCount,
      }
    }
  }

  // 8. DefaultPersistenceEffector.waitForMessage が PersistEventsFailure を受信
  action parentReceiveEventsFailure: bool = all {
    parentPhase == WaitingEvent,
    storeReply == ReplyEventsFailure,
    journalSeqNr' = journalSeqNr,
    journalState' = journalState,
    latestSnapshotSeqNr' = latestSnapshotSeqNr,
    deletedUpToSeqNr' = deletedUpToSeqNr,
    nextCmdId' = nextCmdId,
    restarts' = restarts,
    lastAction' = AParentReceiveEventsFailure,
    if (IMPL == IgnorePersistFailure) all {
      // ミュータント：失敗通知も Terminated も無視して WaitingEvent に居座る（#231 修正前）
      parentPhase' = parentPhase,
      parentState' = parentState,
      parentSeqNr' = parentSeqNr,
      parentStash' = parentStash,
      hasCurrentOp' = hasCurrentOp,
      currentOp' = currentOp,
      storePhase' = storePhase,
      storeReqEventCount' = storeReqEventCount,
      storeReqSnapshotSeqNr' = storeReqSnapshotSeqNr,
      storeReqDeleteUpTo' = storeReqDeleteUpTo,
      storeReply' = ReplyNone,
      terminatedQueued' = false,
      inFlightOps' = inFlightOps,
      completedOrder' = completedOrder,
      discardedCount' = discardedCount,
    } else {
      failParent(true)
    }
  }

  // 9. PersistenceStoreActor.waitForSaveSnapshot が SaveSnapshotSuccess を受信
  action storeSnapshotSucceed: bool = all {
    storePhase == StoreSavingSnapshot,
    storeReply == ReplyNone,
    journalSeqNr' = journalSeqNr,
    journalState' = journalState,
    latestSnapshotSeqNr' = storeReqSnapshotSeqNr,
    deletedUpToSeqNr' = deletedUpToSeqNr,
    parentPhase' = parentPhase,
    parentState' = parentState,
    parentSeqNr' = parentSeqNr,
    parentStash' = parentStash,
    hasCurrentOp' = hasCurrentOp,
    currentOp' = currentOp,
    storePhase' = StoreIdle,
    storeReqEventCount' = storeReqEventCount,
    storeReqSnapshotSeqNr' = 0,
    storeReqDeleteUpTo' = storeReqDeleteUpTo,
    storeReply' = ReplySnapshotSucceeded({ snapshotSeqNr: storeReqSnapshotSeqNr }),
    terminatedQueued' = terminatedQueued,
    inFlightOps' = if (inFlightOps > 0) inFlightOps - 1 else 0,
    nextCmdId' = nextCmdId,
    completedOrder' = completedOrder,
    discardedCount' = discardedCount,
    restarts' = restarts,
    lastAction' = AStoreSnapshotSucceed,
  }

  // 10. PersistenceStoreActor.waitForSaveSnapshot が SaveSnapshotFailure を受信
  action storeSnapshotFail: bool = all {
    storePhase == StoreSavingSnapshot,
    storeReply == ReplyNone,
    journalSeqNr' = journalSeqNr,
    journalState' = journalState,
    latestSnapshotSeqNr' = latestSnapshotSeqNr,
    deletedUpToSeqNr' = deletedUpToSeqNr,
    parentPhase' = parentPhase,
    parentState' = parentState,
    parentSeqNr' = parentSeqNr,
    parentStash' = parentStash,
    hasCurrentOp' = hasCurrentOp,
    currentOp' = currentOp,
    storePhase' = StoreIdle,
    storeReqEventCount' = storeReqEventCount,
    storeReqSnapshotSeqNr' = 0,
    storeReqDeleteUpTo' = storeReqDeleteUpTo,
    storeReply' = ReplySnapshotFailed,
    terminatedQueued' = terminatedQueued,
    inFlightOps' = if (inFlightOps > 0) inFlightOps - 1 else 0,
    nextCmdId' = nextCmdId,
    completedOrder' = completedOrder,
    discardedCount' = discardedCount,
    restarts' = restarts,
    lastAction' = AStoreSnapshotFail,
  }

  // 11. DefaultPersistenceEffector が PersistSnapshotSucceeded を受信
  action parentReceiveSnapshotSucceeded: bool = all {
    parentPhase == WaitingSnapshot,
    hasCurrentOp,
    isSnapshotSucceededReply(storeReply),
    val maxDel = calcMaxDeleteSeqNr(IMPL, parentSeqNr)
    all {
      journalSeqNr' = journalSeqNr,
      journalState' = journalState,
      latestSnapshotSeqNr' = latestSnapshotSeqNr,
      deletedUpToSeqNr' = deletedUpToSeqNr,
      nextCmdId' = nextCmdId,
      restarts' = restarts,
      lastAction' = AParentReceiveSnapshotSucceeded,
      if (maxDel > 0) all {
        // deleteOldSnapshots -> DeleteSnapshots 送信、WaitingDeleteSnapshots へ
        parentPhase' = WaitingDeleteSnapshots,
        parentState' = parentState,
        parentSeqNr' = parentSeqNr,
        parentStash' = parentStash,
        hasCurrentOp' = true,
        currentOp' = currentOp,
        storePhase' = if (storePhase == StoreIdle) StoreDeletingSnapshots else storePhase,
        storeReqEventCount' = storeReqEventCount,
        storeReqSnapshotSeqNr' = storeReqSnapshotSeqNr,
        storeReqDeleteUpTo' = maxDel,
        storeReply' = ReplyNone,
        terminatedQueued' = terminatedQueued,
        inFlightOps' = inFlightOps + 1,
        completedOrder' = completedOrder,
        discardedCount' = discardedCount,
      } else all {
        parentPhase' = Ready,
        parentState' = currentOp.targetState,
        parentSeqNr' = parentSeqNr,
        parentStash' = parentStash,
        hasCurrentOp' = false,
        currentOp' = EMPTY_OP,
        storePhase' = storePhase,
        storeReqEventCount' = storeReqEventCount,
        storeReqSnapshotSeqNr' = storeReqSnapshotSeqNr,
        storeReqDeleteUpTo' = storeReqDeleteUpTo,
        storeReply' = ReplyNone,
        terminatedQueued' = terminatedQueued,
        inFlightOps' = inFlightOps,
        completedOrder' = completedOrder.append(currentOp.cmdId),
        discardedCount' = discardedCount,
      }
    }
  }

  // 12. adapter が PersistSnapshotFailed で IllegalStateException を送出し親が失敗
  action parentReceiveSnapshotFailed: bool = all {
    parentPhase == WaitingSnapshot,
    storeReply == ReplySnapshotFailed,
    journalSeqNr' = journalSeqNr,
    journalState' = journalState,
    latestSnapshotSeqNr' = latestSnapshotSeqNr,
    deletedUpToSeqNr' = deletedUpToSeqNr,
    nextCmdId' = nextCmdId,
    restarts' = restarts,
    lastAction' = AParentReceiveSnapshotFailed,
    failParent(true),
  }

  // 13. PersistenceStoreActor.waitForDeleteSnapshots が DeleteSnapshotsSuccess を受信
  action storeDeleteSnapshotsSucceed: bool = all {
    storePhase == StoreDeletingSnapshots,
    storeReply == ReplyNone,
    journalSeqNr' = journalSeqNr,
    journalState' = journalState,
    latestSnapshotSeqNr' = latestSnapshotSeqNr,
    deletedUpToSeqNr' = if (storeReqDeleteUpTo > deletedUpToSeqNr) storeReqDeleteUpTo else deletedUpToSeqNr,
    parentPhase' = parentPhase,
    parentState' = parentState,
    parentSeqNr' = parentSeqNr,
    parentStash' = parentStash,
    hasCurrentOp' = hasCurrentOp,
    currentOp' = currentOp,
    storePhase' = StoreIdle,
    storeReqEventCount' = storeReqEventCount,
    storeReqSnapshotSeqNr' = storeReqSnapshotSeqNr,
    storeReqDeleteUpTo' = 0,
    storeReply' = ReplyDeleteSnapshotsSucceeded({ deletedUpTo: storeReqDeleteUpTo }),
    terminatedQueued' = terminatedQueued,
    inFlightOps' = if (inFlightOps > 0) inFlightOps - 1 else 0,
    nextCmdId' = nextCmdId,
    completedOrder' = completedOrder,
    discardedCount' = discardedCount,
    restarts' = restarts,
    lastAction' = AStoreDeleteSnapshotsSucceed,
  }

  // 14. PersistenceStoreActor.waitForDeleteSnapshots が DeleteSnapshotsFailure を受信
  action storeDeleteSnapshotsFail: bool = all {
    storePhase == StoreDeletingSnapshots,
    storeReply == ReplyNone,
    journalSeqNr' = journalSeqNr,
    journalState' = journalState,
    latestSnapshotSeqNr' = latestSnapshotSeqNr,
    deletedUpToSeqNr' = deletedUpToSeqNr,
    parentPhase' = parentPhase,
    parentState' = parentState,
    parentSeqNr' = parentSeqNr,
    parentStash' = parentStash,
    hasCurrentOp' = hasCurrentOp,
    currentOp' = currentOp,
    storePhase' = StoreIdle,
    storeReqEventCount' = storeReqEventCount,
    storeReqSnapshotSeqNr' = storeReqSnapshotSeqNr,
    storeReqDeleteUpTo' = 0,
    storeReply' = ReplyDeleteSnapshotsFailed,
    terminatedQueued' = terminatedQueued,
    inFlightOps' = if (inFlightOps > 0) inFlightOps - 1 else 0,
    nextCmdId' = nextCmdId,
    completedOrder' = completedOrder,
    discardedCount' = discardedCount,
    restarts' = restarts,
    lastAction' = AStoreDeleteSnapshotsFail,
  }

  // 15. DefaultPersistenceEffector が DeleteSnapshotsSucceeded を受信し Ready へ
  action parentReceiveDeleteSnapshotsSucceeded: bool = all {
    parentPhase == WaitingDeleteSnapshots,
    hasCurrentOp,
    isDeleteSucceededReply(storeReply),
    journalSeqNr' = journalSeqNr,
    journalState' = journalState,
    latestSnapshotSeqNr' = latestSnapshotSeqNr,
    deletedUpToSeqNr' = deletedUpToSeqNr,
    parentPhase' = Ready,
    parentState' = currentOp.targetState,
    parentSeqNr' = parentSeqNr,
    parentStash' = parentStash,
    hasCurrentOp' = false,
    currentOp' = EMPTY_OP,
    storePhase' = storePhase,
    storeReqEventCount' = storeReqEventCount,
    storeReqSnapshotSeqNr' = storeReqSnapshotSeqNr,
    storeReqDeleteUpTo' = storeReqDeleteUpTo,
    storeReply' = ReplyNone,
    terminatedQueued' = terminatedQueued,
    inFlightOps' = inFlightOps,
    nextCmdId' = nextCmdId,
    completedOrder' = completedOrder.append(currentOp.cmdId),
    discardedCount' = discardedCount,
    restarts' = restarts,
    lastAction' = AParentReceiveDeleteSnapshotsSucceeded,
  }

  // 16. adapter が DeleteSnapshotsFailed で IllegalStateException を送出し親が失敗
  action parentReceiveDeleteSnapshotsFailed: bool = all {
    parentPhase == WaitingDeleteSnapshots,
    storeReply == ReplyDeleteSnapshotsFailed,
    journalSeqNr' = journalSeqNr,
    journalState' = journalState,
    latestSnapshotSeqNr' = latestSnapshotSeqNr,
    deletedUpToSeqNr' = deletedUpToSeqNr,
    nextCmdId' = nextCmdId,
    restarts' = restarts,
    lastAction' = AParentReceiveDeleteSnapshotsFailed,
    failParent(true),
  }

  // 17. 子ストアアクターが予期せず停止する（RecoveryFailure / 外部停止等）
  action storeCrash: bool = all {
    storePhase != StoreStopped,
    parentPhase != ParentFailed,
    journalSeqNr' = journalSeqNr,
    journalState' = journalState,
    latestSnapshotSeqNr' = latestSnapshotSeqNr,
    deletedUpToSeqNr' = deletedUpToSeqNr,
    parentPhase' = parentPhase,
    parentState' = parentState,
    parentSeqNr' = parentSeqNr,
    parentStash' = parentStash,
    hasCurrentOp' = hasCurrentOp,
    currentOp' = currentOp,
    storePhase' = StoreStopped,
    storeReqEventCount' = 0,
    storeReqSnapshotSeqNr' = 0,
    storeReqDeleteUpTo' = 0,
    storeReply' = storeReply,
    terminatedQueued' = true,
    inFlightOps' = 0,
    nextCmdId' = nextCmdId,
    completedOrder' = completedOrder,
    discardedCount' = discardedCount,
    restarts' = restarts,
    lastAction' = AStoreCrash,
  }

  // 18. DefaultPersistenceEffector.failOnStoreStopped が Terminated(persistenceRef) を受信
  action parentReceiveTerminated: bool = all {
    terminatedQueued,
    parentPhase != ParentFailed,
    journalSeqNr' = journalSeqNr,
    journalState' = journalState,
    latestSnapshotSeqNr' = latestSnapshotSeqNr,
    deletedUpToSeqNr' = deletedUpToSeqNr,
    nextCmdId' = nextCmdId,
    restarts' = restarts,
    lastAction' = AParentReceiveTerminated,
    if ((IMPL == NoIdleWatch and parentPhase == Ready)
        or (IMPL == IgnorePersistFailure and parentPhase == WaitingEvent)) all {
      // ミュータント：Terminated を取りこぼし、親が停止済みストアに対して居座る
      parentPhase' = parentPhase,
      parentState' = parentState,
      parentSeqNr' = parentSeqNr,
      parentStash' = parentStash,
      hasCurrentOp' = hasCurrentOp,
      currentOp' = currentOp,
      storePhase' = storePhase,
      storeReqEventCount' = storeReqEventCount,
      storeReqSnapshotSeqNr' = storeReqSnapshotSeqNr,
      storeReqDeleteUpTo' = storeReqDeleteUpTo,
      storeReply' = storeReply,
      terminatedQueued' = false,
      inFlightOps' = inFlightOps,
      completedOrder' = completedOrder,
      discardedCount' = discardedCount,
    } else {
      failParent(true)
    }
  }

  // 19. スーパーバイザが失敗した親アクターを再起動する（新しい子ストアを spawn し Recovering から再開）
  action restartParent: bool = all {
    parentPhase == ParentFailed,
    restarts < MAX_RESTARTS,
    journalSeqNr' = journalSeqNr,
    journalState' = journalState,
    latestSnapshotSeqNr' = latestSnapshotSeqNr,
    deletedUpToSeqNr' = deletedUpToSeqNr,
    parentPhase' = Recovering,
    parentState' = 0,
    parentSeqNr' = 0,
    parentStash' = List(),
    hasCurrentOp' = false,
    currentOp' = EMPTY_OP,
    storePhase' = StoreRecovering,
    storeReqEventCount' = 0,
    storeReqSnapshotSeqNr' = 0,
    storeReqDeleteUpTo' = 0,
    storeReply' = ReplyNone,
    terminatedQueued' = false,
    inFlightOps' = 0,
    nextCmdId' = nextCmdId,
    completedOrder' = completedOrder,
    discardedCount' = discardedCount,
    restarts' = restarts + 1,
    lastAction' = ARestartParent,
  }

  action step = any {
    nondet kind = oneOf(Set(CmdRead, CmdPersistSingle, CmdPersistMulti, CmdPersistWithSnapshot))
    sendCmd(kind),
    unstashNext,
    storeRecoverDone,
    parentReceiveRecoveryDone,
    storePersistSucceed,
    storePersistFail,
    parentReceiveEventsSucceeded,
    parentReceiveEventsFailure,
    storeSnapshotSucceed,
    storeSnapshotFail,
    parentReceiveSnapshotSucceeded,
    parentReceiveSnapshotFailed,
    storeDeleteSnapshotsSucceed,
    storeDeleteSnapshotsFail,
    parentReceiveDeleteSnapshotsSucceeded,
    parentReceiveDeleteSnapshotsFailed,
    storeCrash,
    parentReceiveTerminated,
    restartParent,
  }

  // ---- 不変条件 ----

  // 1. 停止済みストアへの詰まり（ウェッジ）禁止（#231, #233）
  val noWedge: bool =
    ((storePhase == StoreStopped and parentPhase != ParentFailed)
      implies (terminatedQueued or storeReply == ReplyEventsFailure))
    and
    ((parentPhase == Recovering)
      implies (storePhase == StoreRecovering or isRecoveryReply(storeReply) or terminatedQueued))
    and
    ((parentPhase == WaitingEvent)
      implies (storePhase == StorePersistingEvent or isEventReply(storeReply) or terminatedQueued))
    and
    ((parentPhase == WaitingSnapshot)
      implies (storePhase == StoreSavingSnapshot or isSnapshotReply(storeReply) or terminatedQueued))
    and
    ((parentPhase == WaitingDeleteSnapshots)
      implies (storePhase == StoreDeletingSnapshots or isDeleteReply(storeReply) or terminatedQueued))

  // 2. 単一未完了永続化（同時に 2 件以上の永続化要求が飛ばない）
  val singleInFlightPersist: bool = inFlightOps <= 1

  // 3. Ready 状態の親状態・seqNr と永続 journal の一致
  val stateConsistentWithJournal: bool =
    (parentPhase == Ready) implies (parentState == journalState and parentSeqNr == journalSeqNr)

  // 4. コマンド完了順序の FIFO 保存
  val fifoCommandOrder: bool =
    0.to(completedOrder.length() - 2).forall(i => completedOrder[i] < completedOrder[i + 1])

  // 5. スナップショット保持安全性（最新スナップショットを削除しない）
  val retentionSafety: bool =
    latestSnapshotSeqNr == 0 or deletedUpToSeqNr < latestSnapshotSeqNr

  // 6. モデル自己検査：送信コマンド件数の保存則
  val bookkeeping: bool =
    completedOrder.length() + discardedCount + parentStash.length() + (if (hasCurrentOp) 1 else 0) == nextCmdId - 1

  // ---- 到達性 witness（全 action + 重要状態） ----

  val wSendCmd: bool = lastAction == ASendCmd
  val wUnstashNext: bool = lastAction == AUnstashNext
  val wStoreRecoverDone: bool = lastAction == AStoreRecoverDone
  val wParentReceiveRecoveryDone: bool = lastAction == AParentReceiveRecoveryDone
  val wStorePersistSucceed: bool = lastAction == AStorePersistSucceed
  val wStorePersistFail: bool = lastAction == AStorePersistFail
  val wParentReceiveEventsSucceeded: bool = lastAction == AParentReceiveEventsSucceeded
  val wParentReceiveEventsFailure: bool = lastAction == AParentReceiveEventsFailure
  val wStoreSnapshotSucceed: bool = lastAction == AStoreSnapshotSucceed
  val wStoreSnapshotFail: bool = lastAction == AStoreSnapshotFail
  val wParentReceiveSnapshotSucceeded: bool = lastAction == AParentReceiveSnapshotSucceeded
  val wParentReceiveSnapshotFailed: bool = lastAction == AParentReceiveSnapshotFailed
  val wStoreDeleteSnapshotsSucceed: bool = lastAction == AStoreDeleteSnapshotsSucceed
  val wStoreDeleteSnapshotsFail: bool = lastAction == AStoreDeleteSnapshotsFail
  val wParentReceiveDeleteSnapshotsSucceeded: bool = lastAction == AParentReceiveDeleteSnapshotsSucceeded
  val wParentReceiveDeleteSnapshotsFailed: bool = lastAction == AParentReceiveDeleteSnapshotsFailed
  val wStoreCrash: bool = lastAction == AStoreCrash
  val wParentReceiveTerminated: bool = lastAction == AParentReceiveTerminated
  val wRestartParent: bool = lastAction == ARestartParent

  // 重要状態 witness
  val wStashedDuringRecovery: bool = parentPhase == Recovering and parentStash.length() > 0
  val wStashedDuringPersist: bool = parentPhase == WaitingEvent and parentStash.length() > 0
  val wSnapshotTaken: bool = latestSnapshotSeqNr > 0
  val wSnapshotDeleted: bool = deletedUpToSeqNr > 0
  val wRecoveredNonEmptyJournal: bool = parentPhase == Ready and restarts > 0 and journalSeqNr > 0

  // 較正用（到達不可であるべき witness：ci-runs.txt には含めず *_test.qnt で false を確認）
  val wNeverOverMaxCmds: bool = nextCmdId > MAX_CMDS + 1
}

// ---- インスタンスモジュール ----

module effectorCoreProd {
  import effectorCoreTypes.*
  import effectorCore(IMPL = Prod).*
}

module effectorNoIdleWatch {
  import effectorCoreTypes.*
  import effectorCore(IMPL = NoIdleWatch).*
}

module effectorIgnorePersistFailure {
  import effectorCoreTypes.*
  import effectorCore(IMPL = IgnorePersistFailure).*
}

module effectorNoStashDuringPersist {
  import effectorCoreTypes.*
  import effectorCore(IMPL = NoStashDuringPersist).*
}

module effectorBadRecovery {
  import effectorCoreTypes.*
  import effectorCore(IMPL = BadRecovery).*
}

module effectorLifoStash {
  import effectorCoreTypes.*
  import effectorCore(IMPL = LifoStash).*
}

module effectorOverDeleteSnapshots {
  import effectorCoreTypes.*
  import effectorCore(IMPL = OverDeleteSnapshots).*
}
