set -euo pipefail
root=$PWD
version=v1.260327.1-0.20261021115930-1b1647cd9ddf
mkdir -p build
cd build
go mod download -json github.com/xtls/xray-core@$version >module.json || { cat module.json; exit 1; }
rm -rf xray
mkdir xray
cp -R "$(go env GOMODCACHE)/github.com/xtls/xray-core@$version/." xray/
chmod -R u+w xray
cd xray
patches="$root/../android/scripts/xray-patches"
native_path="$root/../android/scripts/native-path"

for name in \
  core \
  activity-timer-lifetime \
  transports \
  dns \
  dns-tcp-cancellation \
  dns-owner-lifetime \
  dns-quic-lifetime \
  dns-cache-publication \
  dns-waiter-cancellation \
  hysteria-lifetime \
  grpc-drain \
  udp-dispatcher-lifetime \
  udp-dial-cancellation \
  inbound_runtime \
  observatory_network \
  burst-network-lifetime \
  burst-config-bounds; do
  if [[ $name == transports ]]; then
    # iOS supplies its own XHTTP sources. Only share the core and gRPC
    # changes and fail if the shared file introduces an unknown target.
    awk '
      /^--- a\// {
        keep = ($2 == "a/core/xray.go" || $2 == "a/transport/internet/grpc/dial.go")
        if (keep) targets++
        else if ($2 !~ /^a\/transport\/internet\/splithttp\//) exit 1
      }
      keep
      END { if (targets != 2) exit 1 }
    ' "$patches/$name.patch" | patch --batch --forward -p1
  else
    patch --batch --forward -p1 < "$patches/$name.patch"
  fi
done

mkdir -p common/idrugpath
cp "$native_path/gate.go" "$native_path/health.go" common/idrugpath/
cp "$patches/persistent.go" app/dns/fakedns/idrug_persistent.go
cp "$patches/udp_dial_context.go" transport/internet/idrug_udp_context.go
cp "$patches/inbound_runtime.go" app/proxyman/inbound/idrug_runtime.go
cp "$patches/dns_runtime.go" app/dns/idrug_runtime.go
cp "$patches/dns_owner_lifetime.go" app/dns/idrug_owner_lifetime.go
cp "$patches/hysteria_runtime.go" transport/internet/hysteria/idrug_runtime.go
cp "$patches/grpc_runtime.go" transport/internet/grpc/idrug_runtime.go

# Hook CompactGeo into geodata registries + drop unused hot-reload protobuf rule slices (~35 MiB peak RAM savings in 50 MiB NE).
python3 - <<'PY'
p = "common/geodata/rule_parser.go"
t = open(p, "r", encoding="utf-8").read()
old_check = "if err := checkFile(file, code); err != nil {\n\t\treturn nil, err\n\t}"
new_check = "if !hasCompactGeo(file, code) {\n\t\tif err := checkFile(file, code); err != nil {\n\t\t\treturn nil, err\n\t\t}\n\t}"
assert t.count(old_check) == 2, f"Expected 2 checkFile blocks in {p}, found {t.count(old_check)}"
open(p, "w", encoding="utf-8").write(t.replace(old_check, new_check))

for path, old, new in [
    ("common/geodata/ip_registry.go",
     "func (r *IPRegistry) BuildIPMatcher(rules []*IPRule) (IPMatcher, error) {\n\tr.mu.Lock()\n\tdefer r.mu.Unlock()\n",
     "func (r *IPRegistry) BuildIPMatcher(rules []*IPRule) (IPMatcher, error) {\n\tif m, ok := tryBuildCompactIPMatcher(rules); ok {\n\t\treturn m, nil\n\t}\n\tr.mu.Lock()\n\tdefer r.mu.Unlock()\n"),
    ("common/geodata/domain_registry.go",
     "func (r *DomainRegistry) BuildDomainMatcher(rules []*DomainRule) (DomainMatcher, error) {\n\tr.mu.Lock()\n\tdefer r.mu.Unlock()\n",
     "func (r *DomainRegistry) BuildDomainMatcher(rules []*DomainRule) (DomainMatcher, error) {\n\tif m, ok := tryBuildCompactDomainMatcher(rules); ok {\n\t\treturn m, nil\n\t}\n\tr.mu.Lock()\n\tdefer r.mu.Unlock()\n"),
    ("common/geodata/ip_registry.go", "NewDynamicIPMatcher(rules, m)", "NewDynamicIPMatcher(nil, m)"),
    ("common/geodata/domain_registry.go", "NewDynamicDomainMatcher(rules, m)", "NewDynamicDomainMatcher(nil, m)"),
    ("proxy/tun/tun_darwin.go", "\nfunc NewTun(", "\nfunc newDarwinTun("),
]:
    with open(path, "r", encoding="utf-8") as f:
        text = f.read()
    assert old in text, f"Expected pattern {old!r} in {path}"
    with open(path, "w", encoding="utf-8") as f:
        f.write(text.replace(old, new, 1))
PY

cp "$root/Core/compact_geo.go" common/geodata/idrug_compact.go
cp "$root/Core/packet.go" proxy/tun/packet_mobile.go
python3 "$root/Core/patch-retry.py"
mkdir -p mobile mobilejson
cp "$root/Core/mobilejson.go" mobilejson/
cp "$root/Core/mobilejson_compile.go" mobilejson/
cp "$root/Core/geotables.go" mobilejson/
cp "$root/Core/bridge.go" mobile/main.go
cp "$root/Core/bridge_app.go" mobile/compile_app.go
cp "$root/Core/diag.go" mobile/diag.go
cp "$root/Core/ipc.go" mobile/ipc.go
cp "$root/Core/awg.go" mobile/awg.go
cp "$root/Core/awg_ios.go" mobile/awg_ios.go
go get github.com/amnezia-vpn/amneziawg-go/v3/device@v3.1.20260814
export GOOS=ios GOARCH=arm64 CGO_ENABLED=1
for sdk in iphoneos iphonesimulator; do
  if [[ ${IOS_SIMULATOR_ONLY:-0} == 1 && $sdk == iphoneos ]]; then continue; fi
  if [[ ${IOS_DEVICE_ONLY:-0} == 1 && $sdk == iphonesimulator ]]; then continue; fi
  target=arm64-apple-ios16.0
  if [[ $sdk == iphonesimulator ]]; then target=$target-simulator; fi
  export CC="$(xcrun --sdk "$sdk" -f clang)"
  export CGO_CFLAGS="-isysroot $(xcrun --sdk "$sdk" --show-sdk-path) -target $target"
  export CGO_LDFLAGS="$CGO_CFLAGS"
  mkdir -p "../$sdk"
  # Host app links libDrug.a (with infra/conf compiler for iDrugPkg2 & iDrugPB1).
  go build -trimpath -buildmode=c-archive -ldflags="-s -w" -o "../$sdk/libDrug.a" ./mobile
  lipo "../$sdk/libDrug.a" -verify_arch arm64
  # PacketTunnel links libDrugTunnel.a (-tags tunnel: zero infra/conf, zero server inbounds).
  go build -trimpath -tags tunnel -buildmode=c-archive -ldflags="-s -w" -o "../$sdk/libDrugTunnel.a" ./mobile
  lipo "../$sdk/libDrugTunnel.a" -verify_arch arm64
done
