// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

struct CollectionInitConfig {
    string name;
    string symbol;
    string baseURI;
    string contractURI;
    uint256 maxSupply;
    uint256 mintPrice;
    uint256 maxPerWallet;
    address royaltyReceiver;
    uint96 royaltyBps;
    address creator;
    address treasury;
    address factory;
}
