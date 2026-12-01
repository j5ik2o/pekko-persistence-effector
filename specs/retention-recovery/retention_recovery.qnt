// pekko-persistence-effector スナップショット・リテンション削除・障害リカバリ状態機械の Quint 仕様
//
// PersistenceMode.Persisted における以下の協調状態機械を表す：
//   - スナップショット保存（イベント随伴 persistEventWithSnapshot / persistEventsWithSnapshot および
//     イベントなし persistSnapshot(snapshot, force = true / false) の同一 seqNr 再保存・スキップ経路）
//   - リテンション削除（RetentionCriteria / RetentionHelper.calculateMaxSequenceNumberToDelete の
//     境界計算・保持数・DeleteSnapshots 実行）
//   - ストア障害（PersistEventsFailure / SaveSnapshotFailure / DeleteSnapshotsFailure / storeCrash）と
//     親アクター失敗・再起動後の SnapshotOffer + イベント再生リカバリ整合
//
// 本番コードとの対応・抽象化の理由・検査範囲の上限は specs/retention-recovery/README.md を参照。
//
// 実装バリアント（IMPL）:
//   Prod                     : 本番設計（origin/main d52bbfc）
//   OverDeleteSnapshots      : ミュータント 1（calcMaxDeleteSeqNr が保持境界を 1 間隔分多く削除）
//   DeleteEventsOnRetention  : ミュータント 2（DeleteSnapshots 時にジャーナルイベントも削除）
//   ForceSnapAdvancesSeqNr   : ミュータント 3（persistSnapshot(force = true) が誤って seqNr を進める）
//   StaleForceSnapshot       : ミュータント 4（persistSnapshot(force = true) が古い状態で再保存）
//   BadRecoveryReplay        : ミュータント 5（リカバリ時に SnapshotOffer 後のイベント再生を省略）
//   IgnoreCrashInSnapshot    : ミュータント 6（WaitingSnapshot / WaitingDeleteSnapshots 中の Terminated を無視）
//   LeakInFlightOnFailure    : ミュータント 7（failStore 時に未完了操作・stash の破棄を漏らす）

module retentionRecoveryTypes {
  type Impl =
    | Prod
    | OverDeleteSnapshots
    | DeleteEventsOnRetention
    | ForceSnapAdvancesSeqNr
    | StaleForceSnapshot
    | BadRecoveryReplay
    | IgnoreCrashInSnapshot
    | LeakInFlightOnFailure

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

  type OpKind =
    | OpPersistSingle
    | OpPersistWithSnap
    | OpPersistMultiWithSnap
    | OpPersistSnapshotForce
    | OpPersistSnapshotCriteria

  type QueuedOp = {
    id: int,
    kind: OpKind,
  }

  type PendingOp = {
    opId: int,
    kind: OpKind,
    deltas: List[int],
    withSnapshot: bool,
    force: bool,
    targetSeqNr: int,
    targetState: int,
  }

  type SnapEntry = {
    state: int,
    writes: int,
  }

  type RecoveryResult = {
    state: int,
    seqNr: int,
  }

  type StoreReply =
    | ReplyNone
    | ReplyRecoveryDone(RecoveryResult)
    | ReplyEventsSucceeded
    | ReplyEventsFailure
    | ReplySnapshotSucceeded
    | ReplySnapshotFailed
    | ReplyDeleteSnapshotsSucceeded
    | ReplyDeleteSnapshotsFailed

  type Act =
    | AInit
    | ASubmitOp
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

module retentionRecovery {
  import retentionRecoveryTypes.*

  const IMPL: Impl
  const SNAPSHOT_EVERY: int
  const KEEP_N_SNAPSHOTS: int

  pure val MAX_OPS = 8
  pure val MAX_RESTARTS = 2

  pure val EMPTY_OP: PendingOp = {
    opId: 0,
    kind: OpPersistSingle,
    deltas: List(),
    withSnapshot: false,
    force: false,
    targetSeqNr: 0,
    targetState: 0,
  }

  // ---- 永続ストレージ（クラッシュ・再起動を越えて残る） ----
  // eventHistory: 1-based seqNr に対応するイベント増分列（index i が seqNr = i + 1）
  var eventHistory: List[int]
  // snapshots: seqNr -> { state, writes }（同一 seqNr への再保存は writes を加算して上書き）
  var snapshots: int -> SnapEntry
  var deletedSnapshotsUpTo: int
  var deletedEventsUpTo: int
  // 定期スナップショット（seqNr > 0 かつ seqNr % SNAPSHOT_EVERY == 0）として保存された seqNr 集合
  var periodicSnapshotsTaken: Set[int]

  // ---- 親アクター（PersistenceEffector / DefaultPersistenceEffector） ----
  var parentPhase: ParentPhase
  var parentState: int
  var parentSeqNr: int
  var parentStash: List[QueuedOp]
  var hasCurrentOp: bool
  var currentOp: PendingOp

  // ---- 子ストアアクター（PersistenceStoreActor）と通信路 ----
  var storePhase: StorePhase
  var storeReqDeltas: List[int]
  var storeReqSnapSeqNr: int
  var storeReqSnapState: int
  var storeReqDeleteUpTo: int
  var storeReply: StoreReply
  var terminatedQueued: bool
  var inFlightOps: int

  // ---- 観測用（操作採番・完了/破棄数・再起動数・再保存/スキップ数・直前アクション） ----
  var nextOpId: int
  var completedOps: int
  var discardedOps: int
  var restarts: int
  var resavedSameSeqNrCount: int
  var snapshotOnlySkippedCount: int
  var lastAction: Act

  // ---- 純粋関数 ----

  pure def opDeltas(k: OpKind): List[int] = match k {
    | OpPersistSingle => List(1)
    | OpPersistWithSnap => List(2)
    | OpPersistMultiWithSnap => List(1, 2, 1, 2)
    | OpPersistSnapshotForce => List()
    | OpPersistSnapshotCriteria => List()
  }

  pure def opWithSnapshot(k: OpKind): bool = match k {
    | OpPersistSingle => false
    | OpPersistWithSnap => true
    | OpPersistMultiWithSnap => true
    | OpPersistSnapshotForce => true
    | OpPersistSnapshotCriteria => true
  }

  pure def opForce(k: OpKind): bool = match k {
    | OpPersistSnapshotForce => true
    | _ => false
  }

  pure def isSnapshotOnlyOp(k: OpKind): bool = match k {
    | OpPersistSnapshotForce => true
    | OpPersistSnapshotCriteria => true
    | _ => false
  }

  pure def sumList(xs: List[int]): int =
    xs.foldl(0, (acc, x) => acc + x)

  // eventHistory の先頭 n 件（seqNr = 1..n）の累積状態
  pure def prefixSum(xs: List[int], n: int): int =
    if (n <= 0) 0
    else if (n >= xs.length()) sumList(xs)
    else xs.slice(0, n).foldl(0, (acc, x) => acc + x)

  // seqNr > afterSeqNr かつ seqNr > delEventsUpTo のイベントのみ再生した増分合計
  pure def replayDelta(xs: List[int], afterSeqNr: int, delEventsUpTo: int): int = {
    val startIdx = if (afterSeqNr > delEventsUpTo) afterSeqNr else delEventsUpTo
    if (startIdx >= xs.length()) 0
    else xs.slice(startIdx, xs.length()).foldl(0, (acc, x) => acc + x)
  }

  pure def maxIntSet(s: Set[int]): int =
    s.fold(0, (acc, x) => if (x > acc) x else acc)

