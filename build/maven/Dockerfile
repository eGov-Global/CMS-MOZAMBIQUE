FROM maven:3.9.6-amazoncorretto-17 AS build
ARG WORK_DIR
WORKDIR /app

# Copy project files
COPY ${WORK_DIR}/pom.xml ./pom.xml
COPY build/maven/start.sh ./start.sh
COPY ${WORK_DIR}/src ./src

# Build the project
RUN mvn -B -f /app/pom.xml package

# Runtime image – multi-arch base
# Java4Shell (CVE-2026-114938): off the unpatched JDK 17.0.18; eclipse-temurin:17-jre floats on the
#   17 minor line (auto-patches on rebuild, currently >= 17.0.21.1). Mirrors Digit-Core-Private 60a704d.
FROM eclipse-temurin:17-jre

WORKDIR /opt/egov

# Copy artifacts from the build stage
COPY --from=build /app/target/*.jar /app/start.sh /opt/egov/

# Normalize line endings (Debian-based Temurin has no dos2unix), make executable, and
# hand ownership to the non-root uid so the runtime can read/exec its files
RUN sed -i 's/\r$//' /opt/egov/start.sh && chmod +x /opt/egov/start.sh \
    && chown -R 65532:65532 /opt/egov

# Verify architecture inside the container
RUN uname -m

# Preserve the distroless nonroot uid (65532); the Temurin base otherwise defaults to root
USER 65532:65532

CMD ["/opt/egov/start.sh"]
