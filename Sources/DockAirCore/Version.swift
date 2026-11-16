public let dockAirVersion = "0.21.0"
public let dockerAPIVersion = "1.45"
/// The Docker Engine release whose API DockAir serves (Moby v26.1 is API 1.45). Moby reports
/// it as both `/version` Version and `/info` ServerVersion, and clients compare it with Docker
/// releases: Testcontainers for Java requires at least 1.6.0.
public let dockerEngineVersion = "26.1.0"
