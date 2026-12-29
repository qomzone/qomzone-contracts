// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Initializable} from "@openzeppelin/contracts-upgradeable/proxy/utils/Initializable.sol";
import {UUPSUpgradeable} from "@openzeppelin/contracts-upgradeable/proxy/utils/UUPSUpgradeable.sol";
import {ERC721Upgradeable} from "@openzeppelin/contracts-upgradeable/token/ERC721/ERC721Upgradeable.sol";
import {ERC2981Upgradeable} from "@openzeppelin/contracts-upgradeable/token/common/ERC2981Upgradeable.sol";
import {Ownable2StepUpgradeable} from "@openzeppelin/contracts-upgradeable/access/Ownable2StepUpgradeable.sol";
import {PausableUpgradeable} from "@openzeppelin/contracts-upgradeable/utils/PausableUpgradeable.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import {CollectionInitConfig} from "./interfaces/IQomCollectionConfig.sol";

/**
 * @title QomNFTCollectionUpgradeable
 * @notice UUPS Upgradeable (ERC-1967) ERC-721 + ERC-2981 Simple Mint collection.
 * @dev Deployed behind ERC1967Proxy when a creator explicitly opts into upgradeability.
 *      Only the collection owner can authorize UUPS upgrades.
 *      Exposes isUpgradeable() == true as an on-chain transparency flag.
 */
