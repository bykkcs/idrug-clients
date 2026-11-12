# iDRUG 2.0.2 networking cores

These are modified builds, not byte-identical copies of upstream executables.
The full build entrypoint is `scripts/build-hardened-cores.js` in the iDRUG
source distribution. Module locks are `native/core-locks/{xray,singBox}`.

Both use Go 1.27.1, CGO_ENABLED=0, windows/amd64 GOAMD64=v1, -trimpath,
-buildvcs=false, -mod=readonly, -s -w -buildid=.

* Xray 26.9.30: commit b26a91de4f3294e26a0ad0a970b81a386a41f789.
  klauspost/compress 1.19.1, grpc
  1.85.0-dev.0.20260825072537-93e31b48545e (the advisory's fixed commit).
  Build ./main; set core.build=idrug-hardened-b26a91d.
* sing-box 1.14.2: commit af6e64c3b69e6132ebaee0e1a3d24e93903f6709.
  x/crypto .57, x/net .59, x/sys .48, x/mod .41,
  grpc as above, chi/v5 5.3.2, go-jose/v4 4.1.5, dhcp
  0.0.0-20260901064844-234b97448fae.
  Build ./cmd/sing-box with tags with_gvisor,badlinkname,tfogo_checklinkname0,
  -checklinkname=0 and constant.Version=1.14.2.

No changes to upstream protocol source files. Module source/checksums can be
recovered using `go mod download` with the included locks; use `go mod verify`.
The updater rejects core binaries whose SHA-256 differs from the reviewed
manifest. The build script refuses changed upstream tags or non-reproducible
output. No Naive/Cronet, Tailscale, SSH server API, OpenVPN, or other optional
sing-box features are enabled; iDRUG uses TUN, SOCKS, direct routing and DoH.

GPL-3.0 and MPL-2.0 texts are distributed alongside these instructions.
Source archives and the local dependency locks accompany the release candidate;
they must also accompany any later public distribution/source offer.