  // SnapshotHelper.shouldTakeSnapshot（SnapshotCriteria.every(SNAPSHOT_EVERY) 相当）
  // CountBased.shouldTakeSnapshot は `sequenceNumber % every == 0`（seqNr == 0 も true）
  pure def shouldTakeSnapshot(withSnap: bool, force: bool, seqNr: int): bool =
    withSnap and (force or (seqNr % SNAPSHOT_EVERY == 0))

  // RetentionHelper.calculateMaxSequenceNumberToDelete
  pure def calcMaxDeleteSeqNr(impl: Impl, currentSeqNr: int): int = {
    val latestSnap = currentSeqNr - (currentSeqNr % SNAPSHOT_EVERY)
    if (latestSnap < SNAPSHOT_EVERY) {
      0
    } else {
      val oldestKept = latestSnap - (SNAPSHOT_EVERY * (KEEP_N_SNAPSHOTS - 1))
      if (oldestKept <= 0) {
        0
      } else if (impl == OverDeleteSnapshots) {
        // ミュータント: 保持対象の最古スナップショット（oldestKept）まで削除してしまう
        oldestKept
      } else {
        val maxDel = oldestKept - SNAPSHOT_EVERY
        if (maxDel <= 0) 0 else maxDel
      }
    }
  }

  // PersistenceStoreActor.receiveRecover 相当の復元計算
  pure def computeRecovery(
    impl: Impl,
    snaps: int -> SnapEntry,
    hist: List[int],
    delEventsUpTo: int
  ): RecoveryResult = {
    val lastSeq = hist.length()
    if (snaps.keys().size() == 0) {
      {
        state: replayDelta(hist, 0, delEventsUpTo),
        seqNr: lastSeq,
      }
    } else {
      val snapSeq = maxIntSet(snaps.keys())
      val baseState = snaps.get(snapSeq).state
      if (impl == BadRecoveryReplay) {
        // ミュータント: SnapshotOffer 後のイベント再生を省略する
        {
          state: baseState,
          seqNr: snapSeq,
        }
      } else {
        {
          state: baseState + replayDelta(hist, snapSeq, delEventsUpTo),
          seqNr: lastSeq,
        }
      }
    }
  }

  pure def isRecoveryReply(r: StoreReply): bool = match r {
    | ReplyRecoveryDone(_) => true
    | _ => false
  }

  pure def recoveryReplyOf(r: StoreReply): RecoveryResult = match r {
    | ReplyRecoveryDone(rd) => rd
    | _ => { state: 0, seqNr: 0 }
  }

  pure def isStoreActiveOp(sp: StorePhase): bool = match sp {
    | StorePersistingEvent => true
    | StoreSavingSnapshot => true
    | StoreDeletingSnapshots => true
    | _ => false
  }

  // ---- 初期状態 ----

  action init = all {
    eventHistory' = List(),
    snapshots' = Map(),
    deletedSnapshotsUpTo' = 0,
    deletedEventsUpTo' = 0,
    periodicSnapshotsTaken' = Set(),
    parentPhase' = Recovering,
    parentState' = 0,
    parentSeqNr' = 0,
    parentStash' = List(),
    hasCurrentOp' = false,
    currentOp' = EMPTY_OP,
    storePhase' = StoreRecovering,
    storeReqDeltas' = List(),
    storeReqSnapSeqNr' = 0,
    storeReqSnapState' = 0,
    storeReqDeleteUpTo' = 0,
    storeReply' = ReplyNone,
    terminatedQueued' = false,
    inFlightOps' = 0,
    nextOpId' = 1,
    completedOps' = 0,
    discardedOps' = 0,
    restarts' = 0,
    resavedSameSeqNrCount' = 0,
    snapshotOnlySkippedCount' = 0,
    lastAction' = AInit,
  }

  // ---- 共通ヘルパアクション（操作実行・障害停止） ----

