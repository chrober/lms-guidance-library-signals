# Changelog

## 0.4.0

- Provide local listening and library signals through SPIv3.
- Reuse host-owned candidate identities during guidance preparation.

## 0.3.12

- Retain WARN as the default plugin log level.

## 0.3.11

- Correct release packaging to use the declared native provider 0.3.5 and
  validate that the release tag matches the pinned source commit.

## 0.3.10

- Prepare exact Bliss-credit listening-history indexes asynchronously for
  compatible hosts and expose preparation timings.
- Known packaging issue: this release contains native provider 0.3.4 rather
  than the intended 0.3.5. Install 0.3.11 instead.

## 0.3.9

- Add optional album- and artist-level play-count and last-played guidance,
  with configurable artist identity and grouped settings.
- Bundle native Library Signals provider 0.3.4. Exact Bliss-credit artist
  aggregation remains unavailable for time-limited real-time selection.

## 0.3.8

- Clarify the provider description in English and German.

## 0.3.7

- Add German translations for provider settings and status information.

## 0.3.6

- Bundle native Library Signals provider 0.3.3, including its updated source
  archive and release safeguards; signal behavior is unchanged.

## 0.3.5

- Refresh release packaging with the current native provider 0.3.2 and its source and license material.

## 0.3.4

- Correct the native source commit recorded in the plugin's source tree.

## 0.3.3

- Bundle native provider 0.3.2 and distribute version-specific source and
  third-party license material with the release.

## 0.3.2 - 2026-10-27

- Hide the Alternative Play Count control in hosts when that plugin is not
  enabled, while preserving saved settings for when it becomes available again.
- Remove the provider status section from the settings page; retain warnings
  when the provider or the configured listening-history source is unavailable.
