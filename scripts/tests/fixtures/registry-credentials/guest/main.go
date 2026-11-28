// Minimal runnable ARM64 image payload for the localhost registry round-trip.
package main

import (
	"io"
	"os"
	"time"
)

func main() {
	if len(os.Args) == 2 && os.Args[1] == "print-proof" {
		file, err := os.Open("/proof.txt")
		if err != nil {
			panic(err)
		}
		defer file.Close()
		if _, err := io.Copy(os.Stdout, file); err != nil {
			panic(err)
		}
		return
	}
	time.Sleep(time.Hour)
}
