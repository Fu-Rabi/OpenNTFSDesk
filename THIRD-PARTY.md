# Distribution licenses

The MIT license covers the original Open NTFS Desk application, C adapter, tests, artwork, documentation and build scripts. [MIT license](LICENSE)

The app executable statically links libntfs-3g. GPL-2.0-or-later governs distribution of the combined executable and the bundled NTFS utilities. The bundled upstream source archive retains its own copyright notices and license terms, including the LGPL terms for fuse-lite. [GPL text](Engine/LICENSE-GPL-2.0.txt) · [LGPL text](Engine/LICENSE-LGPL-2.0.txt)

Each GitHub release provides the complete corresponding source alongside the app, including the build scripts and the bundled NTFS-3G source used for that build. [Open NTFS Desk releases](https://github.com/Fu-Rabi/OpenNTFSDesk/releases)

The `desk1` source archive is based on NTFS-3G 2026.11.30. On 6 December 2026, Open NTFS Desk removed one historical Intel i860 system alias from each of the GNU build helpers `config.guess` and `config.sub`. Each file carries a dated modification notice, its original credits, and its GPL and Autoconf exception text. The NTFS library and utility sources match the upstream release. [Archive checksums](Engine/README.md#build) · [Upstream NTFS-3G release](https://github.com/tuxera/ntfs-3g/releases/tag/2026.11.30)
