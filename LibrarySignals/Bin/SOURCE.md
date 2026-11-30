# Native binaries

Release packaging places one `bliss-guidance-library-signals` binary per
supported Lyrion platform in this directory. They are built from
[`bliss-guidance-library-signals`](https://github.com/chrober/bliss-guidance-library-signals)
and are intentionally not committed to this plugin repository.

- Native release: `v0.3.5`
- Native commit: `5ee8e21d363f16c6b4ec9ac4b9b97c6667b9305f`

The provider checks the binary's `version --json` metadata before it exposes a
usable native SPI configuration to a host.
