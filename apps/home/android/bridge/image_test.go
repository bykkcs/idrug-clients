package bridge

import (
	"strings"
	"testing"
)

func TestExactFirmwareTargets(t *testing.T) {
	old := imageClaimMode
	t.Cleanup(func() { imageClaimMode = old })
	for b, m := range imageBoards {
		r := Report{Board: b, Model: m, ImageBoard: b, ImageTarget: "mediatek/filogic", ImageRevision: "r33553-be3d18fc70", ImagePayload: imagePayloads[b], Version: "25.12.7", Arch: "aarch64_cortex-a53", Manager: "apk", Lan: fixtureHost}
		imageClaimMode = ""
		if r.CheckImage(fixtureHost) == nil {
			t.Fatal("default phone build allowed a hardware-untested board")
		}
		imageClaimMode = "bench-only"
		if r.CheckImage(fixtureHost) != nil || r.Check(fixtureHost, false) == nil {
			t.Fatalf("invalid path for %s", b)
		}
		for _, change := range []func(*Report){
			func(x *Report) { x.ImageRevision = "" }, func(x *Report) { x.ImagePayload = "" }, func(x *Report) { x.ImagePayload = strings.Repeat("a", 64) }, func(x *Report) { x.ImageTarget = "ramips/mt7621" }, func(x *Report) { x.Model += "X" }, func(x *Report) { x.Board += "-ubootmod" }, func(x *Report) { x.ImageBoard = "" },
			func(x *Report) { x.Version = "25.12.6" }, func(x *Report) { x.Arch = "mips" }, func(x *Report) { x.Manager = "opkg" }, func(x *Report) { x.Lan = "127.0.0.1" }, func(x *Report) { x.Installed = true }, func(x *Report) { x.Busy = true },
		} {
			bad := r
			change(&bad)
			if bad.CheckImage(fixtureHost) == nil {
				t.Fatal(bad)
			}
		}
		prior := r
		prior.Owner = true
		prior.Busy = true
		if prior.CheckImage(fixtureHost) != nil {
			t.Fatal("interrupted pairing must check same verifier on the router")
		}
	}
	r, err := parseReport(fixtureStatus + "IMAGE_BOARD=cudy,wr3000s-v1\n")
	if err != nil || r.ImageBoard == "" || r.CheckImage(fixtureHost) == nil {
		t.Fatal("version must be exact")
	}
	_, err = parseReport(strings.Repeat("IMAGE_BOARD=x\n", 2) + fixtureStatus)
	if err == nil {
		t.Fatal("duplicate field")
	}
}

func TestImageClaimRejectedBeforeNetwork(t *testing.T) {
	old := imageClaimMode
	t.Cleanup(func() { imageClaimMode = old })
	imageClaimMode = ""
	if _, err := ClaimImage(fixtureHost, 22, "sha", "pw", "cudy,wr3000s-v1", strings.Repeat("a", 64)); err != errImage {
		t.Fatal(err)
	}
	imageClaimMode = "bench-only"
	for _, b := range []string{"unknown,board", "cudy,wr3000s-v1-ubootmod"} {
		if _, err := ClaimImage(fixtureHost, 22, "sha", "pw", b, strings.Repeat("a", 64)); err != errImage {
			t.Fatal(err)
		}
	}
}
