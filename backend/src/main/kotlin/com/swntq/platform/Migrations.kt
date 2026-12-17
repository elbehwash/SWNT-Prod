package com.swntq.platform

import org.flywaydb.core.Flyway

/**
 * Database migrations outside the API pods.
 *
 * On Kubernetes the API and worker run as a database role that can read and write rows but cannot change the schema
 * (no CREATE, ALTER or DROP; no UPDATE or DELETE on the ledger). Schema changes run once per release in a separate
 * job, as the schema owner:
 *
 *   java -jar app.jar migrate            apply pending migrations, then exit
 *   java -jar app.jar await-migrations   wait (as the runtime role) until no migration is pending, then exit
 *
 * Both modes start no Spring context: they read DB_URL, DB_USER and DB_PASSWORD from the environment.
 * Locally (no runtime role) the app keeps migrating itself at startup, as before.
 */
object Migrations {
    const val MIGRATE = "migrate"
    const val AWAIT = "await-migrations"

    /** Returns true when [args] asked for a migration mode (which has then run). */
    fun runIfAsked(args: Array<String>): Boolean {
        val mode = args.firstOrNull() ?: return false
        if (mode != MIGRATE && mode != AWAIT) return false
        val code = try {
            if (mode == MIGRATE) migrate() else await()
        } catch (e: Exception) {
            System.err.println("$mode failed: ${e.message}")
            1
        }
        System.exit(code)
        return true
    }

    private fun env(name: String, default: String? = null) =
        System.getenv(name)?.takeIf { it.isNotBlank() } ?: default ?: error("$name is not set")

    private fun flyway(): Flyway = Flyway.configure()
        .dataSource(env("DB_URL"), env("DB_USER"), env("DB_PASSWORD", ""))
        .locations("classpath:db/migration")
        .connectRetries(env("MIGRATION_CONNECT_RETRIES", "30").toInt())
        .connectRetriesInterval(10)
        .load()

    private fun migrate(): Int {
        val result = flyway().migrate()
        println("migrations applied: ${result.migrationsExecuted}, schema version now ${result.targetSchemaVersion ?: result.initialSchemaVersion}")
        return 0
    }

    private fun await(): Int {
        val deadline = System.nanoTime() + env("MIGRATION_WAIT_SECONDS", "900").toLong() * 1_000_000_000
        val flyway = flyway()
        while (true) {
            val pending = try {
                flyway.info().pending().map { it.version?.toString() ?: it.description }
            } catch (e: Exception) {
                listOf("unknown (${e.message?.lineSequence()?.firstOrNull()})")
            }
            if (pending.isEmpty()) {
                println("schema is up to date")
                return 0
            }
            if (System.nanoTime() > deadline) {
                System.err.println("still waiting for migrations: $pending")
                return 1
            }
            println("waiting for migrations: $pending")
            Thread.sleep(3_000)
        }
    }
}
