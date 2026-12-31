# Integrating .qom names

[Qomzone](https://qomzone.com) .qom names are ERC-721 tokens on QOM Chain (chain ID 33303). [QomNameRegistry](https://scan.qomx.io/address/0xDD00d301083Dd1C028Dfe2300633a7d3f1C61A8A) at `0xDD00d301083Dd1C028Dfe2300633a7d3f1C61A8A` is the only .qom registry. There will be no v2.

.qom names are shown on [scan.qomx.io/name-services](https://scan.qomx.io/name-services).

- RPC: `https://rpc.qomx.io`
- ABI: [abi/QomNameRegistry.json](../abi/QomNameRegistry.json)

## Name format

The contract functions take a **label**: 1–30 characters from lowercase ASCII `a-z` and digits `0-9`. For `qomzone.qom`, pass `"qomzone"`. Do not pass the `.qom` suffix to the contract. Hyphens, underscores and uppercase letters are invalid; `resolve` does not normalize input.

A display name is the label followed by `.qom`. The token ID is `uint256(keccak256(bytes(label)))`.

## Functions

| Purpose | Function | Behavior |
| --- | --- | --- |
| Name to address | `resolve(string label) returns (address)` | Returns the current owner of the name, or the zero address if the name is unregistered, burned or invalid. |
| Address to primary name | `reverseResolve(address account) returns (string)` | Returns the account's primary label without `.qom`, or an empty string if there is none. |
| Set primary name | `setPrimaryName(string label)` | Sets the caller's primary name. The caller must own that name, otherwise the call reverts with `NotNameOwner`. |
| Clear primary name | `clearPrimaryName()` | Removes the caller's primary name. |
| Price | `getPrice(string label) returns (uint256)` | Returns the registration price in wei (QOMX has 18 decimals). |
| Availability | `isAvailable(string label) returns (bool)` | Returns `false` for registered, reserved or invalid labels. |

The first name minted to an address that has no primary name automatically becomes its primary name. Transferring the primary name to another address, or burning it, clears that primary name. The new owner must call `setPrimaryName` to use the received name as their primary name.

### Reverse lookup check

Before displaying a reverse-resolved name, resolve it forward and confirm that both addresses match:

```text
label = reverseResolve(account)
valid = label != "" && resolve(label) == account
```

## Registration prices

Since December 31, 2026, new registrations cost:

| Name length (without `.qom`) | Price | Previous price |
| --- | --- | --- |
| 1 character | 400,000 QOMX | 900,000 QOMX |
| 2 characters | 200,000 QOMX | 700,000 QOMX |
| 3 characters | 80,000 QOMX | 370,000 QOMX |
| 4 characters | 20,000 QOMX | 100,000 QOMX |
| 5–30 characters | 4,000 QOMX | 15,000 QOMX |

Prices were updated on the existing registry with `setPrices(uint256 p1, uint256 p2, uint256 p3, uint256 p4, uint256 p5Plus)`, which only the registry owner can call. Values are in wei. Always read `getPrice(label)` before registering, because the owner can change prices again. Existing names are not affected.

## Web API and public pages

For a simple HTTP lookup, use the [resolve API and JavaScript SDK](resolve-api.md). Every registered name has a page at `https://qomzone.com/<name>.qom`, where visitors can send QOMX or Q to the current owner. Every wallet has a public profile at `https://qomzone.com/profile/<0x address>`.

## ethers.js v6

Install with `npm install ethers@6`. The read functions call the RPC and do not require a wallet. Writing requires the user's connected wallet.

```js
import { ethers } from "ethers";

const RPC_URL = "https://rpc.qomx.io";
const REGISTRY = "0xDD00d301083Dd1C028Dfe2300633a7d3f1C61A8A";

const ABI = [
  "function resolve(string label) view returns (address)",
  "function reverseResolve(address account) view returns (string)",
  "function setPrimaryName(string label)",
  "function clearPrimaryName()",
];

const provider = new ethers.JsonRpcProvider(RPC_URL, 33303, { staticNetwork: true });
const registry = new ethers.Contract(REGISTRY, ABI, provider);

// Accepts "qomzone.qom" or "qomzone".
function toLabel(name) {
  if (typeof name !== "string") throw new Error("Invalid .qom name");
  const label = name.endsWith(".qom") ? name.slice(0, -4) : name;
  if (!/^[a-z0-9]{1,30}$/.test(label)) throw new Error("Invalid .qom name");
  return label;
}

export async function lookupName(name) {
  const address = await registry.resolve(toLabel(name));
  return address === ethers.ZeroAddress ? null : address;
}

export async function lookupAddress(address) {
  const label = await registry.reverseResolve(address);
  if (label === "") return null;
  const owner = await registry.resolve(label);
  if (owner.toLowerCase() !== address.toLowerCase()) return null;
  return `${label}.qom`;
}

// walletProvider is an injected EIP-1193 wallet switched to QOM Chain (33303).
export async function setPrimaryName(walletProvider, name) {
  const browser = new ethers.BrowserProvider(walletProvider);
  const network = await browser.getNetwork();
  if (network.chainId !== 33303n) throw new Error("Switch to QOM Chain (33303)");
  const signer = await browser.getSigner();
  const tx = await registry.connect(signer).setPrimaryName(toLabel(name));
  return tx.wait();
}

console.log(await lookupName("qomzone.qom"));
```

## viem

Install with `npm install viem`.

```js
import { createPublicClient, defineChain, http, isAddressEqual, zeroAddress } from "viem";

const qom = defineChain({
  id: 33303,
  name: "QOM Chain",
  nativeCurrency: { name: "QOMX", symbol: "QOMX", decimals: 18 },
  rpcUrls: { default: { http: ["https://rpc.qomx.io"] } },
  blockExplorers: { default: { name: "scan.qomx.io", url: "https://scan.qomx.io" } },
});

const REGISTRY = "0xDD00d301083Dd1C028Dfe2300633a7d3f1C61A8A";

export const abi = [
  {
    type: "function",
    name: "resolve",
    stateMutability: "view",
    inputs: [{ name: "label", type: "string" }],
    outputs: [{ name: "", type: "address" }],
  },
  {
    type: "function",
    name: "reverseResolve",
    stateMutability: "view",
    inputs: [{ name: "account", type: "address" }],
    outputs: [{ name: "", type: "string" }],
  },
  {
    type: "function",
    name: "setPrimaryName",
    stateMutability: "nonpayable",
    inputs: [{ name: "label", type: "string" }],
    outputs: [],
  },
  {
    type: "function",
    name: "clearPrimaryName",
    stateMutability: "nonpayable",
    inputs: [],
    outputs: [],
  },
];

export const publicClient = createPublicClient({ chain: qom, transport: http() });

function toLabel(name) {
  if (typeof name !== "string") throw new Error("Invalid .qom name");
  const label = name.endsWith(".qom") ? name.slice(0, -4) : name;
  if (!/^[a-z0-9]{1,30}$/.test(label)) throw new Error("Invalid .qom name");
  return label;
}

export async function lookupName(name) {
  const address = await publicClient.readContract({
    address: REGISTRY,
    abi,
    functionName: "resolve",
    args: [toLabel(name)],
  });
  return address === zeroAddress ? null : address;
}

export async function lookupAddress(address) {
  const label = await publicClient.readContract({
    address: REGISTRY,
    abi,
    functionName: "reverseResolve",
    args: [address],
  });
  if (label === "") return null;
  const owner = await publicClient.readContract({
    address: REGISTRY,
    abi,
    functionName: "resolve",
    args: [label],
  });
  return isAddressEqual(owner, address) ? `${label}.qom` : null;
}

// walletClient: a viem wallet client connected to the user's wallet.
export async function setPrimaryName(walletClient, name) {
  const [account] = await walletClient.getAddresses();
  if (!account) throw new Error("Connect a wallet");
  const { request } = await publicClient.simulateContract({
    address: REGISTRY,
    abi,
    functionName: "setPrimaryName",
    args: [toLabel(name)],
    account,
  });
  const hash = await walletClient.writeContract({ ...request, chain: qom });
  return publicClient.waitForTransactionReceipt({ hash });
}

console.log(await lookupName("qomzone.qom"));
```

## Events

| Event | Emitted when |
| --- | --- |
| `NameRegistered(uint256 indexed tokenId, address indexed owner, string label, uint256 pricePaid)` | A name is registered |
| `ReservedNameMinted(uint256 indexed tokenId, address indexed to, string label)` | The registry owner mints a reserved name |
| `PrimaryNameSet(address indexed account, uint256 indexed tokenId, string label)` | A primary name is set |
| `PrimaryNameCleared(address indexed account, uint256 indexed previousTokenId)` | A primary name is cleared |

For indexing, also track the ERC-721 `Transfer` event, which covers transfers and burns.
