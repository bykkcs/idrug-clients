package owner

import "testing"

func TestWiFiRequiresOwnerKey(t *testing.T) {
	_, h := panel(t)
	owner := login(t, h, nil)
	check(t, request(h, "PUT", passwordPath, samplePassword, owner), 200)
	w := request(h, "POST", sessionPath, samplePassword, nil)
	check(t, w, 200)
	password := w.Result().Cookies()[0]
	for _, r := range [][2]string{{"GET", "/api/v1/wifi"}, {"GET", "/api/v1/%77ifi"}, {"POST", "/api/v1/wifi/apply"}, {"POST", "/api/v1/wifi/confirm"}, {"POST", "/api/v1/connect"}, {"POST", "/api/v1/%63onnect"}} {
		check(t, request(h, r[0], r[1], "", nil), 401)
		check(t, request(h, r[0], r[1], "", password), 403)
		check(t, request(h, r[0], r[1], "", owner), 204)
	}
	check(t, request(h, "GET", "/api/v1/plan", "", password), 204)
	check(t, request(h, "POST", "/api/v1/pilot", "", password), 204)
}
