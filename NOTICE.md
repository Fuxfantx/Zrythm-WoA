# Notice

This repository is a build overlay and a build driver for the program maintained at
<https://github.com/zrythm/zrythm>. It is not that program, and it does not contain a copy of
its source tree.

## Licensing layers

Two situations occur in this repository, and they are kept distinguishable on purpose.

**Original to this repository** — the build driver, the documentation, the ISA probe, the
encoding gate, and the repository metadata — carries:

```
SPDX-FileCopyrightText: (C) 2026 the WoA overlay authors
SPDX-License-Identifier: AGPL-3.0-or-later
```

The full text is in [LICENSE](LICENSE) and [LICENSES/AGPL-3.0-or-later.txt](LICENSES/AGPL-3.0-or-later.txt).

**Derived from, or intended for, the upstream program** — everything inside
`overlay/windows-arm64/`, and the third-party patch rules — retains the identifiers already
present in those files:

```
SPDX-License-Identifier: LicenseRef-ZrythmLicense
```

That identifier means the GNU AGPL version 3 or later **plus** the additional terms permitted by
Section 7 of the AGPL, whose substantive content is the upstream trademark clause. Its text is
carried verbatim at [LICENSES/LicenseRef-ZrythmLicense.txt](LICENSES/LicenseRef-ZrythmLicense.txt).
Copying it unchanged is what makes the patch set's terms readable without fetching another
repository; it is not a claim of authorship of those terms.

No file in this repository was relicensed. The headers that arrived from upstream were left
alone, which is why two different identifiers appear in one tree.

## Third-party components

The upstream program vendors and links against a number of third-party libraries under their own
terms (the upstream repository carries a REUSE manifest that enumerates them). This repository
patches some of them — `ext/soxr`, `ext/zita-resampler`, `ext/backward-cpp`, `ext/weakjack` — and
every patch is recorded with the hash of the file before and after it in
[docs/OVERLAY.md](docs/OVERLAY.md), so the exact change against each upstream file is reviewable.
No third-party license terms are altered by these patches, and none of this repository's files
claims to supersede them.

The Steinberg ASIO SDK is **not** redistributed here. The build driver can locate an SDK you
supply, or fetch one after you state that you have read and accepted its licence; the licence
lives with Steinberg, and nothing in this repository grants rights to it.

## Trademarks

"Zrythm" and its logo are trademarks of Alexandros Theodotou. This repository is not affiliated
with or endorsed by that project, and it uses the wordmark only to identify the upstream program
being patched. The policy is at
<https://github.com/zrythm/zrythm/blob/master/TRADEMARKS.md> and this repository's position
towards it is set out in [docs/TRADEMARKS.md](docs/TRADEMARKS.md), including the parts of it
that this repository cannot satisfy from inside itself.

## What was measured, and where

The numbers quoted in the README and in [docs/SUPPORT.md](docs/SUPPORT.md) come from one
machine — a Snapdragon X2 Elite Extreme running Windows 11 ARM64 — during one series of build
and test runs. They describe that machine. No claim is made about other hardware, and no
benchmark comparing this build against an x64 build or against the upstream ARM64EC profile was
performed.
