package main

import (
	"strings"
	"testing"
)

func TestWorkerIsTheOnlyEntryPoint(t *testing.T) {
	hash := strings.Repeat("3a", 32)
	for _, x := range []struct {
		args   []string
		digest string
		valid  bool
	}{
		{[]string{"worker", "--profile-worker", `C:\рабочая папка\profile.json`}, hash, true},
		{[]string{"worker", "--profile-worker", `\\?\C:\path\profile.json`}, hash, true},
		{[]string{"worker", "--profile-worker", `C:\profile.json`}, "", false},
		{[]string{"worker", "--profile-worker", `C:\profile.json`}, strings.Repeat("z", 64), false},
		{[]string{"worker", "--profile-worker", "profile.json"}, hash, false},
		{[]string{"worker", "--profile-worker", `C:\file.dir`}, hash, false},
		{[]string{"worker", "--profile-worker", `C:\profile.json`, "extra"}, hash, false},
		{[]string{"worker", "--service", `C:\profile.json`}, hash, false},
		{[]string{"worker"}, hash, false},
	} {
		if validInvocation(x.args, x.digest) != x.valid {
			t.Errorf("unexpected validation for %v", x.args)
		}
	}
}
