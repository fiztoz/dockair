// Package verify runs testcontainers-go 0.45 against the gateway selected by DOCKER_HOST,
// with Ryuk enabled: wait strategies, exec, file copies, logs, networks with aliases,
// Dockerfile builds, reuse, and the PostgreSQL, Redis, MySQL, MongoDB and Kafka modules
// (modules_test.go). The native Swift test
// nativeTestcontainersGo starts a private gateway and runs it; see docs/TESTCONTAINERS.md.
package verify

import (
	"bufio"
	"context"
	"fmt"
	"io"
	"net"
	"net/http"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/testcontainers/testcontainers-go"
	"github.com/testcontainers/testcontainers-go/modules/postgres"
	"github.com/testcontainers/testcontainers-go/modules/redis"
	"github.com/testcontainers/testcontainers-go/network"
	"github.com/testcontainers/testcontainers-go/wait"
)

func ctx(t *testing.T) context.Context {
	c, cancel := context.WithTimeout(context.Background(), 5*time.Minute)
	t.Cleanup(cancel)
	return c
}

type collector struct {
	mu    sync.Mutex
	lines []string
}

func (c *collector) Accept(l testcontainers.Log) {
	c.mu.Lock()
	defer c.mu.Unlock()
	c.lines = append(c.lines, string(l.Content))
}

func (c *collector) text() string {
	c.mu.Lock()
	defer c.mu.Unlock()
	return strings.Join(c.lines, "")
}

func TestGenericNginx(t *testing.T) {
	c := ctx(t)
	logs := &collector{}
	ngx, err := testcontainers.Run(c, "nginx:1.27-alpine",
		testcontainers.WithExposedPorts("80/tcp"),
		testcontainers.WithEnv(map[string]string{"PROOF": "env-ok"}),
		testcontainers.WithLabels(map[string]string{"tc.proof": "label-ok"}),
		testcontainers.WithFiles(testcontainers.ContainerFile{
			Reader: strings.NewReader("pre-start-ok"), ContainerFilePath: "/usr/share/nginx/html/proof.txt", FileMode: 0o644}),
		testcontainers.WithLogConsumers(logs),
		testcontainers.WithWaitStrategy(wait.ForAll(
			wait.ForListeningPort("80/tcp"),
			wait.ForHTTP("/proof.txt").WithPort("80/tcp").WithResponseMatcher(func(b io.Reader) bool {
				d, _ := io.ReadAll(b)
				return string(d) == "pre-start-ok"
			}),
			wait.ForLog("start worker processes"),
		)),
	)
	testcontainers.CleanupContainer(t, ngx)
	if err != nil {
		t.Fatalf("run: %v", err)
	}
	endpoint, err := ngx.PortEndpoint(c, "80/tcp", "http")
	if err != nil {
		t.Fatalf("endpoint: %v", err)
	}
	resp, err := http.Get(endpoint + "/proof.txt")
	if err != nil {
		t.Fatalf("get: %v", err)
	}
	resp.Body.Close()

	code, out, err := ngx.Exec(c, []string{"sh", "-c", "echo $PROOF; echo err >&2; exit 3"})
	if err != nil || code != 3 {
		t.Fatalf("exec code=%d err=%v", code, err)
	}
	b, _ := io.ReadAll(out)
	if !strings.Contains(string(b), "env-ok") {
		t.Fatalf("exec output %q", b)
	}

	if err := ngx.CopyToContainer(c, []byte("post-start-ok"), "/tmp/after.txt", 0o600); err != nil {
		t.Fatalf("copy to: %v", err)
	}
	rc, err := ngx.CopyFileFromContainer(c, "/tmp/after.txt")
	if err != nil {
		t.Fatalf("copy from: %v", err)
	}
	got, _ := io.ReadAll(rc)
	rc.Close()
	if string(got) != "post-start-ok" {
		t.Fatalf("copied back %q", got)
	}

	dir := t.TempDir()
	os.WriteFile(filepath.Join(dir, "a.txt"), []byte("dir-ok"), 0o644)
	if err := ngx.CopyDirToContainer(c, dir, "/tmp/", 0o755); err != nil {
		t.Fatalf("copy dir: %v", err)
	}
	if code, _, _ := ngx.Exec(c, []string{"test", "-f", "/tmp/" + filepath.Base(dir) + "/a.txt"}); code != 0 {
		t.Fatalf("copied dir missing")
	}

	rl, err := ngx.Logs(c)
	if err != nil {
		t.Fatalf("logs: %v", err)
	}
	all, _ := io.ReadAll(rl)
	rl.Close()
	if !strings.Contains(string(all), "start worker processes") {
		t.Fatalf("logs missing line")
	}
	if !strings.Contains(logs.text(), "start worker processes") {
		t.Fatalf("log consumer missed line: %q", logs.text())
	}

	insp, err := ngx.Inspect(c)
	if err != nil || insp.Config.Labels["tc.proof"] != "label-ok" {
		t.Fatalf("inspect: %v", err)
	}
	timeout := 2 * time.Second
	if err := ngx.Stop(c, &timeout); err != nil {
		t.Fatalf("stop: %v", err)
	}
	if err := ngx.Start(c); err != nil {
		t.Fatalf("restart: %v", err)
	}
	endpoint, err = ngx.PortEndpoint(c, "80/tcp", "http")
	if err != nil {
		t.Fatalf("endpoint after restart: %v", err)
	}
	if resp, err := http.Get(endpoint + "/proof.txt"); err != nil {
		t.Fatalf("get after restart: %v", err)
	} else {
		resp.Body.Close()
	}
}

