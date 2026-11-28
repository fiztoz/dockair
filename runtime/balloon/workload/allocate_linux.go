//go:build linux

// allocate_linux maps, fills, verifies and releases a 96 MiB anonymous region.
package main

import (
	"crypto/aes"
	"crypto/cipher"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"fmt"
	"os"
	"strings"
	"syscall"
	"time"
)

func read(path string) string {
	b, err := os.ReadFile(path)
	if err != nil {
		panic(err)
	}
	return strings.TrimSpace(string(b))
}

func main() {
	if len(os.Args) != 2 || (os.Args[1] != "1" && os.Args[1] != "2") {
		panic("expected conditioning (1) or recovery (2)")
	}
	const size = 96 << 20
	buf, err := syscall.Mmap(-1, 0, size, syscall.PROT_READ|syscall.PROT_WRITE,
		syscall.MAP_PRIVATE|syscall.MAP_ANON)
	if err != nil {
		panic(err)
	}
	block, err := aes.NewCipher(make([]byte, 32))
	if err != nil {
		panic(err)
	}
	iv := make([]byte, aes.BlockSize)
	iv[len(iv)-1] = os.Args[1][0] - '0'
	cipher.NewCTR(block, iv).XORKeyStream(buf, buf)
	// Allow the host to observe the charged pages before verifying and releasing.
	time.Sleep(time.Second)
	resident := ""
	for _, line := range strings.Split(read("/proc/self/status"), "\n") {
		if strings.HasPrefix(line, "RssAnon:") {
			resident = line
		}
	}
	digest := sha256.Sum256(buf)
	got := hex.EncodeToString(digest[:])
	// SHA-256 from an independent OpenSSL AES-256-CTR stream over 96 MiB of
	// zeroes, with a zero key and IV 1 or 2 in big-endian order.
	want := "986b0ded628eb429dd012bdaa098edf0fdf35c5d6cc201a4bee2d0bd38da7b73"
	if os.Args[1] == "2" {
		want = "99b897a52fbca2d1645d76e787281aff973dc933a9b99ae297b7918d095c56bf"
	}
	if got != want {
		panic(fmt.Sprintf("96 MiB verification failed: %s", got))
	}
	if err := syscall.Munmap(buf); err != nil {
		panic(err)
	}
	if err := json.NewEncoder(os.Stdout).Encode(map[string]any{
		"bytes": size, "iv": os.Args[1], "sha256": got, "unmapped": true,
		"residentAnonBeforeUnmap": resident,
	}); err != nil {
		panic(err)
	}
}
