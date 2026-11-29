import sbt.*

object Version {
  val scalaTest = "3.2.12"
  val pekko = "2.0.0"
  val slf4jVersion = "2.0.20"
}

object Dependencies {
  object apachePekko {
    val slf4j = "org.apache.pekko" %% "pekko-slf4j" % Version.pekko

    val actorTyped = "org.apache.pekko" %% "pekko-actor-typed" % Version.pekko
    val actorTestKitTyped = "org.apache.pekko" %% "pekko-actor-testkit-typed" % Version.pekko

    val persistence = "org.apache.pekko" %% "pekko-persistence" % Version.pekko
    val persistenceTyped = "org.apache.pekko" %% "pekko-persistence-typed" % Version.pekko

    val serializationJackson = "org.apache.pekko" %% "pekko-serialization-jackson" % Version.pekko
  }

  object logback {
    val classic = "ch.qos.logback" % "logback-classic" % "1.6.6"
  }

  object slf4j {
    val api = "org.slf4j" % "slf4j-api" % Version.slf4jVersion
    val julToSlf4J = "org.slf4j" % "jul-to-slf4j" % Version.slf4jVersion
  }

  object scalatest {
    val scalatest = "org.scalatest" %% "scalatest" % Version.scalaTest
  }

  object orgIq80Leveldb {
    val leveldb = "org.iq80.leveldb" % "leveldb" % "0.12"
  }

  object orgFusesourceLeveldbjni {
    val leveldbjni = "org.fusesource.leveldbjni" % "leveldbjni-all" % "1.8"
  }

}