contract QomNFTCollectionUpgradeable is
    Initializable,
    ERC721Upgradeable,
    ERC2981Upgradeable,
    Ownable2StepUpgradeable,
    PausableUpgradeable,
    ReentrancyGuard,
    UUPSUpgradeable
{
    uint256 public constant MAX_SIMPLE_MINT_SUPPLY = 2_500;
    uint256 public constant MAX_BATCH_MINT = 50;
    uint96 public constant MAX_ROYALTY_BPS = 1_000; // 10%
    uint96 public constant MINT_FEE_BPS = 500; // 5%
    uint96 public constant BPS_DENOMINATOR = 10_000;
    uint256 private constant TRANSFER_GAS_LIMIT = 50_000;

    uint256 public maxSupply;
    address public treasury;
    address public factory;

    uint256 public totalSupply;
    uint256 public mintPrice;
    uint256 public maxPerWallet;
    address public payoutAddress;

    string private _baseTokenURI;
    string public contractURI;

    mapping(address minter => uint256 count) public mintedPerWallet;
    mapping(address recipient => uint256 amount) public pendingWithdrawals;
    mapping(uint256 tokenId => uint256) public tokenTransferNonce;

    event Minted(address indexed minter, uint256 startTokenId, uint256 quantity, uint256 totalPaid);
    event MintPriceUpdated(uint256 oldPrice, uint256 newPrice);
    event MaxPerWalletUpdated(uint256 oldMax, uint256 newMax);
    event PayoutAddressUpdated(address indexed oldPayout, address indexed newPayout);
    event BaseURIUpdated(string newBaseURI);
    event ContractURIUpdated(string newContractURI);
    event DefaultRoyaltyUpdated(address indexed receiver, uint96 feeNumerator);
    event WithdrawalCredited(address indexed recipient, uint256 amount);
    event Withdrawn(address indexed recipient, uint256 amount);

    error ZeroAddress();
    error InvalidMaxSupply(uint256 supplied);
    error RoyaltyTooHigh(uint96 bps);
    error InvalidQuantity();
    error BatchLimitExceeded(uint256 requested, uint256 maxBatch);
    error MaxSupplyExceeded(uint256 requested, uint256 remaining);
    error WalletLimitExceeded(uint256 minted, uint256 requested, uint256 limit);
    error InsufficientPayment(uint256 required, uint256 provided);
    error NothingToWithdraw();
    error WithdrawFailed();
    error OwnershipRenunciationDisabled();

    /// @custom:oz-upgrades-unsafe-allow constructor
    constructor() {
        _disableInitializers();
    }

    function initialize(CollectionInitConfig memory cfg) external initializer {
        if (cfg.creator == address(0) || cfg.treasury == address(0)) revert ZeroAddress();
        if (cfg.maxSupply == 0 || cfg.maxSupply > MAX_SIMPLE_MINT_SUPPLY) {
            revert InvalidMaxSupply(cfg.maxSupply);
        }
        if (cfg.royaltyBps > MAX_ROYALTY_BPS) revert RoyaltyTooHigh(cfg.royaltyBps);
        if (cfg.royaltyBps > 0 && cfg.royaltyReceiver == address(0)) revert ZeroAddress();

        __ERC721_init(cfg.name, cfg.symbol);
        __ERC2981_init();
        __Ownable_init(cfg.creator);
        __Ownable2Step_init();
        __Pausable_init();

        maxSupply = cfg.maxSupply;
        mintPrice = cfg.mintPrice;
        maxPerWallet = cfg.maxPerWallet;
        payoutAddress = cfg.creator;
        treasury = cfg.treasury;
        factory = cfg.factory;
        _baseTokenURI = cfg.baseURI;
        contractURI = cfg.contractURI;

        if (cfg.royaltyBps > 0) {
            _setDefaultRoyalty(cfg.royaltyReceiver, cfg.royaltyBps);
        }
    }

    function isUpgradeable() external pure returns (bool) {
        return true;
    }

    function mint(uint256 quantity) external payable whenNotPaused nonReentrant {
        if (quantity == 0) revert InvalidQuantity();
        if (quantity > MAX_BATCH_MINT) revert BatchLimitExceeded(quantity, MAX_BATCH_MINT);

        uint256 currentSupply = totalSupply;
        if (currentSupply + quantity > maxSupply) {
            revert MaxSupplyExceeded(quantity, maxSupply - currentSupply);
        }

        uint256 alreadyMinted = mintedPerWallet[msg.sender];
        uint256 walletLimit = maxPerWallet;
        if (walletLimit > 0 && alreadyMinted + quantity > walletLimit) {
            revert WalletLimitExceeded(alreadyMinted, quantity, walletLimit);
        }
        mintedPerWallet[msg.sender] = alreadyMinted + quantity;

        uint256 totalCost = mintPrice * quantity;
        if (msg.value < totalCost) {
            revert InsufficientPayment(totalCost, msg.value);
        }

        uint256 startTokenId = currentSupply + 1;
        totalSupply = currentSupply + quantity;

        for (uint256 i = 0; i < quantity; ) {
            _safeMint(msg.sender, startTokenId + i);
            unchecked {
                ++i;
            }
        }

        emit Minted(msg.sender, startTokenId, quantity, totalCost);

        if (totalCost > 0) {
            uint256 treasuryFee = (totalCost * MINT_FEE_BPS) / BPS_DENOMINATOR;
            uint256 creatorProceeds = totalCost - treasuryFee;

            if (treasuryFee > 0) {
                _safeSendOrCredit(treasury, treasuryFee);
            }
            if (creatorProceeds > 0) {
                _safeSendOrCredit(payoutAddress, creatorProceeds);
            }
        }

        uint256 excess = msg.value - totalCost;
        if (excess > 0) {
            _safeSendOrCredit(msg.sender, excess);
        }
    }

    function ownerMint(address to, uint256 quantity) external onlyOwner nonReentrant {
        if (to == address(0)) revert ZeroAddress();
        if (quantity == 0) revert InvalidQuantity();
        if (quantity > MAX_BATCH_MINT) revert BatchLimitExceeded(quantity, MAX_BATCH_MINT);

        uint256 currentSupply = totalSupply;
        if (currentSupply + quantity > maxSupply) {
            revert MaxSupplyExceeded(quantity, maxSupply - currentSupply);
        }

        mintedPerWallet[to] += quantity;

        uint256 startTokenId = currentSupply + 1;
        totalSupply = currentSupply + quantity;

        for (uint256 i = 0; i < quantity; ) {
            _safeMint(to, startTokenId + i);
            unchecked {
                ++i;
            }
        }

        emit Minted(to, startTokenId, quantity, 0);
    }

    function withdraw() external nonReentrant {
        uint256 amount = pendingWithdrawals[msg.sender];
        if (amount == 0) revert NothingToWithdraw();

        pendingWithdrawals[msg.sender] = 0;

        (bool ok, ) = payable(msg.sender).call{value: amount}("");
        if (!ok) revert WithdrawFailed();

        emit Withdrawn(msg.sender, amount);
    }

    // -------------------------------------------------------------------------
    // Creator / Owner Admin Functions
    // -------------------------------------------------------------------------

    function setBaseURI(string calldata newBaseURI) external onlyOwner {
        _baseTokenURI = newBaseURI;
        emit BaseURIUpdated(newBaseURI);
    }

    function setContractURI(string calldata newContractURI) external onlyOwner {
        contractURI = newContractURI;
        emit ContractURIUpdated(newContractURI);
    }

    function setMintPrice(uint256 newMintPrice) external onlyOwner {
        uint256 old = mintPrice;
        mintPrice = newMintPrice;
        emit MintPriceUpdated(old, newMintPrice);
    }

    function setMaxPerWallet(uint256 newMaxPerWallet) external onlyOwner {
        uint256 old = maxPerWallet;
        maxPerWallet = newMaxPerWallet;
        emit MaxPerWalletUpdated(old, newMaxPerWallet);
    }

    function setPayoutAddress(address newPayoutAddress) external onlyOwner {
        if (newPayoutAddress == address(0)) revert ZeroAddress();
        address old = payoutAddress;
        payoutAddress = newPayoutAddress;
        emit PayoutAddressUpdated(old, newPayoutAddress);
    }

    function setDefaultRoyalty(address receiver, uint96 feeNumerator) external onlyOwner {
        if (feeNumerator > MAX_ROYALTY_BPS) revert RoyaltyTooHigh(feeNumerator);
        if (feeNumerator == 0) {
            _deleteDefaultRoyalty();
        } else {
            if (receiver == address(0)) revert ZeroAddress();
            _setDefaultRoyalty(receiver, feeNumerator);
        }
        emit DefaultRoyaltyUpdated(receiver, feeNumerator);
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
    // Overrides & UUPS Authorization
    // -------------------------------------------------------------------------

    function _update(
        address to,
        uint256 tokenId,
        address auth
    ) internal override returns (address) {
        address from = super._update(to, tokenId, auth);
        if (from != address(0) && from != to) {
            unchecked {
                ++tokenTransferNonce[tokenId];
            }
        }
        return from;
    }

    function _authorizeUpgrade(address /*newImplementation*/) internal override onlyOwner {}

    function _baseURI() internal view override returns (string memory) {
        return _baseTokenURI;
    }

    function supportsInterface(
        bytes4 interfaceId
    ) public view override(ERC721Upgradeable, ERC2981Upgradeable) returns (bool) {
        return super.supportsInterface(interfaceId);
    }

    function _safeSendOrCredit(address recipient, uint256 amount) internal {
        (bool ok, ) = payable(recipient).call{value: amount, gas: TRANSFER_GAS_LIMIT}("");
        if (!ok) {
            pendingWithdrawals[recipient] += amount;
            emit WithdrawalCredited(recipient, amount);
        }
    }

    /// @dev Reserved storage gap for future upgradeable versions.
    uint256[39] private __gap;
}
