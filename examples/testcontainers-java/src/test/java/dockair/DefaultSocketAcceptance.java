package dockair;

import static org.junit.jupiter.api.Assertions.assertEquals;

import java.io.BufferedReader;
import java.nio.charset.StandardCharsets;
import java.nio.file.Files;
import java.nio.file.Path;
import org.junit.jupiter.api.Test;
import org.testcontainers.DockerClientFactory;
import org.testcontainers.containers.GenericContainer;

// Selected explicitly by verify-default-socket.py, outside the ordinary Surefire test patterns.
class DefaultSocketAcceptance {
    @Test
    void discoverSocket() throws Exception {
        var marker = System.getenv("DOCKAIR_PROBE_MARKER");
        var pipe = Path.of(System.getenv("DOCKAIR_PROBE_RECEIPT"));
        var expected = System.getenv("DOCKAIR_PROBE_EXPECT_SOCKET");
        var discovered = DockerClientFactory.instance().getTransportConfig().getDockerHost();
        assertEquals("unix", discovered.getScheme());
        assertEquals(expected, discovered.getPath());
        System.out.println("DOCKAIR_SOCKET " + discovered.getPath());
        var guest = new GenericContainer<>("alpine:3.22")
                .withLabel("test.dockair.default-socket", marker)
                .withEnv("PROOF", marker)
                .withCommand("sleep", "180");
        guest.start();
        var result = guest.execInContainer("sh", "-c", "printf %s \"$PROOF\"");
        assertEquals(0, result.getExitCode());
        assertEquals(marker, result.getStdout());
        try (BufferedReader receipt = Files.newBufferedReader(pipe, StandardCharsets.US_ASCII)) {
            assertEquals(guest.getContainerId(), receipt.readLine());
        }
        System.out.println("DOCKAIR_PROOF " + marker + " " + guest.getContainerId());
        // Leave this live workload to the default session reaper.
    }
}
