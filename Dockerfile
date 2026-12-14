# ---- Stage 1: build the jar (discarded afterwards) ----
FROM maven:3.9-eclipse-temurin-17 AS build
WORKDIR /build
COPY pom.xml .
RUN mvn -q -B dependency:go-offline
COPY src ./src
# Tests already ran in CI (they need Docker for Testcontainers, which isn't available here).
RUN mvn -q -B package -DskipTests

# ---- Stage 2: minimal runtime image ----
FROM eclipse-temurin:17-jre-alpine
WORKDIR /app
# Pull in Alpine security fixes published since the base image was built (busybox, openssl, sqlite).
RUN apk upgrade --no-cache
RUN addgroup -S spring && adduser -S spring -G spring
USER spring:spring
COPY --from=build /build/target/*.jar app.jar
EXPOSE 8080
# MaxRAMPercentage: size the heap from the container's memory limit, not the node's.
# sun.net.inetaddr.ttl=5: don't cache DNS forever. RDS Multi-AZ failover works by
# repointing the endpoint's DNS name, so the JVM must re-resolve it to follow the new primary.
ENV JAVA_OPTS="-XX:MaxRAMPercentage=75 -Dsun.net.inetaddr.ttl=5"
ENTRYPOINT ["sh", "-c", "exec java $JAVA_OPTS -jar app.jar"]
