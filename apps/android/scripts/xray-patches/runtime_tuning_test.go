package libXray

import "testing"

func TestIDrugAWGAndXrayRuntimeProcsCap(t *testing.T) {
	if got := boundedAndroidProcs(8); got != 3 {
		t.Fatalf("expected 8-core Android CPU capped to 3 procs, got %d", got)
	}
	if got := boundedAndroidProcs(2); got != 2 {
		t.Fatalf("expected 2-core CPU unchanged, got %d", got)
	}
}
