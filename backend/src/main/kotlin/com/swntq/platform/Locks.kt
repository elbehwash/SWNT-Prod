package com.swntq.platform

import net.javacrumbs.shedlock.core.LockProvider
import net.javacrumbs.shedlock.provider.jdbctemplate.JdbcTemplateLockProvider
import net.javacrumbs.shedlock.spring.annotation.EnableSchedulerLock
import org.springframework.context.annotation.Bean
import org.springframework.context.annotation.Configuration
import javax.sql.DataSource

/**
 * Database locks for scheduled jobs. Kubernetes runs one worker pod, but during a node failure or a rollout two
 * could briefly overlap; the lock makes sure a settlement run or a prefund check never runs twice at once.
 */
@Configuration
@EnableSchedulerLock(defaultLockAtMostFor = "PT30M")
class SchedulerLockConfig {
    @Bean
    fun lockProvider(dataSource: DataSource): LockProvider = JdbcTemplateLockProvider(
        JdbcTemplateLockProvider.Configuration.builder()
            .withJdbcTemplate(org.springframework.jdbc.core.JdbcTemplate(dataSource))
            .usingDbTime()
            .build(),
    )
}
