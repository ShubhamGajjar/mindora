# mediaremote-adapter, vendored

- Upstream: https://github.com/ungive/mediaremote-adapter, tag v0.9.1 (2026-11-27).
- Archive: `https://codeload.github.com/ungive/mediaremote-adapter/tar.gz/refs/tags/v0.9.1`, SHA-256 `f8f5e10fe179740d33fe5f70742e8fd042a2879241877e750be6c74c13a0e385`.
- License: BSD 3-Clause (LICENSE, kept with the bundled framework and script).
- Kept: `bin/`, `include/`, `src/adapter`, `src/private`, `src/utility`, unchanged. Left out: the test client (`src/test`, except `NowPlayingTest.h`, which the adapter imports), the CMake and editor files.
- Built by `scripts/build-mediaremote-adapter.sh` (no CMake) and bundled in `Mindora.app/Contents/Resources/MediaRemoteAdapter/`. Mindora never calls `test`, the only command that starts another program.
