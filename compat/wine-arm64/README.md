<!-- SPDX-License-Identifier: GPL-3.0-only -->
<!-- MacGacha — https://github.com/deruta74/MacGacha — see LICENSE and NOTICE. -->

# Native ARM64 Wine research

Wine 11.23 lists macOS 27 as its ARM64 minimum. The per-version research lock records the upstream Wine source and detached OpenPGP signature. Verify the signature against the compressed archive. Wine's source license and notices are included in the upstream archive.

The native loader is built as `wine.app`. Its `loader/wine_arm64_entitlements.plist` requests `com.apple.developer.cross-architecture-support`. In the Darwin ARM64 branch of `configure.ac`, Wine warns that the loader will crash on an unmodified system if the provisioning profile is absent or signing is ad hoc. A build for smoke testing therefore needs a matching signing identity and provisioning profile. Keep both outside the source tree.

Translation and graphics inputs are still under evaluation. No runtime archive or installable catalog entry has been qualified.
