// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {Ownable2Step} from "@openzeppelin/contracts/access/Ownable2Step.sol";
import {Pausable} from "@openzeppelin/contracts/utils/Pausable.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import {ERC1967Proxy} from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Proxy.sol";
import {IERC721} from "@openzeppelin/contracts/token/ERC721/IERC721.sol";
import {ERC165Checker} from "@openzeppelin/contracts/utils/introspection/ERC165Checker.sol";

import {CollectionInitConfig} from "./interfaces/IQomCollectionConfig.sol";
import {QomNFTCollection} from "./QomNFTCollection.sol";
import {QomNFTCollectionUpgradeable} from "./QomNFTCollectionUpgradeable.sol";

/**
 * @title QomCollectionFactory
 * @notice Factory for Qomzone Simple Mint collections (immutable or optional UUPS proxy, max 2,500 NFTs)
 *         and Custom Contract Registry for external ERC-721 collections (max 10,000 NFTs).
 * @dev Custom collection registration requires ERC-173 owner() proof (or factory owner override).
 *      External staticcalls are strictly bounded in gas and returndata size to prevent returnbombs/griefing.
 *      isActiveCollection() enforces the 10,000 supply cap live for custom collections.
 */
contract QomCollectionFactory is Ownable2Step, Pausable, ReentrancyGuard {
    uint256 public constant MAX_SIMPLE_MINT_SUPPLY = 2_500;
    uint256 public constant MAX_CUSTOM_SUPPLY = 10_000;
    uint96 public constant MAX_ROYALTY_BPS = 1_000; // 10%
    uint256 private constant EXTERNAL_STATICCALL_GAS = 30_000;

    bytes4 private constant SELECTOR_OWNER = bytes4(keccak256("owner()"));
    bytes4 private constant SELECTOR_MAX_SUPPLY = bytes4(keccak256("maxSupply()"));
    bytes4 private constant SELECTOR_MAX_SUPPLY_UPPER = bytes4(keccak256("MAX_SUPPLY()"));
    bytes4 private constant SELECTOR_TOTAL_SUPPLY = bytes4(keccak256("totalSupply()"));

    struct CollectionParams {
        string name;
        string symbol;
        string baseURI;
        string contractURI;
        uint256 maxSupply;
        uint256 mintPrice;
        uint256 maxPerWallet;
        address royaltyReceiver;
        uint96 royaltyBps;
        bool isUpgradeable; // false = Immutable (default), true = ERC-1967 UUPS Proxy
    }

    struct CollectionInfo {
        address collection;
        address creator;
        uint256 maxSupply;
        uint64 createdAt;
        bool isUpgradeable;
        bool isCustom;
        bool active;
    }

    address public treasury;
    address public upgradeableImplementation;

    mapping(address collection => CollectionInfo info) private _collections;
    address[] private _allCollections;
    mapping(address creator => address[] collections) private _creatorCollections;

    event CollectionCreated(
        address indexed collection,
        address indexed creator,
        string name,
        string symbol,
        uint256 maxSupply,
        uint256 mintPrice,
        uint96 royaltyBps,
        bool isUpgradeable
    );
    event CustomCollectionRegistered(
        address indexed collection,
        address indexed registrant,
        uint256 maxSupply
    );
    event CollectionActiveUpdated(address indexed collection, bool active);
    event TreasuryUpdated(address indexed oldTreasury, address indexed newTreasury);
    event UpgradeableImplementationUpdated(
        address indexed oldImplementation,
        address indexed newImplementation
    );

    error ZeroAddress();
    error NotAContract(address target);
    error EmptyString();
    error InvalidMaxSupply(uint256 supplied, uint256 maxAllowed);
    error RoyaltyTooHigh(uint96 bps);
    error AlreadyRegistered(address collection);
    error NotRegistered(address collection);
    error NotERC721(address collection);
    error NotCollectionOwner(address collection, address caller);
    error ExternalSupplyExceedsLimit(uint256 onChainSupply, uint256 maxAllowed);
    error MissingOrInvalidTotalSupply(address collection);
    error OwnershipRenunciationDisabled();

    constructor(
        address treasury_,
        address upgradeableImplementation_,
        address initialOwner_
    ) Ownable(initialOwner_) {
        if (treasury_ == address(0) || upgradeableImplementation_ == address(0)) {
            revert ZeroAddress();
        }
        if (upgradeableImplementation_.code.length == 0) {
            revert NotAContract(upgradeableImplementation_);
        }
        treasury = treasury_;
        upgradeableImplementation = upgradeableImplementation_;
    }

    function createCollection(
        CollectionParams calldata params
    ) external whenNotPaused nonReentrant returns (address collection) {
        if (bytes(params.name).length == 0 || bytes(params.symbol).length == 0) {
            revert EmptyString();
        }
        if (params.maxSupply == 0 || params.maxSupply > MAX_SIMPLE_MINT_SUPPLY) {
            revert InvalidMaxSupply(params.maxSupply, MAX_SIMPLE_MINT_SUPPLY);
        }
        if (params.royaltyBps > MAX_ROYALTY_BPS) {
            revert RoyaltyTooHigh(params.royaltyBps);
        }
        if (params.royaltyBps > 0 && params.royaltyReceiver == address(0)) {
            revert ZeroAddress();
        }

        CollectionInitConfig memory cfg = CollectionInitConfig({
            name: params.name,
            symbol: params.symbol,
            baseURI: params.baseURI,
            contractURI: params.contractURI,
            maxSupply: params.maxSupply,
            mintPrice: params.mintPrice,
            maxPerWallet: params.maxPerWallet,
            royaltyReceiver: params.royaltyReceiver,
            royaltyBps: params.royaltyBps,
            creator: msg.sender,
            treasury: treasury,
            factory: address(this)
        });

        if (params.isUpgradeable) {
            bytes memory initData = abi.encodeCall(QomNFTCollectionUpgradeable.initialize, (cfg));
            collection = address(new ERC1967Proxy(upgradeableImplementation, initData));
        } else {
            collection = address(new QomNFTCollection(cfg));
        }

        _collections[collection] = CollectionInfo({
            collection: collection,
            creator: msg.sender,
            maxSupply: params.maxSupply,
            createdAt: uint64(block.timestamp),
            isUpgradeable: params.isUpgradeable,
            isCustom: false,
            active: true
        });
        _allCollections.push(collection);
        _creatorCollections[msg.sender].push(collection);

        emit CollectionCreated(
            collection,
            msg.sender,
            params.name,
            params.symbol,
            params.maxSupply,
            params.mintPrice,
            params.royaltyBps,
            params.isUpgradeable
        );
    }

    /**
     * @notice Register an external ERC-721 contract on Qomzone (hard cap 10,000 NFTs).
     * @dev Caller must be the external contract's on-chain owner() (ERC-173) OR the factory owner.
     */
    function registerCustomCollection(
        address collection,
        uint256 declaredMaxSupply
    ) external whenNotPaused nonReentrant {
        if (collection == address(0)) revert ZeroAddress();
        if (collection.code.length == 0) revert NotAContract(collection);
        if (_collections[collection].collection != address(0)) {
            revert AlreadyRegistered(collection);
        }
        if (declaredMaxSupply == 0 || declaredMaxSupply > MAX_CUSTOM_SUPPLY) {
            revert InvalidMaxSupply(declaredMaxSupply, MAX_CUSTOM_SUPPLY);
        }

        if (!ERC165Checker.supportsInterface(collection, type(IERC721).interfaceId)) {
            revert NotERC721(collection);
        }

        // Proof of ownership: caller must be collection.owner() or factory owner
        if (msg.sender != owner()) {
            (bool okOwner, address extOwner) = _safeStaticCallAddress(collection, SELECTOR_OWNER);
            if (!okOwner || extOwner != msg.sender) {
                revert NotCollectionOwner(collection, msg.sender);
            }
        }

        // Bounded-gas, bounded-returndata on-chain supply cap checks
        (bool okMax, uint256 onChainMax) = _safeStaticCallUint256(collection, SELECTOR_MAX_SUPPLY);
        if (okMax) {
            if (onChainMax == 0 || onChainMax > MAX_CUSTOM_SUPPLY) {
                revert ExternalSupplyExceedsLimit(onChainMax, MAX_CUSTOM_SUPPLY);
            }
        } else {
            (bool okMaxUpper, uint256 onChainMaxUpper) = _safeStaticCallUint256(
                collection,
                SELECTOR_MAX_SUPPLY_UPPER
            );
            if (okMaxUpper) {
                if (onChainMaxUpper == 0 || onChainMaxUpper > MAX_CUSTOM_SUPPLY) {
                    revert ExternalSupplyExceedsLimit(onChainMaxUpper, MAX_CUSTOM_SUPPLY);
                }
            }
        }

        // Fail-closed: custom collection MUST expose a valid totalSupply() within bounds
        (bool okTotal, uint256 currentTotal) = _safeStaticCallUint256(
            collection,
            SELECTOR_TOTAL_SUPPLY
        );
        if (!okTotal) {
            revert MissingOrInvalidTotalSupply(collection);
        }
        if (currentTotal > MAX_CUSTOM_SUPPLY || currentTotal > declaredMaxSupply) {
            revert ExternalSupplyExceedsLimit(currentTotal, declaredMaxSupply);
        }

        _collections[collection] = CollectionInfo({
            collection: collection,
            creator: msg.sender,
            maxSupply: declaredMaxSupply,
            createdAt: uint64(block.timestamp),
            isUpgradeable: false,
            isCustom: true,
            active: true
        });
        _allCollections.push(collection);
        _creatorCollections[msg.sender].push(collection);

        emit CustomCollectionRegistered(collection, msg.sender, declaredMaxSupply);
    }

    // -------------------------------------------------------------------------
    // View Functions
    // -------------------------------------------------------------------------

    function getCollectionInfo(address collection) external view returns (CollectionInfo memory) {
        return _collections[collection];
    }

    function isRegisteredCollection(address collection) external view returns (bool) {
        return _collections[collection].collection != address(0);
    }

    /**
     * @notice Live eligibility check used by QomMarketplace.
     * @dev Enforces both the stored active flag AND the live <= 10,000 supply cap for custom collections.
     */
    function isActiveCollection(address collection) external view returns (bool) {
        CollectionInfo storage info = _collections[collection];
        if (!info.active) return false;

        if (info.isCustom) {
            // Fail-closed live totalSupply() check against both hard cap and declared maxSupply
            (bool okTotal, uint256 currentTotal) = _safeStaticCallUint256(
                collection,
                SELECTOR_TOTAL_SUPPLY
            );
            if (!okTotal || currentTotal > MAX_CUSTOM_SUPPLY || currentTotal > info.maxSupply) {
                return false;
            }

            (bool okMax, uint256 onChainMax) = _safeStaticCallUint256(
                collection,
                SELECTOR_MAX_SUPPLY
            );
            if (okMax) {
                if (onChainMax == 0 || onChainMax > MAX_CUSTOM_SUPPLY) {
                    return false;
                }
            } else {
                (bool okMaxUpper, uint256 onChainMaxUpper) = _safeStaticCallUint256(
                    collection,
                    SELECTOR_MAX_SUPPLY_UPPER
                );
                if (okMaxUpper && (onChainMaxUpper == 0 || onChainMaxUpper > MAX_CUSTOM_SUPPLY)) {
                    return false;
                }
            }
        }

        return true;
    }

    function isCollectionUpgradeable(address collection) external view returns (bool) {
        return _collections[collection].isUpgradeable;
    }

    function totalCollections() external view returns (uint256) {
        return _allCollections.length;
    }

    function getCollections(
        uint256 offset,
        uint256 limit
    ) external view returns (address[] memory result) {
        uint256 total = _allCollections.length;
        if (offset >= total || limit == 0) {
            return new address[](0);
        }
        uint256 end = offset + limit;
        if (end > total) end = total;
        uint256 len = end - offset;
        result = new address[](len);
        for (uint256 i = 0; i < len; ) {
            result[i] = _allCollections[offset + i];
            unchecked {
                ++i;
            }
        }
    }

    function getCreatorCollections(address creator) external view returns (address[] memory) {
        return _creatorCollections[creator];
    }

    // -------------------------------------------------------------------------
    // Admin Functions (Owner Only)
    // -------------------------------------------------------------------------

    function setCollectionActive(address collection, bool active) external onlyOwner {
        if (_collections[collection].collection == address(0)) {
            revert NotRegistered(collection);
        }
        _collections[collection].active = active;
        emit CollectionActiveUpdated(collection, active);
    }

    function setTreasury(address newTreasury) external onlyOwner {
        if (newTreasury == address(0)) revert ZeroAddress();
        address old = treasury;
        treasury = newTreasury;
        emit TreasuryUpdated(old, newTreasury);
    }

    function setUpgradeableImplementation(address newImplementation) external onlyOwner {
        if (newImplementation == address(0)) revert ZeroAddress();
        if (newImplementation.code.length == 0) revert NotAContract(newImplementation);
        address old = upgradeableImplementation;
        upgradeableImplementation = newImplementation;
        emit UpgradeableImplementationUpdated(old, newImplementation);
    }

    function pause() external onlyOwner {
        _pause();
    }

    function unpause() external onlyOwner {
        _unpause();
    }

    function renounceOwnership() public view override onlyOwner {
        revert OwnershipRenunciationDisabled();
    }

    // -------------------------------------------------------------------------
    // Bounded External Staticcall Helpers (Gas + Returndata Cap)
    // -------------------------------------------------------------------------

    function _safeStaticCallUint256(
        address target,
        bytes4 selector
    ) internal view returns (bool ok, uint256 value) {
        assembly {
            let ptr := mload(0x40)
            mstore(ptr, selector)
            let success := staticcall(EXTERNAL_STATICCALL_GAS, target, ptr, 4, ptr, 32)
            if and(success, iszero(lt(returndatasize(), 32))) {
                ok := 1
                value := mload(ptr)
            }
        }
    }

    function _safeStaticCallAddress(
        address target,
        bytes4 selector
    ) internal view returns (bool ok, address value) {
        assembly {
            let ptr := mload(0x40)
            mstore(ptr, selector)
            let success := staticcall(EXTERNAL_STATICCALL_GAS, target, ptr, 4, ptr, 32)
            if and(success, iszero(lt(returndatasize(), 32))) {
                let raw := mload(ptr)
                if iszero(shr(160, raw)) {
                    ok := 1
                    value := raw
                }
            }
        }
    }
}
