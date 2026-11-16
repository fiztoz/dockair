package verify

import (
	"io"
	"net"
	"strings"
	"testing"
	"time"

	kafkago "github.com/segmentio/kafka-go"
	"github.com/testcontainers/testcontainers-go"
	"github.com/testcontainers/testcontainers-go/modules/kafka"
	"github.com/testcontainers/testcontainers-go/modules/mongodb"
	"github.com/testcontainers/testcontainers-go/modules/mysql"
)

func dial(t *testing.T, address string) {
	t.Helper()
	conn, err := net.DialTimeout("tcp", address, 5*time.Second)
	if err != nil {
		t.Fatalf("dial %s: %v", address, err)
	}
	conn.Close()
}

func execOut(t *testing.T, c testcontainers.Container, cmd ...string) string {
	t.Helper()
	code, out, err := c.Exec(ctx(t), cmd)
	b, _ := io.ReadAll(out)
	if err != nil || code != 0 {
		t.Fatalf("exec %v code=%d err=%v out=%q", cmd, code, err, b)
	}
	return string(b)
}

func TestKafkaModule(t *testing.T) {
	c := ctx(t)
	k, err := kafka.Run(c, "confluentinc/confluent-local:7.5.0", kafka.WithClusterID("dockair"))
	testcontainers.CleanupContainer(t, k)
	if err != nil {
		t.Fatalf("kafka: %v", err)
	}
	brokers, err := k.Brokers(c)
	if err != nil || len(brokers) == 0 {
		t.Fatalf("brokers %v: %v", brokers, err)
	}
	dial(t, brokers[0])
	execOut(t, k, "kafka-topics", "--bootstrap-server", "localhost:9092", "--create", "--topic", "proof")
	// From the host, through the advertised listener on the mapped port.
	w := &kafkago.Writer{Addr: kafkago.TCP(brokers[0]), Topic: "proof"}
	if err := w.WriteMessages(c, kafkago.Message{Value: []byte("from-host")}); err != nil {
		t.Fatalf("produce: %v", err)
	}
	w.Close()
	r := kafkago.NewReader(kafkago.ReaderConfig{Brokers: brokers, Topic: "proof", Partition: 0})
	defer r.Close()
	m, err := r.ReadMessage(c)
	if err != nil || string(m.Value) != "from-host" {
		t.Fatalf("consume %q: %v", m.Value, err)
	}
}

func TestMySQLModule(t *testing.T) {
	c := ctx(t)
	m, err := mysql.Run(c, "mysql:8.4", mysql.WithDatabase("app"), mysql.WithUsername("app"), mysql.WithPassword("secret"))
	testcontainers.CleanupContainer(t, m)
	if err != nil {
		t.Fatalf("mysql: %v", err)
	}
	host, _ := m.Host(c)
	port, _ := m.MappedPort(c, "3306/tcp")
	dial(t, net.JoinHostPort(host, port.Port()))
	if out := execOut(t, m, "mysql", "-uapp", "-psecret", "app", "-Nse", "select 40+2"); !strings.Contains(out, "42") {
		t.Fatalf("mysql %q", out)
	}
}

func TestMongoModule(t *testing.T) {
	c := ctx(t)
	m, err := mongodb.Run(c, "mongo:7")
	testcontainers.CleanupContainer(t, m)
	if err != nil {
		t.Fatalf("mongo: %v", err)
	}
	uri, err := m.ConnectionString(c)
	if err != nil {
		t.Fatalf("uri: %v", err)
	}
	dial(t, strings.TrimSuffix(strings.TrimPrefix(uri, "mongodb://"), "/"))
	if out := execOut(t, m, "mongosh", "--quiet", "--eval", "db.runCommand({ping:1}).ok"); !strings.Contains(out, "1") {
		t.Fatalf("mongo %q", out)
	}
}
