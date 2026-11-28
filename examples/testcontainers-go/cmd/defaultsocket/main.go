package main

import (
	"context"
	"fmt"
	"io"
	"log"
	"os"
	"time"

	"github.com/testcontainers/testcontainers-go"
	"github.com/testcontainers/testcontainers-go/exec"
)

func main() {
	marker := os.Getenv("DOCKAIR_PROBE_MARKER")
	expected := os.Getenv("DOCKAIR_PROBE_EXPECT_SOCKET")
	if marker == "" || os.Getenv("DOCKAIR_PROBE_RECEIPT") == "" || expected == "" {
		log.Fatal("run verify-default-socket.py")
	}
	ctx, cancel := context.WithTimeout(context.Background(), 2*time.Minute)
	defer cancel()
	client, err := testcontainers.NewDockerClientWithOpts(ctx)
	if err != nil {
		log.Fatal(err)
	}
	if client.DaemonHost() != "unix://"+expected {
		log.Fatalf("unexpected discovered endpoint %s", client.DaemonHost())
	}
	fmt.Printf("DOCKAIR_SOCKET %s\n", expected)
	if err := client.Close(); err != nil {
		log.Fatal(err)
	}
	guest, err := testcontainers.Run(ctx, "alpine:3.22",
		testcontainers.WithLabels(map[string]string{"test.dockair.default-socket": marker}),
		testcontainers.WithEnv(map[string]string{"PROOF": marker}),
		testcontainers.WithCmd("sleep", "180"))
	if err != nil {
		log.Fatal(err)
	}
	code, reader, err := guest.Exec(ctx, []string{"sh", "-c", `printf %s "$PROOF"`}, exec.Multiplexed())
	if err != nil || code != 0 {
		log.Fatalf("exec returned %d, %v", code, err)
	}
	proof, err := io.ReadAll(reader)
	if err != nil || string(proof) != marker {
		log.Fatalf("unexpected guest proof %q, %v", proof, err)
	}
	receipt, err := os.ReadFile(os.Getenv("DOCKAIR_PROBE_RECEIPT"))
	if err != nil || string(receipt) != guest.GetContainerID() {
		log.Fatalf("unexpected gateway receipt %q, %v", receipt, err)
	}
	fmt.Printf("DOCKAIR_PROOF %s %s\n", marker, guest.GetContainerID())
	// The default reaper removes the workload when this process exits.
}
