# Third-party notices

## AndroidX Graphics Path 1.1.0 (Google Play build)

Apache License 2.0, Copyright The Android Open Source Project.
Official Java classes/metadata/license are retained. The unchanged native sources at
AndroidX commit `794e3806700833665f48f56f7dd3581642a6057f` are rebuilt with NDK r28 and
16-KB LOAD/RELRO alignment by `scripts/build-play-graphics.sh`.
Source: https://github.com/androidx/androidx/tree/794e3806700833665f48f56f7dd3581642a6057f/graphics/graphics-path/src/main/cpp
The official dependency license remains in the AAR.

Unused AmneziaWG root/kernel helpers (`libwg.so`, `libwg-quick.so`) are excluded from
this Play APK/AAB. The application's userspace `libwg-go.so` backend is retained.

## libXray 26.9.9

iDrug Connections builds a modified Android artifact from
[XTLS/libXray](https://github.com/XTLS/libXray/tree/v26.9.9).

- Copyright: the libXray contributors
- License: MIT
- Wrapper commit: `50b95979f5db551bd273165cf469e5daaf791341`
- Modifications and reproducible build: `scripts/xray-patches/`, `scripts/build-patched-xray.sh`

Permission is hereby granted, free of charge, to any person obtaining a copy of
this software and associated documentation files (the “Software”), to deal in
the Software without restriction, including without limitation the rights to
use, copy, modify, merge, publish, distribute, sublicense, and/or sell copies of
the Software, and to permit persons to whom the Software is furnished to do so,
subject to the following conditions:

The above copyright notice and this permission notice shall be included in all
copies or substantial portions of the Software.

THE SOFTWARE IS PROVIDED “AS IS”, WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY, FITNESS
FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE AUTHORS OR
COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER LIABILITY, WHETHER
IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM, OUT OF OR IN
CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE SOFTWARE.

## Xray-core 26.10.21

The libXray artifact includes a modified
[XTLS/Xray-core](https://github.com/XTLS/Xray-core/tree/v26.10.21) source release.

- Copyright: the Xray-core contributors
- License: Mozilla Public License 2.0
- License text: https://www.mozilla.org/MPL/2.0/
- Base source commit: `1b1647cd9ddf` (pinned Go module in `scripts/build-patched-xray.sh`)
- Corresponding modifications: `scripts/xray-patches/`, including DNS, transport and lifecycle fixes.
- Corresponding source for this release: `native-sources-2.0.94-133.tar.gz`,
  supplied with the release handoff; available on request at idrugllc@gmail.com.
- Historical modified native sources for Android releases 94 and 95 (not this release):
  https://idrug.pw/downloads/source/native-sources-2.0.75-94.tar.gz
- Source archive SHA-256 is supplied in the release checksum manifest.
## HEV SOCKS5 Tunnel

This product includes HEV SOCKS5 Tunnel
(https://github.com/heiher/hev-socks5-tunnel), licensed under the MIT License.
Its license text is distributed at
`ui/src/main/jni/hev-socks5-tunnel/LICENSE`.

The vendored lwIP uses its BSD license, retained in
`ui/src/main/jni/hev-socks5-tunnel/third-part/lwip/LICENSE`.
IPv6 extension/reassembly handling incorporates heiher/lwip commit
`2a9d7f538f1089767ee869e348407223cc43e973` (PR #6).
Local HEV changes include packet-buffer lifetime, UDP reassembly, bounded
handshakes, UDP association recovery, reliable shutdown and Android service ownership. Corresponding
sources are included in the same release source archive.

## AmneziaWG Android 3.1.20260814

iDrug Connections embeds the official Java/configuration classes and native tunnel components from
[amnezia-vpn/amneziawg-android](https://github.com/amnezia-vpn/amneziawg-android/tree/v3.1.20260814),
including a locally rebuilt arm64 Go backend based on
[amnezia-vpn/amneziawg-go v3.1.20260814](https://github.com/amnezia-vpn/amneziawg-go/tree/v3.1.20260814).

- Android/JNI integration code: Apache License 2.0
- amneziawg-go: MIT License
- Official native backend SHA-256: `8bd1d044fcf1828924981bb8b1d66571b884c16d2d779de603d5b359d6ed4416`
- Official AAR SHA-256: `efd854265ecac295eefa7a01bdfa13f63a49f20caaa6ad61184211ad63551cb7`
- Local modifications: event-driven protected socket rebinding and Android
  BOOTTIME timers; `scripts/awg-patches/`, `scripts/go-runtime/`, and
  `scripts/build-awg-boottime.sh`. The checksums above identify the unmodified
  inputs, not the rebuilt packaged library.
- Modified native sources and retained upstream licenses are included in
  `native-sources-2.0.94-133.tar.gz` with the release handoff.
