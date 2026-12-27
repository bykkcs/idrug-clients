package mobilebudget

import "testing"

func TestMobileBudgetComfortableHeadroom(t *testing.T) {
	r := Reading{Live: 4 * MiB, Objects: 4 * MiB, Managed: 12 * MiB, Free: MiB}
	const current = 20 * MiB
	for _, tc := range []struct {
		name      string
		footprint uint64
		pressure  bool
		want      int64
	}{
		{"comfortable", 16_000_000, false, 15 * MiB},
		{"tapered", 23_000_000, false, 13*MiB + 500_000},
		{"warning", 24_000_000, false, 13 * MiB},
		{"system_warning", 16_000_000, true, 11 * MiB},
		{"emergency", 32_000_000, false, 11 * MiB},
		{"missing_sample", 0, false, current},
	} {
		t.Run(tc.name, func(t *testing.T) {
			if got := r.Target(tc.footprint, current, tc.pressure); got != tc.want {
				t.Fatalf("target=%d want=%d", got, tc.want)
			}
		})
	}
}

func TestMobileBudgetTransportPressureHysteresis(t *testing.T) {
	defer transportConstrained.Store(false)
	ObserveTransportPressure(16_000_000, false)
	if !AllowWideWindows() {
		t.Fatal("comfortable footprint did not admit wider windows")
	}
	ObserveTransportPressure(24_000_000, false)
	if AllowWideWindows() {
		t.Fatal("warning admitted new wide windows")
	}
	ObserveTransportPressure(22_000_000, false)
	if AllowWideWindows() {
		t.Fatal("recovered prematurely")
	}
	ObserveTransportPressure(19_000_000, false)
	if !AllowWideWindows() {
		t.Fatal("did not recover below hysteresis threshold")
	}
	ObserveTransportPressure(16_000_000, true)
	if AllowWideWindows() {
		t.Fatal("OS pressure was ignored")
	}
	ObserveTransportPressure(0, false)
	if AllowWideWindows() {
		t.Fatal("unknown footprint released pressure")
	}
}
