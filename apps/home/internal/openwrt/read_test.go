package openwrt

import (
	"os"
	"path/filepath"
	"reflect"
	"strings"
	"testing"
)

func fixture(t *testing.T, data string) string {
	t.Helper()
	path := filepath.Join(t.TempDir(), "sample")
	if err := os.WriteFile(path, []byte(data), 0600); err != nil {
		t.Fatal(err)
	}
	return path
}

func TestRead(t *testing.T) {
	leases := fixture(t, `
0 02:aa:bb:CC:dd:ee 192.168.1.12 Pixel-9 *
0 02:00:04:ab:cd:ef 192.168.1.42 * 01:02:00:04:ab:cd:ef
1 02:00:04:ab:cd:11 192.168.1.43 Expired *
`)
	dev := fixture(t, `Inter-| Receive | Transmit
 face |bytes packets errs drop fifo frame compressed multicast|bytes packets errs drop fifo colls carrier compressed
 pppoe-wan6:  98 0 0 0 0 0 0 0  42 0 0 0 0 0 0 0
 pppoe-wan:18446744073709551615 22 33 0 0 1 77 9  12345678901 12 0 0 0 0 0 0
`)
	got, err := Read(leases, dev, "pppoe-wan")
	if err != nil {
		t.Fatal(err)
	}
	want := Snapshot{
		Clients: []Client{
			{MAC: "02:00:04:AB:CD:EF", IP: "192.168.1.42"},
			{MAC: "02:AA:BB:CC:DD:EE", IP: "192.168.1.12", Name: "Pixel-9"},
		},
		RXBytes: 18446744073709551615,
		TXBytes: 12345678901,
	}
	if !reflect.DeepEqual(got, want) {
		t.Fatalf("got %+v, want %+v", got, want)
	}
}

func TestReadClients(t *testing.T) {
	const leases = `
100 02:00:00:00:00:01 10.1.1.1 Expired *
99 02:00:00:00:00:02 10.1.1.2 Past *
105 02:00:00:00:00:03 10.1.1.3 First *
108 02:00:00:00:00:03 10.1.1.8 Last *
108 02:00:00:00:00:04 10.1.1.8 Tie *
110 02:00:00:00:00:05 10.1.1.5 Conflict *
0 02:00:00:00:00:06 10.1.1.5 TV_2 *
0 02:00:00:00:00:07 10.1.1.7 <script> *
0 02:00:00:00:00:08 10.1.1.9.9 BadIP *
0 02:00:00:00:00:09 224.1.1.9 Multicast *
0 xx 10.1.1.10 BadMAC *
0 00:00:00:00:00:00 10.1.1.11 Zero *
0 ff:ff:ff:ff:ff:ff 10.1.1.12 Broadcast *
0 02:00:00:00:00:13 fd00::1 IPv6 *
0 02:00:00:00:00:14 10.1.1.14
duid 00:01:00:01:23:45
nan 02:00:00:00:00:16 10.1.1.16 Invalid *
`
	got, err := readClients(strings.NewReader(leases), 100)
	want := []Client{
		{MAC: "02:00:00:00:00:03", IP: "10.1.1.8", Name: "Last"},
		{MAC: "02:00:00:00:00:06", IP: "10.1.1.5", Name: "TV_2"},
		{MAC: "02:00:00:00:00:07", IP: "10.1.1.7"},
	}
	if err != nil || !reflect.DeepEqual(got, want) {
		t.Fatalf("got %+v, %v, want %+v", got, err, want)
	}
}

func TestReadEmptyAndErrors(t *testing.T) {
	empty := fixture(t, "")
	dev := fixture(t, `wan: 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0`)
	got, err := Read(empty, dev, "wan")
	if err != nil || got.Clients == nil || len(got.Clients) != 0 || got.RXBytes != 0 || got.TXBytes != 0 {
		t.Fatalf("empty snapshot: %+v, %v", got, err)
	}
	missing := filepath.Join(t.TempDir(), "missing")
	for _, tc := range [][3]string{
		{empty, dev, ""},
		{missing, dev, "wan"},
		{empty, missing, "wan"},
		{empty, dev, "wan6"},
		{empty, fixture(t, "wan: 45 4"), "wan"},
		{empty, fixture(t, "wan: -1 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0"), "wan"},
		{empty, fixture(t, "wan: 1 0 0 0 0 0 0 0 abc 0 0 0 0 0 0 0"), "wan"},
		{fixture(t, strings.Repeat("x", 70000)), dev, "wan"},
	} {
		if got, err := Read(tc[0], tc[1], tc[2]); err == nil {
			t.Errorf("Read%v: unexpected success %+v", tc, got)
		}
	}
}

func TestIndependentReadings(t *testing.T) {
	leases := fixture(t, "0 02:00:00:00:00:01 10.1.1.1 Phone *\n")
	dev := fixture(t, "wan: 100 0 0 0 0 0 0 0 20 0 0 0 0 0 0 0\n")
	missing := filepath.Join(t.TempDir(), "missing")
	for _, tc := range []struct {
		name, leases, netdev string
		want                 Snapshot
	}{
		{"missing leases", missing, dev, Snapshot{
			Clients: []Client{}, RXBytes: 100, TXBytes: 20, MissingDHCP: true,
		}},
		{"unreadable leases", fixture(t, strings.Repeat("x", 70000)), dev, Snapshot{
			Clients: []Client{}, RXBytes: 100, TXBytes: 20, MissingDHCP: true,
		}},
		{"missing counters", leases, missing, Snapshot{
			Clients: []Client{{MAC: "02:00:00:00:00:01", IP: "10.1.1.1", Name: "Phone"}}, MissingWAN: true,
		}},
		{"both missing", missing, missing, Snapshot{
			Clients: []Client{}, MissingWAN: true, MissingDHCP: true,
		}},
	} {
		t.Run(tc.name, func(t *testing.T) {
			got, err := Read(tc.leases, tc.netdev, "wan")
			if err == nil || !reflect.DeepEqual(got, tc.want) {
				t.Fatalf("got %+v (%v), want %+v and error", got, err, tc.want)
			}
		})
	}
}
