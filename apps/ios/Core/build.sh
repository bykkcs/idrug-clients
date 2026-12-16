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
for name in activity-timer-lifetime xhttp-drain xhttp-reader-lifetime; do
  patch -p1 < "$patches/$name.patch"
done
sed -i '' 's/^func NewTun(/func newDarwinTun(/' proxy/tun/tun_darwin.go
cp "$root/Core/packet.go" proxy/tun/packet_ios.go
mkdir -p mobile
cp "$root/Core/bridge.go" mobile/main.go
cp "$root/Core/awg.go" mobile/awg.go
go get github.com/amnezia-vpn/amneziawg-go/v3/device@v3.1.20260814
export GOOS=ios GOARCH=arm64 CGO_ENABLED=1
for sdk in iphoneos iphonesimulator; do
  if [[ ${IOS_DEVICE_ONLY:-0} == 1 && $sdk == iphonesimulator ]]; then continue; fi
  target=arm64-apple-ios17.0
  if [[ $sdk == iphonesimulator ]]; then target=$target-simulator; fi
  export CC="$(xcrun --sdk "$sdk" -f clang)"
  export CGO_CFLAGS="-isysroot $(xcrun --sdk "$sdk" --show-sdk-path) -target $target"
  export CGO_LDFLAGS="$CGO_CFLAGS"
  mkdir -p "../$sdk"
  go build -trimpath -buildmode=c-archive -ldflags="-s -w" -o "../$sdk/libDrug.a" ./mobile
  lipo "../$sdk/libDrug.a" -verify_arch arm64
done
