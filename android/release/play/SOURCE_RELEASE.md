# Native source publication

The RC handoff includes a native source archive for the code built into this candidate.
It is published at [the stable source URL](https://idrug.pw/downloads/source/native-sources-2.0.75-94.tar.gz)
and linked in the notices packaged in RC 2.0.76 (95). The historical archive filename
is retained intentionally: all six packaged native libraries are byte-identical between
RC 94 and RC 95. A fresh public download matched this SHA-256:

```text
e46bf5343130acfb0d65acb27db852b00b753cb5a798fb1af5b57c3041c36d27
```

Do not claim MPL source obligations are satisfied solely by a link to unmodified upstream Xray.

Included inputs:

- Modified Xray-core source and libXray wrapper from `ui/build/patched-xray/`.
- iDrug patches, tests and reproducible pinned build script in `scripts/xray-patches/`
  and `scripts/build-patched-xray.sh`.
- AndroidX Graphics native sources at the documented immutable commit, rebuilt only
  for linker alignment/hardening, and `scripts/build-play-graphics.sh`.
- The JNI/HEV/libyaml source in `ui/src/main/jni/` and its licenses/build files.

The generated wrapper `go.mod` points to the build machine's absolute Xray-core
directory. If building that extracted source directly, run from the wrapper folder:

```sh
go mod edit -replace github.com/xtls/xray-core=../xray-core
```

Alternatively, rebuild from the independent project's scripts, which restore the pinned
upstream sources and apply the included modifications. Do not publish signing keys,
Google service-account credentials, app account tokens or production VPN profiles.

The unmodified AmneziaWG AAR/backend and other dependency versions are documented in
THIRD_PARTY_NOTICES.md and the generated Gradle dependency report. Retain their licenses
and corresponding upstream source references. The Play package omits unused root helpers.
