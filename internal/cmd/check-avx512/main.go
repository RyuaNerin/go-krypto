package main

import (
	"log"

	"golang.org/x/sys/cpu"
)

func main() {
	for _, feature := range []struct {
		name      string
		supported bool
	}{
		{"SSE2", cpu.X86.HasSSE2},
		{"SSSE3", cpu.X86.HasSSSE3},
		{"AVX", cpu.X86.HasAVX},
		{"AVX2", cpu.X86.HasAVX2},
		{"AVX512F", cpu.X86.HasAVX512F},
		{"AVX512VL", cpu.X86.HasAVX512VL},
	} {
		if !feature.supported {
			log.Fatalf("AVX512 tests require CPU feature %s", feature.name)
		}
	}
	log.Print("All CPU features required for the AVX512 tests are available")
}
