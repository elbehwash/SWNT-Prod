# syntax=docker/dockerfile:1.7
# Production image for the SWNTQ backend.
# Build the jar first (CI runs the tests on that same jar):  ./gradlew bootJar
# then:  docker build -t swntq/backend:<version> .
# - The runtime is distroless: no shell, no package manager, no compiler.
# - Runs as a fixed non-root user (65532) with a read-only root filesystem (Kubernetes mounts /tmp).
# - CI pins base images by digest, scans the result and signs it (see .github/workflows/images.yml).
ARG JRE_IMAGE=mcr.microsoft.com/openjdk/jdk:21-ubuntu
ARG RUNTIME_IMAGE=mcr.microsoft.com/openjdk/jdk:21-distroless

FROM ${JRE_IMAGE} AS extract
WORKDIR /out
COPY build/libs/swntq-backend-*.jar app.jar
RUN java -Djarmode=tools -jar app.jar extract --layers --launcher --destination extracted

FROM ${RUNTIME_IMAGE}
WORKDIR /app
# Spring Boot layers: dependencies change rarely, so pushes and pulls stay small.
COPY --from=extract /out/extracted/dependencies/ ./
COPY --from=extract /out/extracted/spring-boot-loader/ ./
COPY --from=extract /out/extracted/snapshot-dependencies/ ./
COPY --from=extract /out/extracted/application/ ./
USER 65532:65532
EXPOSE 8080 8081
ENV JAVA_TOOL_OPTIONS="-XX:MaxRAMPercentage=75 -XX:+ExitOnOutOfMemoryError -Djava.io.tmpdir=/tmp"
ENTRYPOINT ["java", "org.springframework.boot.loader.launch.JarLauncher"]
