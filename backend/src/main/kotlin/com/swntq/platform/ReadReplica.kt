package com.swntq.platform

import com.zaxxer.hikari.HikariConfig
import com.zaxxer.hikari.HikariDataSource
import org.springframework.beans.factory.annotation.Value
import org.springframework.context.annotation.Bean
import org.springframework.context.annotation.Configuration
import org.springframework.jdbc.core.simple.JdbcClient
import javax.sql.DataSource

/**
 * Read-only queries (statements, merchant history, reports) go to the Postgres replicas, so the primary
 * spends its capacity on money movement. Without DB_READ_URL (tests, single-node dev) they use the primary.
 *
 * Replicas can be a few milliseconds behind: never use this for a read that decides a write (balances, limits).
 */
class ReadOnlyJdbc(val client: JdbcClient)

@Configuration
class ReadReplicaConfig {
    @Bean
    fun readOnlyJdbc(
        primary: DataSource,
        @Value("\${swntq.db.read-url:}") url: String,
        @Value("\${spring.datasource.username:}") user: String,
        @Value("\${spring.datasource.password:}") password: String,
        @Value("\${swntq.db.read-pool-size:20}") pool: Int,
    ): ReadOnlyJdbc {
        if (url.isBlank()) return ReadOnlyJdbc(JdbcClient.create(primary))
        val ds = HikariDataSource(
            HikariConfig().apply {
                jdbcUrl = url
                username = user
                this.password = password
                maximumPoolSize = pool
                isReadOnly = true
                poolName = "replica"
            },
        )
        return ReadOnlyJdbc(JdbcClient.create(ds))
    }
}
