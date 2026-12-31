# Native binaries

Release packaging places one `bliss-guidance-library-signals` binary per
supported Lyrion platform in this directory. They are built from
[`bliss-guidance-library-signals`](https://github.com/chrober/bliss-guidance-library-signals)
and are intentionally not committed to this plugin repository.

- Native release: `v0.4.0`
- Native commit: `8fece58c60ef41ab9a5bec062f13638d6a5add10`

The provider checks the binary's `version --json` metadata before it exposes a
usable native SPI configuration to a host.