  action dispatchFromReady(
    opId: int,
    kind: OpKind,
    nextStash: List[QueuedOp],
    nextIdVal: int,
    act: Act
  ): bool = {
    val ds = opDeltas(kind)
    val withSnap = opWithSnapshot(kind)
    val force = opForce(kind)
    if (isSnapshotOnlyOp(kind)) {
      // DefaultPersistenceEffector.persistSnapshot(snapshot, force)
      val shouldSave = shouldTakeSnapshot(true, force, parentSeqNr)
      if (shouldSave) {
        val snapSeq =
          if (IMPL == ForceSnapAdvancesSeqNr and force) parentSeqNr + 1
          else parentSeqNr
        val snapState =
          if (IMPL == StaleForceSnapshot and force and parentState > 0) parentState - 1
          else parentState
        all {
          eventHistory' = eventHistory,
          snapshots' = snapshots,
          deletedSnapshotsUpTo' = deletedSnapshotsUpTo,
          deletedEventsUpTo' = deletedEventsUpTo,
          periodicSnapshotsTaken' = periodicSnapshotsTaken,
          parentPhase' = WaitingSnapshot,
          parentState' = parentState,
          parentSeqNr' = snapSeq,
          parentStash' = nextStash,
          hasCurrentOp' = true,
          currentOp' = {
            opId: opId,
            kind: kind,
            deltas: List(),
            withSnapshot: true,
            force: force,
            targetSeqNr: snapSeq,
            targetState: snapState,
          },
          storePhase' = if (storePhase == StoreIdle) StoreSavingSnapshot else storePhase,
          storeReqDeltas' = storeReqDeltas,
          storeReqSnapSeqNr' = if (storePhase == StoreIdle) snapSeq else storeReqSnapSeqNr,
          storeReqSnapState' = if (storePhase == StoreIdle) snapState else storeReqSnapState,
          storeReqDeleteUpTo' = storeReqDeleteUpTo,
          storeReply' = storeReply,
          terminatedQueued' = terminatedQueued,
          inFlightOps' = if (storePhase == StoreIdle) inFlightOps + 1 else inFlightOps,
          nextOpId' = nextIdVal,
          completedOps' = completedOps,
          discardedOps' = discardedOps,
          restarts' = restarts,
          resavedSameSeqNrCount' = resavedSameSeqNrCount,
          snapshotOnlySkippedCount' = snapshotOnlySkippedCount,
          lastAction' = act,
        }
      } else {
        // 条件未達のためスナップショット保存をスキップして即完了
        all {
          eventHistory' = eventHistory,
          snapshots' = snapshots,
          deletedSnapshotsUpTo' = deletedSnapshotsUpTo,
          deletedEventsUpTo' = deletedEventsUpTo,
          periodicSnapshotsTaken' = periodicSnapshotsTaken,
          parentPhase' = Ready,
          parentState' = parentState,
          parentSeqNr' = parentSeqNr,
          parentStash' = nextStash,
          hasCurrentOp' = false,
          currentOp' = EMPTY_OP,
          storePhase' = storePhase,
          storeReqDeltas' = storeReqDeltas,
          storeReqSnapSeqNr' = storeReqSnapSeqNr,
          storeReqSnapState' = storeReqSnapState,
          storeReqDeleteUpTo' = storeReqDeleteUpTo,
          storeReply' = storeReply,
          terminatedQueued' = terminatedQueued,
          inFlightOps' = inFlightOps,
          nextOpId' = nextIdVal,
          completedOps' = completedOps + 1,
          discardedOps' = discardedOps,
          restarts' = restarts,
          resavedSameSeqNrCount' = resavedSameSeqNrCount,
          snapshotOnlySkippedCount' = snapshotOnlySkippedCount + 1,
          lastAction' = act,
        }
      }
    } else {
      // persistEvent / persistEventWithSnapshot / persistEventsWithSnapshot
      val nextSeq = parentSeqNr + ds.length()
      val nextState = parentState + sumList(ds)
      all {
        eventHistory' = eventHistory,
        snapshots' = snapshots,
        deletedSnapshotsUpTo' = deletedSnapshotsUpTo,
        deletedEventsUpTo' = deletedEventsUpTo,
        periodicSnapshotsTaken' = periodicSnapshotsTaken,
        parentPhase' = WaitingEvent,
        parentState' = parentState,
        parentSeqNr' = nextSeq,
        parentStash' = nextStash,
        hasCurrentOp' = true,
        currentOp' = {
          opId: opId,
          kind: kind,
          deltas: ds,
          withSnapshot: withSnap,
          force: force,
          targetSeqNr: nextSeq,
          targetState: nextState,
        },
        storePhase' = if (storePhase == StoreIdle) StorePersistingEvent else storePhase,
        storeReqDeltas' = if (storePhase == StoreIdle) ds else storeReqDeltas,
        storeReqSnapSeqNr' = storeReqSnapSeqNr,
        storeReqSnapState' = storeReqSnapState,
        storeReqDeleteUpTo' = storeReqDeleteUpTo,
        storeReply' = storeReply,
        terminatedQueued' = terminatedQueued,
        inFlightOps' = if (storePhase == StoreIdle) inFlightOps + 1 else inFlightOps,
        nextOpId' = nextIdVal,
        completedOps' = completedOps,
        discardedOps' = discardedOps,
        restarts' = restarts,
        resavedSameSeqNrCount' = resavedSameSeqNrCount,
        snapshotOnlySkippedCount' = snapshotOnlySkippedCount,
        lastAction' = act,
      }
    }
  }

  action failParent(stopStore: bool, act: Act): bool = {
    val opDiscard = if (hasCurrentOp) 1 else 0
    val stashDiscard = parentStash.length()
    if (IMPL == LeakInFlightOnFailure) {
      // ミュータント: 未完了操作（hasCurrentOp）と stash を破棄しない
      all {
        eventHistory' = eventHistory,
        snapshots' = snapshots,
        deletedSnapshotsUpTo' = deletedSnapshotsUpTo,
        deletedEventsUpTo' = deletedEventsUpTo,
        periodicSnapshotsTaken' = periodicSnapshotsTaken,
        parentPhase' = ParentFailed,
        parentState' = parentState,
        parentSeqNr' = parentSeqNr,
        parentStash' = parentStash,
        hasCurrentOp' = hasCurrentOp,
        currentOp' = currentOp,
        storePhase' = if (stopStore) StoreStopped else storePhase,
        storeReqDeltas' = if (stopStore) List() else storeReqDeltas,
        storeReqSnapSeqNr' = if (stopStore) 0 else storeReqSnapSeqNr,
        storeReqSnapState' = if (stopStore) 0 else storeReqSnapState,
        storeReqDeleteUpTo' = if (stopStore) 0 else storeReqDeleteUpTo,
        storeReply' = ReplyNone,
        terminatedQueued' = false,
        inFlightOps' = if (stopStore) 0 else inFlightOps,
        nextOpId' = nextOpId,
        completedOps' = completedOps,
        discardedOps' = discardedOps,
        restarts' = restarts,
        resavedSameSeqNrCount' = resavedSameSeqNrCount,
        snapshotOnlySkippedCount' = snapshotOnlySkippedCount,
        lastAction' = act,
      }
    } else {
      all {
        eventHistory' = eventHistory,
        snapshots' = snapshots,
        deletedSnapshotsUpTo' = deletedSnapshotsUpTo,
        deletedEventsUpTo' = deletedEventsUpTo,
        periodicSnapshotsTaken' = periodicSnapshotsTaken,
        parentPhase' = ParentFailed,
        parentState' = parentState,
        parentSeqNr' = parentSeqNr,
        parentStash' = List(),
        hasCurrentOp' = false,
        currentOp' = EMPTY_OP,
        storePhase' = if (stopStore) StoreStopped else storePhase,
        storeReqDeltas' = if (stopStore) List() else storeReqDeltas,
        storeReqSnapSeqNr' = if (stopStore) 0 else storeReqSnapSeqNr,
        storeReqSnapState' = if (stopStore) 0 else storeReqSnapState,
        storeReqDeleteUpTo' = if (stopStore) 0 else storeReqDeleteUpTo,
        storeReply' = ReplyNone,
        terminatedQueued' = false,
        inFlightOps' = if (stopStore) 0 else inFlightOps,
        nextOpId' = nextOpId,
        completedOps' = completedOps,
        discardedOps' = discardedOps + opDiscard + stashDiscard,
        restarts' = restarts,
        resavedSameSeqNrCount' = resavedSameSeqNrCount,
        snapshotOnlySkippedCount' = snapshotOnlySkippedCount,
        lastAction' = act,
      }
    }
  }

  // ---- 状態遷移アクション ----

  // 1. 親アクターへ操作コマンドを投入
  action submitOp(kind: OpKind): bool = all {
    nextOpId <= MAX_OPS,
    parentPhase != ParentFailed,
    if (parentPhase == Ready and parentStash.length() == 0) {
      dispatchFromReady(nextOpId, kind, parentStash, nextOpId + 1, ASubmitOp)
    } else {
      all {
        eventHistory' = eventHistory,
        snapshots' = snapshots,
        deletedSnapshotsUpTo' = deletedSnapshotsUpTo,
        deletedEventsUpTo' = deletedEventsUpTo,
        periodicSnapshotsTaken' = periodicSnapshotsTaken,
        parentPhase' = parentPhase,
        parentState' = parentState,
        parentSeqNr' = parentSeqNr,
        parentStash' = parentStash.append({ id: nextOpId, kind: kind }),
        hasCurrentOp' = hasCurrentOp,
        currentOp' = currentOp,
        storePhase' = storePhase,
        storeReqDeltas' = storeReqDeltas,
        storeReqSnapSeqNr' = storeReqSnapSeqNr,
        storeReqSnapState' = storeReqSnapState,
        storeReqDeleteUpTo' = storeReqDeleteUpTo,
        storeReply' = storeReply,
        terminatedQueued' = terminatedQueued,
        inFlightOps' = inFlightOps,
        nextOpId' = nextOpId + 1,
        completedOps' = completedOps,
        discardedOps' = discardedOps,
        restarts' = restarts,
        resavedSameSeqNrCount' = resavedSameSeqNrCount,
        snapshotOnlySkippedCount' = snapshotOnlySkippedCount,
        lastAction' = ASubmitOp,
      }
    },
  }

  // 2. Ready 状態で stash 先頭を取り出して実行（FIFO）
  action unstashNext: bool = all {
    parentPhase == Ready,
    parentStash.length() > 0,
    dispatchFromReady(
      parentStash.head().id,
      parentStash.head().kind,
      parentStash.tail(),
      nextOpId,
      AUnstashNext
    ),
  }

  // 3. 子ストアがリカバリ完了し RecoveryDone を送信
  action storeRecoverDone: bool = all {
    storePhase == StoreRecovering,
    storeReply == ReplyNone,
    eventHistory' = eventHistory,
    snapshots' = snapshots,
    deletedSnapshotsUpTo' = deletedSnapshotsUpTo,
    deletedEventsUpTo' = deletedEventsUpTo,
    periodicSnapshotsTaken' = periodicSnapshotsTaken,
    parentPhase' = parentPhase,
    parentState' = parentState,
    parentSeqNr' = parentSeqNr,
    parentStash' = parentStash,
    hasCurrentOp' = hasCurrentOp,
    currentOp' = currentOp,
    storePhase' = StoreIdle,
    storeReqDeltas' = storeReqDeltas,
    storeReqSnapSeqNr' = storeReqSnapSeqNr,
    storeReqSnapState' = storeReqSnapState,
    storeReqDeleteUpTo' = storeReqDeleteUpTo,
    storeReply' = ReplyRecoveryDone(computeRecovery(IMPL, snapshots, eventHistory, deletedEventsUpTo)),
    terminatedQueued' = terminatedQueued,
    inFlightOps' = inFlightOps,
    nextOpId' = nextOpId,
    completedOps' = completedOps,
    discardedOps' = discardedOps,
    restarts' = restarts,
    resavedSameSeqNrCount' = resavedSameSeqNrCount,
    snapshotOnlySkippedCount' = snapshotOnlySkippedCount,
    lastAction' = AStoreRecoverDone,
  }

  // 4. 親アクターが RecoveryCompletedInternal を受理し Ready へ遷移
  action parentReceiveRecoveryDone: bool = all {
    parentPhase == Recovering,
    isRecoveryReply(storeReply),
    eventHistory' = eventHistory,
    snapshots' = snapshots,
    deletedSnapshotsUpTo' = deletedSnapshotsUpTo,
    deletedEventsUpTo' = deletedEventsUpTo,
    periodicSnapshotsTaken' = periodicSnapshotsTaken,
    parentPhase' = Ready,
    parentState' = recoveryReplyOf(storeReply).state,
    parentSeqNr' = recoveryReplyOf(storeReply).seqNr,
    parentStash' = parentStash,
    hasCurrentOp' = hasCurrentOp,
    currentOp' = currentOp,
    storePhase' = storePhase,
    storeReqDeltas' = storeReqDeltas,
    storeReqSnapSeqNr' = storeReqSnapSeqNr,
    storeReqSnapState' = storeReqSnapState,
    storeReqDeleteUpTo' = storeReqDeleteUpTo,
    storeReply' = ReplyNone,
    terminatedQueued' = terminatedQueued,
    inFlightOps' = inFlightOps,
    nextOpId' = nextOpId,
    completedOps' = completedOps,
    discardedOps' = discardedOps,
    restarts' = restarts,
    resavedSameSeqNrCount' = resavedSameSeqNrCount,
    snapshotOnlySkippedCount' = snapshotOnlySkippedCount,
    lastAction' = AParentReceiveRecoveryDone,
  }

  // 5. 子ストアがイベント永続化に成功
  action storePersistSucceed: bool = all {
    storePhase == StorePersistingEvent,
    storeReply == ReplyNone,
    eventHistory' = eventHistory.concat(storeReqDeltas),
    snapshots' = snapshots,
    deletedSnapshotsUpTo' = deletedSnapshotsUpTo,
    deletedEventsUpTo' = deletedEventsUpTo,
    periodicSnapshotsTaken' = periodicSnapshotsTaken,
    parentPhase' = parentPhase,
    parentState' = parentState,
    parentSeqNr' = parentSeqNr,
    parentStash' = parentStash,
    hasCurrentOp' = hasCurrentOp,
    currentOp' = currentOp,
    storePhase' = StoreIdle,
    storeReqDeltas' = List(),
    storeReqSnapSeqNr' = storeReqSnapSeqNr,
    storeReqSnapState' = storeReqSnapState,
    storeReqDeleteUpTo' = storeReqDeleteUpTo,
    storeReply' = ReplyEventsSucceeded,
    terminatedQueued' = terminatedQueued,
    inFlightOps' = inFlightOps - 1,
    nextOpId' = nextOpId,
    completedOps' = completedOps,
    discardedOps' = discardedOps,
    restarts' = restarts,
    resavedSameSeqNrCount' = resavedSameSeqNrCount,
    snapshotOnlySkippedCount' = snapshotOnlySkippedCount,
    lastAction' = AStorePersistSucceed,
  }

  // 6. 子ストアがイベント永続化に失敗・拒否し、失敗返信して停止
  action storePersistFail: bool = all {
    storePhase == StorePersistingEvent,
    storeReply == ReplyNone,
    eventHistory' = eventHistory,
    snapshots' = snapshots,
    deletedSnapshotsUpTo' = deletedSnapshotsUpTo,
    deletedEventsUpTo' = deletedEventsUpTo,
    periodicSnapshotsTaken' = periodicSnapshotsTaken,
    parentPhase' = parentPhase,
    parentState' = parentState,
    parentSeqNr' = parentSeqNr,
    parentStash' = parentStash,
    hasCurrentOp' = hasCurrentOp,
    currentOp' = currentOp,
    storePhase' = StoreStopped,
    storeReqDeltas' = List(),
    storeReqSnapSeqNr' = storeReqSnapSeqNr,
    storeReqSnapState' = storeReqSnapState,
    storeReqDeleteUpTo' = storeReqDeleteUpTo,
    storeReply' = ReplyEventsFailure,
    terminatedQueued' = true,
    inFlightOps' = inFlightOps - 1,
    nextOpId' = nextOpId,
    completedOps' = completedOps,
    discardedOps' = discardedOps,
    restarts' = restarts,
    resavedSameSeqNrCount' = resavedSameSeqNrCount,
    snapshotOnlySkippedCount' = snapshotOnlySkippedCount,
    lastAction' = AStorePersistFail,
  }

  // 7. 親アクターがイベント永続化成功を受理（必要ならスナップショット保存へ遷移）
  action parentReceiveEventsSucceeded: bool = {
    val takeSnap = shouldTakeSnapshot(currentOp.withSnapshot, currentOp.force, currentOp.targetSeqNr)
    all {
      parentPhase == WaitingEvent,
      storeReply == ReplyEventsSucceeded,
      if (takeSnap) {
        all {
          eventHistory' = eventHistory,
          snapshots' = snapshots,
          deletedSnapshotsUpTo' = deletedSnapshotsUpTo,
          deletedEventsUpTo' = deletedEventsUpTo,
          periodicSnapshotsTaken' = periodicSnapshotsTaken,
          parentPhase' = WaitingSnapshot,
          parentState' = currentOp.targetState,
          parentSeqNr' = parentSeqNr,
          parentStash' = parentStash,
          hasCurrentOp' = true,
          currentOp' = currentOp,
          storePhase' = if (storePhase == StoreIdle) StoreSavingSnapshot else storePhase,
          storeReqDeltas' = storeReqDeltas,
          storeReqSnapSeqNr' = if (storePhase == StoreIdle) currentOp.targetSeqNr else storeReqSnapSeqNr,
          storeReqSnapState' = if (storePhase == StoreIdle) currentOp.targetState else storeReqSnapState,
          storeReqDeleteUpTo' = storeReqDeleteUpTo,
          storeReply' = ReplyNone,
          terminatedQueued' = terminatedQueued,
          inFlightOps' = if (storePhase == StoreIdle) inFlightOps + 1 else inFlightOps,
          nextOpId' = nextOpId,
          completedOps' = completedOps,
          discardedOps' = discardedOps,
          restarts' = restarts,
          resavedSameSeqNrCount' = resavedSameSeqNrCount,
          snapshotOnlySkippedCount' = snapshotOnlySkippedCount,
          lastAction' = AParentReceiveEventsSucceeded,
        }
      } else {
        all {
          eventHistory' = eventHistory,
          snapshots' = snapshots,
          deletedSnapshotsUpTo' = deletedSnapshotsUpTo,
          deletedEventsUpTo' = deletedEventsUpTo,
          periodicSnapshotsTaken' = periodicSnapshotsTaken,
          parentPhase' = Ready,
          parentState' = currentOp.targetState,
          parentSeqNr' = parentSeqNr,
          parentStash' = parentStash,
          hasCurrentOp' = false,
          currentOp' = EMPTY_OP,
          storePhase' = storePhase,
          storeReqDeltas' = storeReqDeltas,
          storeReqSnapSeqNr' = storeReqSnapSeqNr,
          storeReqSnapState' = storeReqSnapState,
          storeReqDeleteUpTo' = storeReqDeleteUpTo,
          storeReply' = ReplyNone,
          terminatedQueued' = terminatedQueued,
          inFlightOps' = inFlightOps,
          nextOpId' = nextOpId,
          completedOps' = completedOps + 1,
          discardedOps' = discardedOps,
          restarts' = restarts,
          resavedSameSeqNrCount' = resavedSameSeqNrCount,
          snapshotOnlySkippedCount' = snapshotOnlySkippedCount,
          lastAction' = AParentReceiveEventsSucceeded,
        }
      },
    }
  }

  // 8. 親アクターが PersistEventsFailure を受理し failStore で失敗
  action parentReceiveEventsFailure: bool = all {
    parentPhase == WaitingEvent,
    storeReply == ReplyEventsFailure,
    failParent(false, AParentReceiveEventsFailure),
  }

  // 9. 子ストアがスナップショット保存に成功（同一 seqNr の再保存も writes を加算して上書き）
  action storeSnapshotSucceed: bool = {
    val alreadyExists = storeReqSnapSeqNr.in(snapshots.keys())
    val prevWrites = if (alreadyExists) snapshots.get(storeReqSnapSeqNr).writes else 0
    val nextEntry: SnapEntry = { state: storeReqSnapState, writes: prevWrites + 1 }
    val isPeriodic = storeReqSnapSeqNr > 0 and (storeReqSnapSeqNr % SNAPSHOT_EVERY == 0)
    all {
      storePhase == StoreSavingSnapshot,
      storeReply == ReplyNone,
      eventHistory' = eventHistory,
      snapshots' = snapshots.put(storeReqSnapSeqNr, nextEntry),
      deletedSnapshotsUpTo' = deletedSnapshotsUpTo,
      deletedEventsUpTo' = deletedEventsUpTo,
      periodicSnapshotsTaken' =
        if (isPeriodic) periodicSnapshotsTaken.union(Set(storeReqSnapSeqNr))
        else periodicSnapshotsTaken,
      parentPhase' = parentPhase,
      parentState' = parentState,
      parentSeqNr' = parentSeqNr,
      parentStash' = parentStash,
      hasCurrentOp' = hasCurrentOp,
      currentOp' = currentOp,
      storePhase' = StoreIdle,
      storeReqDeltas' = storeReqDeltas,
      storeReqSnapSeqNr' = 0,
      storeReqSnapState' = 0,
      storeReqDeleteUpTo' = storeReqDeleteUpTo,
      storeReply' = ReplySnapshotSucceeded,
      terminatedQueued' = terminatedQueued,
      inFlightOps' = inFlightOps - 1,
      nextOpId' = nextOpId,
      completedOps' = completedOps,
      discardedOps' = discardedOps,
      restarts' = restarts,
      resavedSameSeqNrCount' = if (alreadyExists) resavedSameSeqNrCount + 1 else resavedSameSeqNrCount,
      snapshotOnlySkippedCount' = snapshotOnlySkippedCount,
      lastAction' = AStoreSnapshotSucceed,
    }
  }

  // 10. 子ストアがスナップショット保存に失敗
  action storeSnapshotFail: bool = all {
    storePhase == StoreSavingSnapshot,
    storeReply == ReplyNone,
    eventHistory' = eventHistory,
    snapshots' = snapshots,
    deletedSnapshotsUpTo' = deletedSnapshotsUpTo,
    deletedEventsUpTo' = deletedEventsUpTo,
    periodicSnapshotsTaken' = periodicSnapshotsTaken,
    parentPhase' = parentPhase,
    parentState' = parentState,
    parentSeqNr' = parentSeqNr,
    parentStash' = parentStash,
    hasCurrentOp' = hasCurrentOp,
    currentOp' = currentOp,
    storePhase' = StoreIdle,
    storeReqDeltas' = storeReqDeltas,
    storeReqSnapSeqNr' = 0,
    storeReqSnapState' = 0,
    storeReqDeleteUpTo' = storeReqDeleteUpTo,
    storeReply' = ReplySnapshotFailed,
    terminatedQueued' = terminatedQueued,
    inFlightOps' = inFlightOps - 1,
    nextOpId' = nextOpId,
    completedOps' = completedOps,
    discardedOps' = discardedOps,
    restarts' = restarts,
    resavedSameSeqNrCount' = resavedSameSeqNrCount,
    snapshotOnlySkippedCount' = snapshotOnlySkippedCount,
    lastAction' = AStoreSnapshotFail,
  }

  // 11. 親アクターがスナップショット保存成功を受理（保持ポリシーにより削除要なら DeleteSnapshots 送信）
  action parentReceiveSnapshotSucceeded: bool = {
    val maxDel = calcMaxDeleteSeqNr(IMPL, parentSeqNr)
    all {
      parentPhase == WaitingSnapshot,
      storeReply == ReplySnapshotSucceeded,
      if (maxDel > 0) {
        all {
          eventHistory' = eventHistory,
          snapshots' = snapshots,
          deletedSnapshotsUpTo' = deletedSnapshotsUpTo,
          deletedEventsUpTo' = deletedEventsUpTo,
          periodicSnapshotsTaken' = periodicSnapshotsTaken,
          parentPhase' = WaitingDeleteSnapshots,
          parentState' = parentState,
          parentSeqNr' = parentSeqNr,
          parentStash' = parentStash,
          hasCurrentOp' = true,
          currentOp' = currentOp,
          storePhase' = if (storePhase == StoreIdle) StoreDeletingSnapshots else storePhase,
          storeReqDeltas' = storeReqDeltas,
          storeReqSnapSeqNr' = storeReqSnapSeqNr,
          storeReqSnapState' = storeReqSnapState,
          storeReqDeleteUpTo' = if (storePhase == StoreIdle) maxDel else storeReqDeleteUpTo,
          storeReply' = ReplyNone,
          terminatedQueued' = terminatedQueued,
          inFlightOps' = if (storePhase == StoreIdle) inFlightOps + 1 else inFlightOps,
          nextOpId' = nextOpId,
          completedOps' = completedOps,
          discardedOps' = discardedOps,
          restarts' = restarts,
          resavedSameSeqNrCount' = resavedSameSeqNrCount,
          snapshotOnlySkippedCount' = snapshotOnlySkippedCount,
          lastAction' = AParentReceiveSnapshotSucceeded,
        }
      } else {
        all {
          eventHistory' = eventHistory,
          snapshots' = snapshots,
          deletedSnapshotsUpTo' = deletedSnapshotsUpTo,
          deletedEventsUpTo' = deletedEventsUpTo,
          periodicSnapshotsTaken' = periodicSnapshotsTaken,
          parentPhase' = Ready,
          parentState' = parentState,
          parentSeqNr' = parentSeqNr,
          parentStash' = parentStash,
          hasCurrentOp' = false,
          currentOp' = EMPTY_OP,
          storePhase' = storePhase,
          storeReqDeltas' = storeReqDeltas,
          storeReqSnapSeqNr' = storeReqSnapSeqNr,
          storeReqSnapState' = storeReqSnapState,
          storeReqDeleteUpTo' = storeReqDeleteUpTo,
          storeReply' = ReplyNone,
          terminatedQueued' = terminatedQueued,
          inFlightOps' = inFlightOps,
          nextOpId' = nextOpId,
          completedOps' = completedOps + 1,
          discardedOps' = discardedOps,
          restarts' = restarts,
          resavedSameSeqNrCount' = resavedSameSeqNrCount,
          snapshotOnlySkippedCount' = snapshotOnlySkippedCount,
          lastAction' = AParentReceiveSnapshotSucceeded,
        }
      },
    }
  }

  // 12. 親アクターが PersistSnapshotFailed を受理（adapter が例外送出 -> ParentFailed）
  action parentReceiveSnapshotFailed: bool = all {
    parentPhase == WaitingSnapshot,
    storeReply == ReplySnapshotFailed,
    failParent(true, AParentReceiveSnapshotFailed),
  }

  // 13. 子ストアが古いスナップショット削除に成功
  action storeDeleteSnapshotsSucceed: bool = {
    val keepKeys = snapshots.keys().filter(k => k > storeReqDeleteUpTo)
    val nextSnaps = keepKeys.mapBy(k => snapshots.get(k))
    val nextDelSnap =
      if (storeReqDeleteUpTo > deletedSnapshotsUpTo) storeReqDeleteUpTo
      else deletedSnapshotsUpTo
    val nextDelEvents =
      if (IMPL == DeleteEventsOnRetention) {
        // ミュータント: スナップショット削除時に誤ってジャーナルイベントも削除してしまう
        if (storeReqDeleteUpTo > deletedEventsUpTo) storeReqDeleteUpTo else deletedEventsUpTo
      } else {
        deletedEventsUpTo
      }
    all {
      storePhase == StoreDeletingSnapshots,
      storeReply == ReplyNone,
      eventHistory' = eventHistory,
      snapshots' = nextSnaps,
      deletedSnapshotsUpTo' = nextDelSnap,
      deletedEventsUpTo' = nextDelEvents,
      periodicSnapshotsTaken' = periodicSnapshotsTaken,
      parentPhase' = parentPhase,
      parentState' = parentState,
      parentSeqNr' = parentSeqNr,
      parentStash' = parentStash,
      hasCurrentOp' = hasCurrentOp,
      currentOp' = currentOp,
      storePhase' = StoreIdle,
      storeReqDeltas' = storeReqDeltas,
      storeReqSnapSeqNr' = storeReqSnapSeqNr,
      storeReqSnapState' = storeReqSnapState,
      storeReqDeleteUpTo' = 0,
      storeReply' = ReplyDeleteSnapshotsSucceeded,
      terminatedQueued' = terminatedQueued,
      inFlightOps' = inFlightOps - 1,
      nextOpId' = nextOpId,
      completedOps' = completedOps,
      discardedOps' = discardedOps,
      restarts' = restarts,
      resavedSameSeqNrCount' = resavedSameSeqNrCount,
      snapshotOnlySkippedCount' = snapshotOnlySkippedCount,
      lastAction' = AStoreDeleteSnapshotsSucceed,
    }
  }

  // 14. 子ストアがスナップショット削除に失敗
  action storeDeleteSnapshotsFail: bool = all {
    storePhase == StoreDeletingSnapshots,
    storeReply == ReplyNone,
    eventHistory' = eventHistory,
    snapshots' = snapshots,
    deletedSnapshotsUpTo' = deletedSnapshotsUpTo,
    deletedEventsUpTo' = deletedEventsUpTo,
    periodicSnapshotsTaken' = periodicSnapshotsTaken,
    parentPhase' = parentPhase,
    parentState' = parentState,
    parentSeqNr' = parentSeqNr,
    parentStash' = parentStash,
    hasCurrentOp' = hasCurrentOp,
    currentOp' = currentOp,
    storePhase' = StoreIdle,
    storeReqDeltas' = storeReqDeltas,
    storeReqSnapSeqNr' = storeReqSnapSeqNr,
    storeReqSnapState' = storeReqSnapState,
    storeReqDeleteUpTo' = 0,
    storeReply' = ReplyDeleteSnapshotsFailed,
    terminatedQueued' = terminatedQueued,
    inFlightOps' = inFlightOps - 1,
    nextOpId' = nextOpId,
    completedOps' = completedOps,
    discardedOps' = discardedOps,
    restarts' = restarts,
    resavedSameSeqNrCount' = resavedSameSeqNrCount,
    snapshotOnlySkippedCount' = snapshotOnlySkippedCount,
    lastAction' = AStoreDeleteSnapshotsFail,
  }

  // 15. 親アクターがスナップショット削除成功を受理し Ready へ戻る
  action parentReceiveDeleteSnapshotsSucceeded: bool = all {
    parentPhase == WaitingDeleteSnapshots,
    storeReply == ReplyDeleteSnapshotsSucceeded,
    eventHistory' = eventHistory,
    snapshots' = snapshots,
    deletedSnapshotsUpTo' = deletedSnapshotsUpTo,
    deletedEventsUpTo' = deletedEventsUpTo,
    periodicSnapshotsTaken' = periodicSnapshotsTaken,
    parentPhase' = Ready,
    parentState' = parentState,
    parentSeqNr' = parentSeqNr,
    parentStash' = parentStash,
    hasCurrentOp' = false,
    currentOp' = EMPTY_OP,
    storePhase' = storePhase,
    storeReqDeltas' = storeReqDeltas,
    storeReqSnapSeqNr' = storeReqSnapSeqNr,
    storeReqSnapState' = storeReqSnapState,
    storeReqDeleteUpTo' = storeReqDeleteUpTo,
    storeReply' = ReplyNone,
    terminatedQueued' = terminatedQueued,
    inFlightOps' = inFlightOps,
    nextOpId' = nextOpId,
    completedOps' = completedOps + 1,
    discardedOps' = discardedOps,
    restarts' = restarts,
    resavedSameSeqNrCount' = resavedSameSeqNrCount,
    snapshotOnlySkippedCount' = snapshotOnlySkippedCount,
    lastAction' = AParentReceiveDeleteSnapshotsSucceeded,
  }

  // 16. 親アクターが DeleteSnapshotsFailed を受理（adapter が例外送出 -> ParentFailed）
  action parentReceiveDeleteSnapshotsFailed: bool = all {
    parentPhase == WaitingDeleteSnapshots,
    storeReply == ReplyDeleteSnapshotsFailed,
    failParent(true, AParentReceiveDeleteSnapshotsFailed),
  }

  // 17. 子ストアが任意相でクラッシュ・停止し Terminated をキュー
  action storeCrash: bool = all {
    storePhase != StoreStopped,
    parentPhase != ParentFailed,
    eventHistory' = eventHistory,
    snapshots' = snapshots,
    deletedSnapshotsUpTo' = deletedSnapshotsUpTo,
    deletedEventsUpTo' = deletedEventsUpTo,
    periodicSnapshotsTaken' = periodicSnapshotsTaken,
    parentPhase' = parentPhase,
    parentState' = parentState,
    parentSeqNr' = parentSeqNr,
    parentStash' = parentStash,
    hasCurrentOp' = hasCurrentOp,
    currentOp' = currentOp,
    storePhase' = StoreStopped,
    storeReqDeltas' = List(),
    storeReqSnapSeqNr' = 0,
    storeReqSnapState' = 0,
    storeReqDeleteUpTo' = 0,
    storeReply' = ReplyNone,
    terminatedQueued' = true,
    inFlightOps' = if (isStoreActiveOp(storePhase)) inFlightOps - 1 else inFlightOps,
    nextOpId' = nextOpId,
    completedOps' = completedOps,
    discardedOps' = discardedOps,
    restarts' = restarts,
    resavedSameSeqNrCount' = resavedSameSeqNrCount,
    snapshotOnlySkippedCount' = snapshotOnlySkippedCount,
    lastAction' = AStoreCrash,
  }

  // 18. 親アクターが Terminated(persistenceRef) を受信
  action parentReceiveTerminated: bool = all {
    terminatedQueued,
    parentPhase != ParentFailed,
    if (IMPL == IgnoreCrashInSnapshot and (parentPhase == WaitingSnapshot or parentPhase == WaitingDeleteSnapshots)) {
      // ミュータント: スナップショット保存/削除待機中の Terminated を握り潰してウェッジさせる
      all {
        eventHistory' = eventHistory,
        snapshots' = snapshots,
        deletedSnapshotsUpTo' = deletedSnapshotsUpTo,
        deletedEventsUpTo' = deletedEventsUpTo,
        periodicSnapshotsTaken' = periodicSnapshotsTaken,
        parentPhase' = parentPhase,
        parentState' = parentState,
        parentSeqNr' = parentSeqNr,
        parentStash' = parentStash,
        hasCurrentOp' = hasCurrentOp,
        currentOp' = currentOp,
        storePhase' = storePhase,
        storeReqDeltas' = storeReqDeltas,
        storeReqSnapSeqNr' = storeReqSnapSeqNr,
        storeReqSnapState' = storeReqSnapState,
        storeReqDeleteUpTo' = storeReqDeleteUpTo,
        storeReply' = storeReply,
        terminatedQueued' = false,
        inFlightOps' = inFlightOps,
        nextOpId' = nextOpId,
        completedOps' = completedOps,
        discardedOps' = discardedOps,
        restarts' = restarts,
        resavedSameSeqNrCount' = resavedSameSeqNrCount,
        snapshotOnlySkippedCount' = snapshotOnlySkippedCount,
        lastAction' = AParentReceiveTerminated,
      }
    } else {
      failParent(false, AParentReceiveTerminated)
    },
  }

  // 19. スーパーバイザによる親アクター再起動（新子ストアを起動しリカバリ開始）
  action restartParent: bool = all {
    parentPhase == ParentFailed,
    restarts < MAX_RESTARTS,
    eventHistory' = eventHistory,
    snapshots' = snapshots,
    deletedSnapshotsUpTo' = deletedSnapshotsUpTo,
    deletedEventsUpTo' = deletedEventsUpTo,
    periodicSnapshotsTaken' = periodicSnapshotsTaken,
    parentPhase' = Recovering,
    parentState' = 0,
    parentSeqNr' = 0,
    parentStash' = List(),
    hasCurrentOp' = false,
    currentOp' = EMPTY_OP,
    storePhase' = StoreRecovering,
    storeReqDeltas' = List(),
    storeReqSnapSeqNr' = 0,
    storeReqSnapState' = 0,
    storeReqDeleteUpTo' = 0,
    storeReply' = ReplyNone,
    terminatedQueued' = false,
    inFlightOps' = 0,
    nextOpId' = nextOpId,
    completedOps' = completedOps,
    discardedOps' = discardedOps,
    restarts' = restarts + 1,
    resavedSameSeqNrCount' = resavedSameSeqNrCount,
    snapshotOnlySkippedCount' = snapshotOnlySkippedCount,
    lastAction' = ARestartParent,
  }

  action step = {
    nondet kind = oneOf(Set(
      OpPersistSingle,
      OpPersistWithSnap,
      OpPersistMultiWithSnap,
      OpPersistSnapshotForce,
      OpPersistSnapshotCriteria
    ))
    any {
      submitOp(kind),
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
  }

  // ---- 不変条件（除外なし） ----

  // 1. リテンション削除境界と保持数の安全性
  //    - 最新スナップショットは決して削除されない
  //    - deletedSnapshotsUpTo は保持対象ウィンドウ（最新定期スナップショットから KEEP_N_SNAPSHOTS 個分）を侵食しない
  //    - 保持対象ウィンドウ内に取得された定期スナップショットはすべて snapshots に残存する
  val retentionBoundarySafety: bool = {
    val curSeq = eventHistory.length()
    val latestPeriodic = curSeq - (curSeq % SNAPSHOT_EVERY)
    val allowedMaxDel =
      if (latestPeriodic < SNAPSHOT_EVERY * (KEEP_N_SNAPSHOTS + 1)) 0
      else latestPeriodic - (SNAPSHOT_EVERY * KEEP_N_SNAPSHOTS)
    val latestSnapAlive =
      (deletedSnapshotsUpTo == 0) or
      (snapshots.keys().size() > 0 and deletedSnapshotsUpTo < maxIntSet(snapshots.keys()))
    val boundaryRespected = deletedSnapshotsUpTo <= allowedMaxDel
    val keptPeriodicPresent =
      periodicSnapshotsTaken.forall(k =>
        (k <= allowedMaxDel) or k.in(snapshots.keys())
      )
    latestSnapAlive and boundaryRespected and keptPeriodicPresent
  }

  // 2. イベント保持の安全性
  //    - pekko-persistence-effector は deleteMessages を呼ばず、ジャーナルイベントを削除しない
  //    - 最新スナップショット以降のイベント欠損が起きない
  val eventRetentionSafety: bool =
    deletedEventsUpTo == 0

  // 3. スナップショット状態・seqNr 整合性（force = true の同一 seqNr 再保存を含む）
  //    - 保存済みスナップショットの seqNr は常に [0, eventHistory.length()] の範囲内
  //    - 保存済みスナップショットの状態は eventHistory の当該 seqNr までの厳密な累積状態と一致
  //    - 書き込み回数 writes は 1 以上
  val snapshotStateConsistency: bool =
    snapshots.keys().forall(k =>
      0 <= k and
      k <= eventHistory.length() and
      snapshots.get(k).state == prefixSum(eventHistory, k) and
      snapshots.get(k).writes >= 1
    )

  // 4. リカバリ復元整合性
  //    - 任意の到達状態から今すぐリカバリを実行しても、最新コミット済み状態と seqNr が完全復元できる
  //    - Ready 状態の親アクターの状態・seqNr は永続履歴と完全一致する
  val recoverableStateConsistency: bool = {
    val rec = computeRecovery(IMPL, snapshots, eventHistory, deletedEventsUpTo)
    val expectedState = prefixSum(eventHistory, eventHistory.length())
    val expectedSeq = eventHistory.length()
    val durableRecoverable = (rec.state == expectedState) and (rec.seqNr == expectedSeq)
    val readyConsistent =
      (parentPhase == Ready) implies (parentState == expectedState and parentSeqNr == expectedSeq)
    durableRecoverable and readyConsistent
  }

  // 5. ストア障害・停止時に親アクターが詰まらない（ウェッジ防止）
  val noWedgeOnFailure: bool = {
    val stoppedNotifiesParent =
      (storePhase == StoreStopped and parentPhase != ParentFailed) implies
        (terminatedQueued or storeReply == ReplyEventsFailure)
    val recoveringLive =
      (parentPhase == Recovering) implies
        (storePhase == StoreRecovering or isRecoveryReply(storeReply) or terminatedQueued)
    val waitingEventLive =
      (parentPhase == WaitingEvent) implies
        (storePhase == StorePersistingEvent or
         storeReply == ReplyEventsSucceeded or
         storeReply == ReplyEventsFailure or
         terminatedQueued)
    val waitingSnapLive =
      (parentPhase == WaitingSnapshot) implies
        (storePhase == StoreSavingSnapshot or
         storeReply == ReplySnapshotSucceeded or
         storeReply == ReplySnapshotFailed or
         terminatedQueued)
    val waitingDelLive =
      (parentPhase == WaitingDeleteSnapshots) implies
        (storePhase == StoreDeletingSnapshots or
         storeReply == ReplyDeleteSnapshotsSucceeded or
         storeReply == ReplyDeleteSnapshotsFailed or
         terminatedQueued)
    stoppedNotifiesParent and recoveringLive and waitingEventLive and waitingSnapLive and waitingDelLive
  }

  // 6. 障害停止時の未完了操作破棄と単一インフライト性
  val inFlightCleanupOnFailure: bool = {
    val cleanedOnFail =
      (parentPhase == ParentFailed) implies (not(hasCurrentOp) and parentStash.length() == 0)
    val idleWhenReady =
      (parentPhase == Ready) implies (not(hasCurrentOp) and (storePhase == StoreIdle or storePhase == StoreStopped))
    val singleInFlight = (0 <= inFlightOps) and (inFlightOps <= 1)
    cleanedOnFail and idleWhenReady and singleInFlight
  }

  // 7. モデル自己検査（操作件数保存則・境界検査：業務不変条件ではなく記述ミス検出用）
  val bookkeeping: bool =
    completedOps + discardedOps + parentStash.length() + (if (hasCurrentOp) 1 else 0) == nextOpId - 1 and
    deletedSnapshotsUpTo >= 0 and
    0 <= restarts and restarts <= MAX_RESTARTS

  // ---- 到達性 witness（全 19 アクション + 重要状態・境界 7 種 + 較正用 1 種） ----

  val wSubmitOp = lastAction == ASubmitOp
  val wUnstashNext = lastAction == AUnstashNext
  val wStoreRecoverDone = lastAction == AStoreRecoverDone
  val wParentReceiveRecoveryDone = lastAction == AParentReceiveRecoveryDone
  val wStorePersistSucceed = lastAction == AStorePersistSucceed
  val wStorePersistFail = lastAction == AStorePersistFail
  val wParentReceiveEventsSucceeded = lastAction == AParentReceiveEventsSucceeded
  val wParentReceiveEventsFailure = lastAction == AParentReceiveEventsFailure
  val wStoreSnapshotSucceed = lastAction == AStoreSnapshotSucceed
  val wStoreSnapshotFail = lastAction == AStoreSnapshotFail
  val wParentReceiveSnapshotSucceeded = lastAction == AParentReceiveSnapshotSucceeded
  val wParentReceiveSnapshotFailed = lastAction == AParentReceiveSnapshotFailed
  val wStoreDeleteSnapshotsSucceed = lastAction == AStoreDeleteSnapshotsSucceed
  val wStoreDeleteSnapshotsFail = lastAction == AStoreDeleteSnapshotsFail
  val wParentReceiveDeleteSnapshotsSucceeded = lastAction == AParentReceiveDeleteSnapshotsSucceeded
  val wParentReceiveDeleteSnapshotsFailed = lastAction == AParentReceiveDeleteSnapshotsFailed
  val wStoreCrash = lastAction == AStoreCrash
  val wParentReceiveTerminated = lastAction == AParentReceiveTerminated
  val wRestartParent = lastAction == ARestartParent

  // 重要状態・境界 witness
  val wForceResavedSameSeqNr = resavedSameSeqNrCount > 0
  val wSnapshotOnlySkipped = snapshotOnlySkippedCount > 0
  val wSnapshotAtSeqZero = 0.in(snapshots.keys())
  val wSnapshotAtNonMultiple = snapshots.keys().exists(k => k > 0 and (k % SNAPSHOT_EVERY != 0))
  val wRetentionDeleted = deletedSnapshotsUpTo > 0
  val wRecoveredFromSnapPlusTail =
    parentPhase == Ready and
    restarts > 0 and
    snapshots.keys().size() > 0 and
    eventHistory.length() > maxIntSet(snapshots.keys())
  val wMultiSnapshotsKept = snapshots.keys().size() >= 2

  // 較正用 witness（到達不可であることを検証：0%）
  val wNeverOverMaxOps = nextOpId > MAX_OPS + 1
}

