# .qom resolve API and JavaScript SDK

The Qomzone resolve API is a read-only JSON interface for looking up .qom names on QOM Chain (chain ID 33303). No wallet or API key is required. See also the [developer guide](https://qomzone.com/guide#developers).

> **Sending funds:** API responses may be cached for about 20 seconds. Payment apps must verify the current owner directly on-chain by calling `resolve(label)` on QomNameRegistry (`0xDD00d301083Dd1C028Dfe2300633a7d3f1C61A8A`) immediately before sending. See [Integrating .qom names](qom-names.md).

## Endpoint

```text
GET https://qomzone.com/api/resolve
```

Provide exactly one of the following query parameters:

| Parameter | Description |
| --- | --- |
| `name` | A full name such as `qomhub.qom`, or a bare label such as `qomhub`. The API trims surrounding whitespace, converts ASCII letters to lowercase and removes a trailing `.qom`. The label must be 1–30 characters from `a-z` and `0-9`. Non-ASCII characters are rejected. |
| `address` | A wallet address: `0x` followed by 40 hexadecimal characters. |
| `addresses` | A comma-separated list of up to 50 wallet addresses. |

### Name to address

```sh
curl "https://qomzone.com/api/resolve?name=qomhub.qom"
```

```json
{
  "name": "qomhub.qom",
  "address": "0x63Cf1DC7FC4CD9b26d2994208201c7Cf0404ee5F",
  "primary": false,
  "quantumProtected": true
}
```

- `name`: the normalized full name.
- `address`: the current owner.
- `primary`: `true` if this name is the owner's primary name, which is the name returned by reverse lookups.
- `quantumProtected`: `true` if the current owner's wallet has a registered ML-DSA-87 key in the QOM Chain Quantum Vault precompile (`0x0402`), `false` if it does not, or `null` if the status could not be read. This badge does not prove anyone's identity.

### Address to primary name

```sh
curl "https://qomzone.com/api/resolve?address=0x63Cf1DC7FC4CD9b26d2994208201c7Cf0404ee5F"
```

```json
{ "address": "0x63Cf1DC7FC4CD9b26d2994208201c7Cf0404ee5F", "name": null }
```

`name` is the wallet's primary name, including `.qom`, or `null` if the wallet has no primary name. The API checks that the returned name resolves forward to the same address. A wallet can own .qom names without having one set as primary.

### Batch reverse lookup

```sh
curl "https://qomzone.com/api/resolve?addresses=0x63Cf1DC7FC4CD9b26d2994208201c7Cf0404ee5F,0xDD00d301083Dd1C028Dfe2300633a7d3f1C61A8A"
```

```json
{
  "results": [
    { "address": "0x63Cf1DC7FC4CD9b26d2994208201c7Cf0404ee5F", "name": null },
    { "address": "0xDD00d301083Dd1C028Dfe2300633a7d3f1C61A8A", "name": null }
  ]
}
```

Each result has the same shape as a single address lookup and appears in the same order as the request.

## Methods, CORS, caching and limits

- `GET` returns JSON. `HEAD` returns the same status and headers without a body. `OPTIONS` handles CORS preflight requests and returns 204.
- CORS allows any origin: `Access-Control-Allow-Origin: *`. Credentialed cross-origin requests are not supported. The `Retry-After` response header is exposed.
- Successful responses are generally cached for 20 seconds (`Cache-Control: public, max-age=20`).
- The rate limit is 120 requests per minute per IP, applied on a best-effort basis.

| Status | Meaning |
| --- | --- |
| 200 | Success. A reverse lookup without a primary name also returns 200 with `"name": null`. |
| 400 | Invalid input, a missing or unknown parameter, more than one parameter, or more than 50 addresses. |
| 404 | The requested name is not registered. |
| 405 | Method not supported. |
| 429 | Rate limit exceeded. Wait for the number of seconds in `Retry-After`. |
| 503 | QOM Chain could not be read. Try again later. |

Errors are JSON objects with an `error` field, for example:

```json
{ "error": "example123.qom is not registered.", "name": "example123.qom" }
```

## JavaScript SDK

[https://qomzone.com/sdk/qom-resolve.js](https://qomzone.com/sdk/qom-resolve.js) is a dependency-free ES module. It works in modern browsers and in Node.js versions with global `fetch`. You can import it directly from Qomzone in a browser or download a copy and host it yourself.

```html
<script type="module">
  import { resolveName, reverseResolve } from "https://qomzone.com/sdk/qom-resolve.js";

  const hub = await resolveName("qomhub.qom");
  // { name, address, primary, quantumProtected }, or null if not registered

  if (hub) {
    const reverse = await reverseResolve(hub.address);
    // { address, name }; name is null if there is no primary name
    document.querySelector("#result").textContent = reverse.name ?? hub.name;
  }
<\/script>
```

| Function | Returns |
| --- | --- |
| `resolveName(name, options)` | A promise for `{ name, address, primary, quantumProtected }`, or `null` if the name is not registered. |
| `reverseResolve(address, options)` | A promise for `{ address, name }`. |

Both functions accept an optional `options` object:

- `signal`: an `AbortSignal` to cancel the request.
- `baseUrl`: an alternative base URL for the API. Defaults to `https://qomzone.com`.

Other failures throw an `Error`. For HTTP error responses, the error has a `status` property.

```js
// Save this file as example.mjs next to qom-resolve.mjs. Download the SDK first:
// curl -o qom-resolve.mjs https://qomzone.com/sdk/qom-resolve.js
import { resolveName } from "./qom-resolve.mjs";

const controller = new AbortController();
const timeout = setTimeout(() => controller.abort(), 5000);

try {
  const result = await resolveName("qomhub", { signal: controller.signal });
  console.log(result ? result.address : "Not registered");
} catch (error) {
  if (error.status === 429) console.error("Too many requests; try again shortly.");
  else throw error;
} finally {
  clearTimeout(timeout);
}
```

The SDK has no batch helper. For several addresses at once, call the `addresses` endpoint with `fetch`:

```js
export async function reverseResolveMany(addresses) {
  const all = [];
  for (let i = 0; i < addresses.length; i += 50) {
    const chunk = addresses.slice(i, i + 50);
    const url = new URL("https://qomzone.com/api/resolve");
    url.searchParams.set("addresses", chunk.join(","));
    const response = await fetch(url);
    if (!response.ok) throw new Error("Lookup failed: " + response.status);
    const { results } = await response.json();
    all.push(...results);
  }
  return all;
}
```

## Public pages

- Name page: `https://qomzone.com/<name>.qom`, for example [https://qomzone.com/qomhub.qom](https://qomzone.com/qomhub.qom).
- Wallet profile: `https://qomzone.com/profile/<0x address>`. The profile shows the wallet's primary .qom name, all of its .qom names and its Qomzone NFTs.
