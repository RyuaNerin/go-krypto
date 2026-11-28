package main

import (
	"flag"
	"fmt"
	"log"
	"runtime"
	"strings"

	"golang.org/x/sys/cpu"
)

func main() {
	githubOutput := flag.Bool("github-output", false, "report missing CPU support as GitHub Actions output instead of failing")
	flag.Parse()

	if runtime.GOARCH != "amd64" {
		log.Fatalf("amd64 CPU check requires GOARCH=amd64, got %s", runtime.GOARCH)
	}

	var missing []string
	for _, feature := range []struct {
		name      string
		supported bool
	}{
		{"SSE2", cpu.X86.HasSSE2},
		{"SSSE3", cpu.X86.HasSSSE3},
		{"SSE4.1", cpu.X86.HasSSE41},
		{"SSE4.2", cpu.X86.HasSSE42},
		{"AVX", cpu.X86.HasAVX},
		{"AVX2", cpu.X86.HasAVX2},
		{"AVX512F", cpu.X86.HasAVX512F},
		{"AVX512VL", cpu.X86.HasAVX512VL},
	} {
		log.Printf("%s supported: %t", feature.name, feature.supported)
		if !feature.supported {
			missing = append(missing, feature.name)
		}
	}
	if len(missing) == 0 {
		log.Print("All CPU features required for the amd64 tests are available")
		return
	}
	if *githubOutput {
		// Only emit true so supported matrix jobs cannot clear another job's request.
		fmt.Printf("%s=true\n", runtime.GOOS)
		return
	}
	log.Fatalf("amd64 tests require missing CPU features: %s", strings.Join(missing, ", "))
}
