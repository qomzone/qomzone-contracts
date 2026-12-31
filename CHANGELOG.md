# Changelog

All notable changes to Qomzone contracts, integrations and this repository are documented here.

## 2026-12-31

### Changed

- Lowered .qom registration prices on the existing QomNameRegistry with `setPrices`: 400,000 QOMX for 1 character, 200,000 for 2 characters, 80,000 for 3 characters, 20,000 for 4 characters and 4,000 for 5–30 characters (previously 900,000, 700,000, 370,000, 100,000 and 15,000 QOMX). Core and partner names were reserved before the price change. Existing names are unaffected.
- The .qom Names collection on Qomzone displays a maximum supply of 9,999,999.
- Polished the Qomzone interface and removed unnecessary name-warning notices.

### Added

- Global search on the Qomzone home page and through the header search icon, covering collections, NFTs, .qom names and wallets (by address or .qom name).
- Public wallet profiles at `https://qomzone.com/profile/<0x address>`, showing the primary .qom name, an "Owned .qom names" bar and all owned Qomzone NFTs.
- Public name pages at `https://qomzone.com/<name>.qom`, with sending QOMX or Q to the name, a Quantum Protected badge and a link to the owner's profile.
- A Creator column in the Qomzone rankings that shows creators' .qom names.
- Public read-only [resolve API](docs/resolve-api.md) and JavaScript SDK, with developer documentation at [qomzone.com/guide#developers](https://qomzone.com/guide#developers).

### Unchanged

- No contracts were redeployed. QomNameRegistry remains the only .qom registry.
