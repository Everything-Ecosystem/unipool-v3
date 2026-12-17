# Vendored Morpho Vault V2 (test-only)

Upstream: https://github.com/morpho-org/vault-v2
Tag: `2026-08-13` — commit `2b139002feaf4631f1c63d880380ca2278df7aec`
License: GPL-2.0-or-later (see `LICENSE`), Copyright (c) 2025 Morpho Association.

Only `VaultV2.sol`, `VaultV2Factory.sol` and the interfaces and libraries they import are vendored, unmodified
except for `forge fmt` and the exact pragma of `VaultV2.sol` and `VaultV2Factory.sol` (upstream `0.8.28`), which
follows the suite's `solc_version` so the suite builds with one compiler. They exist so the
`UniPoolMorphoSupplyAdapter` integration tests run against the real vault and factory bytecode without a network
fork. Nothing under this directory is part of the deployable surface.
