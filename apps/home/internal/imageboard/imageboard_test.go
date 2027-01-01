package imageboard

import "testing"

func TestBoardIsolation(t *testing.T) {
	old := Target
	defer func() { Target = old }()
	Target = ""
	if !Matches("cudy,wr3000s-v1") || !Matches("cudy,wr3000s-v1-ubootmod") || Matches("keenetic,kn-3711") || Matches("") {
		t.Fatal("package compatibility")
	}
	Target = "keenetic,kn-3711"
	for _, tc := range []struct {
		id string
		ok bool
	}{{Target, true}, {"KEENETIC,KN-3711", false}, {"keenetic,kn-3811", false}, {"keenetic,kn-3711-ubootmod", false}, {"", false}, {"cudy,wr3000s-v1", false}} {
		if Matches(tc.id) != tc.ok {
			t.Fatal(tc.id)
		}
	}
}