func TestNetworkAliases(t *testing.T) {
	c := ctx(t)
	nw, err := network.New(c)
	if err != nil {
		t.Fatalf("network: %v", err)
	}
	testcontainers.CleanupNetwork(t, nw)
	server, err := testcontainers.Run(c, "nginx:1.27-alpine",
		network.WithNetwork([]string{"web-alias"}, nw),
		testcontainers.WithWaitStrategy(wait.ForLog("start worker processes")))
	testcontainers.CleanupContainer(t, server)
	if err != nil {
		t.Fatalf("server: %v", err)
	}
	client, err := testcontainers.Run(c, "alpine:3.22",
		network.WithNetwork(nil, nw),
		testcontainers.WithCmd("sh", "-c", "wget -qO- http://web-alias/ >/dev/null && echo alias-ok; sleep 30"),
		testcontainers.WithWaitStrategy(wait.ForLog("alias-ok").WithStartupTimeout(30*time.Second)))
	testcontainers.CleanupContainer(t, client)
	if err != nil {
		t.Fatalf("client: %v", err)
	}
}

func TestDockerfileBuild(t *testing.T) {
	c := ctx(t)
	dir := t.TempDir()
	os.WriteFile(filepath.Join(dir, "Dockerfile"), []byte("FROM alpine:3.22\nARG GREETING\nRUN echo \"$GREETING\" > /greeting\nCMD [\"sh\",\"-c\",\"cat /greeting; sleep 30\"]\n"), 0o644)
	greeting := "built-ok"
	built, err := testcontainers.GenericContainer(c, testcontainers.GenericContainerRequest{
		ContainerRequest: testcontainers.ContainerRequest{
			FromDockerfile: testcontainers.FromDockerfile{Context: dir, BuildArgs: map[string]*string{"GREETING": &greeting}},
			WaitingFor:     wait.ForLog("built-ok"),
		},
		Started: true,
	})
	testcontainers.CleanupContainer(t, built)
	if err != nil {
		t.Fatalf("build: %v", err)
	}
}

func TestReuse(t *testing.T) {
	c := ctx(t)
	req := testcontainers.GenericContainerRequest{
		ContainerRequest: testcontainers.ContainerRequest{
			Image: "alpine:3.22", Name: "tc-reuse-proof", Cmd: []string{"sleep", "300"},
		},
		Started: true, Reuse: true,
	}
	first, err := testcontainers.GenericContainer(c, req)
	testcontainers.CleanupContainer(t, first)
	if err != nil {
		t.Fatalf("first: %v", err)
	}
	second, err := testcontainers.GenericContainer(c, req)
	if err != nil {
		t.Fatalf("second: %v", err)
	}
	if first.GetContainerID() != second.GetContainerID() {
		t.Fatalf("not reused: %s vs %s", first.GetContainerID(), second.GetContainerID())
	}
}

func TestPostgresModule(t *testing.T) {
	c := ctx(t)
	pg, err := postgres.Run(c, "postgres:17-alpine",
		postgres.WithDatabase("app"), postgres.WithUsername("app"), postgres.WithPassword("secret"),
		postgres.BasicWaitStrategies())
	testcontainers.CleanupContainer(t, pg)
	if err != nil {
		t.Fatalf("postgres: %v", err)
	}
	dsn, err := pg.ConnectionString(c, "sslmode=disable")
	if err != nil || !strings.Contains(dsn, "app") {
		t.Fatalf("dsn %q: %v", dsn, err)
	}
	code, out, err := pg.Exec(c, []string{"psql", "-U", "app", "-d", "app", "-tAc", "select 40+2"})
	b, _ := io.ReadAll(out)
	if err != nil || code != 0 || !strings.Contains(string(b), "42") {
		t.Fatalf("psql code=%d %q %v", code, b, err)
	}
	if err := pg.Snapshot(c); err != nil {
		t.Fatalf("snapshot: %v", err)
	}
	if err := pg.Restore(c); err != nil {
		t.Fatalf("restore: %v", err)
	}
	host, _ := pg.Host(c)
	port, _ := pg.MappedPort(c, "5432/tcp")
	conn, err := net.DialTimeout("tcp", net.JoinHostPort(host, port.Port()), 5*time.Second)
	if err != nil {
		t.Fatalf("dial: %v", err)
	}
	conn.Close()
}

func TestRedisModule(t *testing.T) {
	c := ctx(t)
	rd, err := redis.Run(c, "redis:7.4-alpine")
	testcontainers.CleanupContainer(t, rd)
	if err != nil {
		t.Fatalf("redis: %v", err)
	}
	uri, err := rd.ConnectionString(c)
	if err != nil {
		t.Fatalf("uri: %v", err)
	}
	conn, err := net.DialTimeout("tcp", strings.TrimPrefix(uri, "redis://"), 5*time.Second)
	if err != nil {
		t.Fatalf("dial: %v", err)
	}
	defer conn.Close()
	fmt.Fprint(conn, "PING\r\n")
	line, _ := bufio.NewReader(conn).ReadString('\n')
	if line != "+PONG\r\n" {
		t.Fatalf("ping %q", line)
	}
}