// ---- インスタンスモジュール（本番 + Keep2 + ミュータント 7 種） ----

module retentionRecoveryProd {
  import retentionRecoveryTypes.*
  import retentionRecovery(IMPL = Prod, SNAPSHOT_EVERY = 2, KEEP_N_SNAPSHOTS = 1).*
}

module retentionRecoveryKeep2 {
  import retentionRecoveryTypes.*
  import retentionRecovery(IMPL = Prod, SNAPSHOT_EVERY = 2, KEEP_N_SNAPSHOTS = 2).*
}

module retentionOverDelete {
  import retentionRecoveryTypes.*
  import retentionRecovery(IMPL = OverDeleteSnapshots, SNAPSHOT_EVERY = 2, KEEP_N_SNAPSHOTS = 1).*
}

module retentionDeleteEventsOnRetention {
  import retentionRecoveryTypes.*
  import retentionRecovery(IMPL = DeleteEventsOnRetention, SNAPSHOT_EVERY = 2, KEEP_N_SNAPSHOTS = 1).*
}

module retentionForceSnapAdvancesSeqNr {
  import retentionRecoveryTypes.*
  import retentionRecovery(IMPL = ForceSnapAdvancesSeqNr, SNAPSHOT_EVERY = 2, KEEP_N_SNAPSHOTS = 1).*
}

module retentionStaleForceSnapshot {
  import retentionRecoveryTypes.*
  import retentionRecovery(IMPL = StaleForceSnapshot, SNAPSHOT_EVERY = 2, KEEP_N_SNAPSHOTS = 1).*
}

module retentionBadRecoveryReplay {
  import retentionRecoveryTypes.*
  import retentionRecovery(IMPL = BadRecoveryReplay, SNAPSHOT_EVERY = 2, KEEP_N_SNAPSHOTS = 1).*
}

module retentionIgnoreCrashInSnapshot {
  import retentionRecoveryTypes.*
  import retentionRecovery(IMPL = IgnoreCrashInSnapshot, SNAPSHOT_EVERY = 2, KEEP_N_SNAPSHOTS = 1).*
}

module retentionLeakInFlightOnFailure {
  import retentionRecoveryTypes.*
  import retentionRecovery(IMPL = LeakInFlightOnFailure, SNAPSHOT_EVERY = 2, KEEP_N_SNAPSHOTS = 1).*
}
