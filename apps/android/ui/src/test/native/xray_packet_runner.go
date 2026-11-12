package main

import (
	"bufio"
	"encoding/json"
	"fmt"
	libxray "github.com/xtls/libxray"
	"os"
	"runtime"
)

func main() {
	scanner := bufio.NewScanner(os.Stdin)
	scanner.Buffer(make([]byte, 4096), 16*1024*1024)
	for scanner.Scan() {
		var request struct {
			Method string `json:"method"`
		}
		_ = json.Unmarshal(scanner.Bytes(), &request)
		if request.Method == "fixtureIdleExit" {
			fmt.Printf("{\"success\":true,\"retired\":%d}\n", libxray.RetireIdleTransports())
		} else if request.Method == "fixtureMemory" {
			runtime.GC()
			var stats runtime.MemStats
			runtime.ReadMemStats(&stats)
			response, _ := json.Marshal(map[string]any{"success": true,
				"heap": stats.HeapAlloc, "stack": stats.StackInuse, "goroutines": runtime.NumGoroutine()})
			fmt.Println(string(response))
		} else {
			fmt.Println(libxray.Invoke(scanner.Text()))
		}
	}
	libxray.Invoke(`{"apiVersion":3,"method":"stopXray","payload":{}}`)
}
