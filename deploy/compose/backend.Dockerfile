# Backend for the proof of concept, built from source inside Docker (no Java needed on the machine).
FROM mcr.microsoft.com/openjdk/jdk:21-ubuntu AS build
WORKDIR /src
COPY backend/gradlew backend/settings.gradle.kts backend/build.gradle.kts ./
COPY backend/gradle ./gradle
RUN ./gradlew --no-daemon -q help
COPY backend/src ./src
RUN ./gradlew --no-daemon -q bootJar && java -Djarmode=tools -jar build/libs/swntq-backend-*[0-9].jar extract --layers --launcher --destination /out

FROM mcr.microsoft.com/openjdk/jdk:21-distroless
WORKDIR /app
COPY --from=build /out/dependencies/ ./
COPY --from=build /out/spring-boot-loader/ ./
COPY --from=build /out/snapshot-dependencies/ ./
COPY --from=build /out/application/ ./
USER 65532:65532
EXPOSE 8080 8081
ENTRYPOINT ["java", "org.springframework.boot.loader.launch.JarLauncher"]
