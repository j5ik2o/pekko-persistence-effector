package com.github.j5ik2o.pekko.persistence.effector.internal.scalaimpl

import com.github.j5ik2o.pekko.persistence.effector.scaladsl.{
  PersistenceEffector,
  PersistenceEffectorConfig,
  PersistenceId,
  PersistenceMode,
}
import com.github.j5ik2o.pekko.persistence.effector.{TestConfig, TestEvent, TestState}
import com.typesafe.config.ConfigFactory
import org.apache.pekko.actor.testkit.typed.scaladsl.ScalaTestWithActorTestKit
import org.apache.pekko.actor.typed.scaladsl.Behaviors
import org.scalatest.wordspec.AnyWordSpecLike

import scala.concurrent.duration.*

/**
 * Recovery when the journal replays the events in several windows.
 *
 * Pekko 2.0 splits a replay into windows of `replay-batch-size` events and calls `asyncReplayMessages` once per
 * window. Pekko 1.1 ignores the setting and replays in one call, so this spec only exercises the windows on Pekko 2.0.
 */
class WindowedReplayRecoverySpec
  extends ScalaTestWithActorTestKit(
    ConfigFactory
      .parseString("pekko.persistence.journal.leveldb.replay-batch-size = 3")
      .withFallback(TestConfig.config))
  with AnyWordSpecLike {

  private def eventValues(range: Range): Vector[String] = range.map(i => s"e$i").toVector

  "PersistenceEffector in persisted mode" should {
    "recover every event in order when the replay spans several windows" in {
      val config = PersistenceEffectorConfig.create[TestState, TestEvent, String](
        persistenceId = PersistenceId.ofUniqueId(s"windowed-replay-${java.util.UUID.randomUUID()}"),
        initialState = TestState(),
        applyEvent = (state, event) => state.applyEvent(event),
        persistenceMode = PersistenceMode.Persisted,
      )

      // Recovers, persists `events` (if any), and returns the state the effector recovered.
      def recoverThenPersist(events: Seq[TestEvent]): TestState = {
        val probe = createTestProbe[TestState]()
        spawn(Behaviors.setup[String] { context =>
          PersistenceEffector.fromConfig(config) { case (state, effector) =>
            if (events.isEmpty) {
              probe.ref ! state
              Behaviors.stopped
            } else
              effector.persistEvents(events) { _ =>
                probe.ref ! state
                Behaviors.stopped
              }
          }(using context)
        })
        probe.receiveMessage(10.seconds)
      }

      recoverThenPersist(eventValues(1 to 10).map(TestEvent.TestEventA(_))).values shouldBe empty
      recoverThenPersist(Seq.empty).values shouldBe eventValues(1 to 10)

      // The sequence number carried out of a windowed recovery must continue after the last event,
      // so the 11th event is appended instead of overwriting an earlier one.
      recoverThenPersist(Seq(TestEvent.TestEventA("e11"))).values shouldBe eventValues(1 to 10)
      recoverThenPersist(Seq.empty).values shouldBe eventValues(1 to 11)
    }
  }
}
