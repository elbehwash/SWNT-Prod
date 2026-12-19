package com.swntq

import org.springframework.boot.autoconfigure.SpringBootApplication
import org.springframework.boot.autoconfigure.condition.ConditionalOnProperty
import org.springframework.boot.context.properties.ConfigurationPropertiesScan
import org.springframework.boot.runApplication
import org.springframework.context.annotation.Configuration
import org.springframework.scheduling.annotation.EnableScheduling

@SpringBootApplication
@ConfigurationPropertiesScan
class SwntqApplication

/**
 * Scheduled jobs (settlement runs, treasury checks) run only where swntq.jobs.enabled is true.
 * On Kubernetes the API pods scale out with jobs off, and a single "worker" pod runs them,
 * so a settlement file is never produced twice.
 */
@Configuration
@EnableScheduling
@ConditionalOnProperty(name = ["swntq.jobs.enabled"], havingValue = "true", matchIfMissing = true)
class SchedulingConfig

fun main(args: Array<String>) {
    if (com.swntq.platform.Migrations.runIfAsked(args)) return
    runApplication<SwntqApplication>(*args)
}
