package dockair;

import static org.junit.jupiter.api.Assertions.assertEquals;
import static org.junit.jupiter.api.Assertions.assertTrue;

import java.net.URI;
import java.net.http.HttpClient;
import java.net.http.HttpRequest;
import java.net.http.HttpResponse;
import java.nio.charset.StandardCharsets;
import java.nio.file.Files;
import java.nio.file.Path;
import java.time.Duration;
import java.util.Arrays;
import java.util.concurrent.CopyOnWriteArrayList;
import org.junit.jupiter.api.Test;
import org.junit.jupiter.api.condition.EnabledIfEnvironmentVariable;
import org.junit.jupiter.api.io.TempDir;
import org.testcontainers.DockerClientFactory;
import org.testcontainers.containers.GenericContainer;
import org.testcontainers.containers.Network;
import org.testcontainers.containers.output.OutputFrame;
import org.testcontainers.containers.wait.strategy.Wait;
import org.testcontainers.containers.wait.strategy.WaitAllStrategy;
import org.testcontainers.images.builder.ImageFromDockerfile;
import org.testcontainers.images.builder.Transferable;
import org.testcontainers.utility.MountableFile;

/**
 * Testcontainers for Java 2.0 against the gateway selected by DOCKER_HOST, with its default
 * privileged Ryuk. ModulesTest covers the database, Redis and Kafka modules. The native Swift
 * test nativeTestcontainersJava runs both; see docs/TESTCONTAINERS.md.
 */
class GenericTest {
    @Test
    void nginxLifecycle(@TempDir Path dir) throws Exception {
        var frames = new CopyOnWriteArrayList<String>();
        try (var nginx = new GenericContainer<>("nginx:1.27-alpine")
                .withExposedPorts(80)
                .withEnv("PROOF", "env-ok")
                .withLabel("tc.proof", "label-ok")
                .withCopyToContainer(Transferable.of("pre-start-ok"), "/usr/share/nginx/html/proof.txt")
                .withLogConsumer((OutputFrame frame) -> frames.add(frame.getUtf8String()))
                .waitingFor(new WaitAllStrategy()
                        .withStrategy(Wait.forListeningPort())
                        .withStrategy(Wait.forHttp("/proof.txt").forResponsePredicate("pre-start-ok"::equals))
                        .withStrategy(Wait.forLogMessage(".*start worker processes.*", 1)))) {
            nginx.start();
            var url = "http://" + nginx.getHost() + ":" + nginx.getMappedPort(80) + "/proof.txt";
            var body = HttpClient.newHttpClient()
                    .send(HttpRequest.newBuilder(URI.create(url)).build(), HttpResponse.BodyHandlers.ofString())
                    .body();
            assertEquals("pre-start-ok", body);

            var result = nginx.execInContainer("sh", "-c", "echo $PROOF; echo err >&2; exit 3");
            assertEquals(3, result.getExitCode());
            assertEquals("env-ok\n", result.getStdout());
            assertEquals("err\n", result.getStderr());

            var file = dir.resolve("after.txt");
            Files.writeString(file, "post-start-ok");
            nginx.copyFileToContainer(MountableFile.forHostPath(file), "/tmp/after.txt");
            String back = nginx.copyFileFromContainer("/tmp/after.txt",
                    in -> new String(in.readAllBytes(), StandardCharsets.UTF_8));
            assertEquals("post-start-ok", back);
            Files.createDirectories(dir.resolve("tree/nested"));
            Files.writeString(dir.resolve("tree/nested/value"), "dir-ok");
            nginx.copyFileToContainer(MountableFile.forHostPath(dir.resolve("tree")), "/srv/tree");
            assertEquals("dir-ok", nginx.execInContainer("cat", "/srv/tree/nested/value").getStdout());

            assertTrue(nginx.getLogs().contains("start worker processes"));
            assertTrue(String.join("", frames).contains("start worker processes"));
            assertEquals("label-ok", nginx.getContainerInfo().getConfig().getLabels().get("tc.proof"));
        }
    }

    @Test
    void networkAliases() {
        try (var network = Network.newNetwork();
                var server = new GenericContainer<>("nginx:1.27-alpine")
                        .withNetwork(network)
                        .withNetworkAliases("web-alias")
                        .waitingFor(Wait.forLogMessage(".*start worker processes.*", 1));
                var client = new GenericContainer<>("alpine:3.22")
                        .withNetwork(network)
                        .withCommand("sh", "-c", "wget -qO- http://web-alias/ >/dev/null && echo alias-ok; sleep 60")
                        .waitingFor(Wait.forLogMessage(".*alias-ok.*", 1).withStartupTimeout(Duration.ofSeconds(60)))) {
            server.start();
            client.start();
        }
    }

    @Test
    void dockerfileBuild() {
        var image = new ImageFromDockerfile()
                .withFileFromString("Dockerfile",
                        "FROM alpine:3.22\nARG GREETING\nRUN echo \"$GREETING\" > /greeting\n"
                                + "CMD [\"sh\",\"-c\",\"cat /greeting; sleep 60\"]\n")
                .withBuildArg("GREETING", "built-ok");
        try (var built = new GenericContainer<>(image).waitingFor(Wait.forLogMessage(".*built-ok.*", 1))) {
            built.start();
        }
    }

    @Test
    void ryukCleansSession() {
        // Leave this session's running container and network to the default resource reaper.
        var network = Network.newNetwork();
        var workload = new GenericContainer<>("alpine:3.22")
                .withNetwork(network)
                .withCommand("sleep", "300");
        workload.start();
        var client = workload.getDockerClient();
        var session = workload.getContainerInfo().getConfig().getLabels().get(DockerClientFactory.TESTCONTAINERS_SESSION_ID_LABEL);
        assertEquals(DockerClientFactory.SESSION_ID, session);
        var reaper = client.listContainersCmd().exec().stream()
                .filter(container -> Arrays.asList(container.getNames()).contains("/testcontainers-ryuk-" + session))
                .findFirst().orElseThrow();
        assertEquals(Boolean.TRUE, client.inspectContainerCmd(reaper.getId()).exec().getHostConfig().getPrivileged());
        assertTrue(workload.isRunning());
        System.out.println("JUnit session left a running Alpine workload and network for privileged Ryuk");
    }

    @Test
    @EnabledIfEnvironmentVariable(named = "TESTCONTAINERS_REUSE_ENABLE", matches = "(?i)true")
    void reuse() {
        var first = new GenericContainer<>("alpine:3.22").withCommand("sleep", "600").withReuse(true);
        first.start();
        var second = new GenericContainer<>("alpine:3.22").withCommand("sleep", "600").withReuse(true);
        second.start();
        try {
            assertEquals(first.getContainerId(), second.getContainerId());
        } finally {
            first.getDockerClient().removeContainerCmd(first.getContainerId()).withForce(true).exec();
        }
    }
}
