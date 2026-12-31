# Qomzone Contracts

Smart contracts for [Qomzone](https://qomzone.com), an NFT launchpad, NFT marketplace and .qom name service on QOM Chain.

| Setting | Value |
| --- | --- |
| Network | QOM Chain |
| Chain ID | 33303 |
| Native currency | QOMX (18 decimals) |
| RPC | `https://rpc.qomx.io` |
| Explorer | [scan.qomx.io](https://scan.qomx.io) |

## Mainnet contracts

| Contract | Address | Description |
| --- | --- | --- |
| QomNameRegistry | [`0xDD00d301083Dd1C028Dfe2300633a7d3f1C61A8A`](https://scan.qomx.io/address/0xDD00d301083Dd1C028Dfe2300633a7d3f1C61A8A) | The only .qom name registry |
| QomMarketplace | [`0xd8561406FB8Ce30bfA9eEeF20408Bda3e059CfB1`](https://scan.qomx.io/address/0xd8561406FB8Ce30bfA9eEeF20408Bda3e059CfB1) | Fixed-price listings, auctions and offers |
| QomCollectionFactory | [`0x61edC4cd48dd218BC0A729a2c09469E77214c1E9`](https://scan.qomx.io/address/0x61edC4cd48dd218BC0A729a2c09469E77214c1E9) | Creates NFT collections and registers external ERC-721 collections |
| QomNFTCollectionUpgradeable | [`0x2c9D8380bb8064ACB076857cDe7Ca966cA8bD915`](https://scan.qomx.io/address/0x2c9D8380bb8064ACB076857cDe7Ca966cA8bD915) | Implementation used by upgradeable collections; not a collection itself |
| QOMZONE TREASURY VAULT | [`0x60a23C00c41CB13d8d7816BaBAe0dF4f9A3D65d2`](https://scan.qomx.io/address/0x60a23C00c41CB13d8d7816BaBAe0dF4f9A3D65d2) | Treasury, 2-of-3 multisig |

The same data is available as JSON in [deployments/mainnet.json](deployments/mainnet.json).

QomNameRegistry is the only .qom registry and will remain the only one. There will be no v2 registry. See the [.qom integration guide](docs/qom-names.md). Registered .qom names are shown on [scan.qomx.io/name-services](https://scan.qomx.io/name-services).

Upgradeable collections are ERC-1967 UUPS proxies created by QomCollectionFactory. Use the ABI in `abi/QomNFTCollectionUpgradeable.json` to interact with an individual collection's proxy.

## Treasury

The treasury is a 2-of-3 multisig: any 2 of its 3 signers must approve an action. QomNameRegistry, QomMarketplace and QomCollectionFactory currently have this vault set as their `treasury()`.

Each simple mint collection stores the treasury address that QomCollectionFactory had when the collection was created. Call `treasury()` on an individual collection to see which address receives that collection's mint fees.

## Fees

| Item | Fee |
| --- | --- |
| Marketplace sale | 5% of the sale price, paid to the marketplace treasury |
| Mint (simple mint collections) | 5% of the mint payment, paid to the collection treasury; the remaining 95% goes to the collection's payout address |
| Creator royalty | 0–10%, set per Qomzone collection using ERC-2981; the marketplace caps royalties at 10% of the sale price |
| Fixed-price listing | 10 QOMX at the time of writing; read `listingFee()` for the current value |

The marketplace fee and any creator royalty are deducted from the sale price. The seller receives the remainder.

### .qom registration prices

| Name length (without `.qom`) | Price since December 31, 2026 | Previous price |
| --- | --- | --- |
| 1 character | 400,000 QOMX | 900,000 QOMX |
| 2 characters | 200,000 QOMX | 700,000 QOMX |
| 3 characters | 80,000 QOMX | 370,000 QOMX |
| 4 characters | 20,000 QOMX | 100,000 QOMX |
| 5–30 characters | 4,000 QOMX | 15,000 QOMX |

These are the current on-chain prices for new registrations. Existing names are not affected. The registry owner can change prices with `setPrices`. Call `getPrice(label)` on QomNameRegistry before registering. The initial values in the Solidity source differ because the prices were changed on-chain after deployment.

## Resolve API, SDK and public profiles

| Resource | Link |
| --- | --- |
| Resolve API (read-only, no API key, open CORS) | [`https://qomzone.com/api/resolve`](https://qomzone.com/api/resolve?name=qomhub.qom) |
| JavaScript SDK | [`https://qomzone.com/sdk/qom-resolve.js`](https://qomzone.com/sdk/qom-resolve.js) |
| API and SDK reference | [docs/resolve-api.md](docs/resolve-api.md) and [qomzone.com/guide#developers](https://qomzone.com/guide#developers) |
| Name page, with payments to a name | `https://qomzone.com/<name>.qom`, for example [qomhub.qom](https://qomzone.com/qomhub.qom) |
| Public wallet profile | `https://qomzone.com/profile/<0x address>` |

## Repository contents

- [`contracts/`](contracts/) — Solidity sources, identical to the verified sources on scan.qomx.io. `QomNFTCollection.sol` (immutable collections) and `interfaces/IQomCollectionConfig.sol` are included because QomCollectionFactory depends on them.
- [`abi/`](abi/) — JSON ABI for each of the four Qomzone contracts listed above.
- [`deployments/mainnet.json`](deployments/mainnet.json) — network details and mainnet addresses.
- [docs/resolve-api.md](docs/resolve-api.md) — the public resolve API and JavaScript SDK.
- [CHANGELOG.md](CHANGELOG.md) — changes over time.
- [`docs/qom-names.md`](docs/qom-names.md) — .qom integration guide with ethers.js v6 and viem examples.

## Compiler and dependencies

The verified contracts were compiled with Solidity `v0.8.26+commit.8a97fa7a`:

| Setting | Value |
| --- | --- |
| EVM version | `cancun` |
| Optimizer | enabled, 200 runs |
| `viaIR` | `true` |

OpenZeppelin dependencies, matching the versions published with the verified sources:

- `@openzeppelin/contracts` 5.6.1
- `@openzeppelin/contracts-upgradeable` 5.6.1

To install them:

```sh
npm install --save-exact @openzeppelin/contracts@5.6.1 @openzeppelin/contracts-upgradeable@5.6.1
```

## License

[MIT](LICENSE), copyright Qomzone. OpenZeppelin contracts are distributed by OpenZeppelin under their own MIT license.
