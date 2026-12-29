// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {ERC721} from "@openzeppelin/contracts/token/ERC721/ERC721.sol";
import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {Ownable2Step} from "@openzeppelin/contracts/access/Ownable2Step.sol";
import {Pausable} from "@openzeppelin/contracts/utils/Pausable.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";

/**
 * @title QomNameRegistry
 * @notice Canonical ERC-721 .qom name service for Qomzone on QOM Chain (chain ID 33303).
 * @dev Single official registry (anti-copycat). Labels are strictly 1-30 ASCII lowercase a-z / 0-9.
 *      Only "qomzone" is pre-reserved on-chain by default so only the owner can mint qomzone.qom.
 *      Primary names automatically clear on transfer to another address, sale, or burn (preserved on self-transfer).
 *      Tracks per-token transferNonces so stale marketplace listings can never revive after transfer.
 */
contract QomNameRegistry is ERC721, Ownable2Step, Pausable, ReentrancyGuard {
    uint256 public constant MIN_LABEL_LENGTH = 1;
    uint256 public constant MAX_LABEL_LENGTH = 30;
    uint256 private constant TRANSFER_GAS_LIMIT = 50_000;

    /// @notice Treasury address receiving all registration proceeds.
    address public treasury;

    /// @notice Pricing tiers in QOMX (18 decimals) for new registrations.
    uint256 public price1Char = 900_000 ether;
    uint256 public price2Char = 700_000 ether;
    uint256 public price3Char = 370_000 ether;
    uint256 public price4Char = 100_000 ether;
    uint256 public price5PlusChar = 35_000 ether;

    string private _baseTokenURI;

    mapping(uint256 tokenId => string) private _labels;
    mapping(address owner => uint256 tokenId) private _primaryTokenId;
    mapping(address recipient => uint256 amount) public pendingWithdrawals;
    mapping(uint256 tokenId => bool) public isReserved;
    mapping(uint256 tokenId => uint256) public tokenTransferNonce;

    event NameRegistered(
        uint256 indexed tokenId,
        address indexed owner,
        string label,
        uint256 pricePaid
    );
    event NameReserved(uint256 indexed tokenId, string label, bool reserved);
    event ReservedNameMinted(uint256 indexed tokenId, address indexed to, string label);
    event PrimaryNameSet(address indexed account, uint256 indexed tokenId, string label);
    event PrimaryNameCleared(address indexed account, uint256 indexed previousTokenId);
    event PricesUpdated(
        uint256 price1Char,
        uint256 price2Char,
        uint256 price3Char,
        uint256 price4Char,
        uint256 price5PlusChar
    );
    event TierPriceUpdated(uint8 indexed tier, uint256 newPrice);
    event TreasuryUpdated(address indexed oldTreasury, address indexed newTreasury);
    event BaseURIUpdated(string newBaseURI);
    event WithdrawalCredited(address indexed recipient, uint256 amount);
    event Withdrawn(address indexed recipient, uint256 amount);

    error ZeroAddress();
    error InvalidLabelLength(uint256 length);
    error InvalidLabelCharacter(bytes1 character, uint256 index);
    error InvalidTier(uint8 tier);
    error NameAlreadyRegistered(string label);
    error NameIsReserved(string label);
    error NameNotReserved(string label);
    error InsufficientPayment(uint256 required, uint256 provided);
    error NotNameOwner(uint256 tokenId);
    error NothingToWithdraw();
    error WithdrawFailed();
    error OwnershipRenunciationDisabled();

    /**
     * @param treasury_ Treasury address receiving registration revenue.
     * @param initialOwner_ Initial admin/owner address (Ownable2Step).
     */
    constructor(
        address treasury_,
        address initialOwner_
    ) ERC721("Qomzone .qom Names", "QOMNAME") Ownable(initialOwner_) {
        if (treasury_ == address(0)) revert ZeroAddress();
        treasury = treasury_;

        // Pre-reserve ONLY "qomzone" on-chain by default
        uint256 qomzoneId = uint256(keccak256(bytes("qomzone")));
        isReserved[qomzoneId] = true;
        emit NameReserved(qomzoneId, "qomzone", true);
    }

    // -------------------------------------------------------------------------
    // Registration & Primary Name Management
    // -------------------------------------------------------------------------

    /**
     * @notice Register a new .qom name (e.g. "world" for "world.qom").
     * @param label Lowercase alphanumeric label (a-z, 0-9), 1 to 30 characters.
     * @return tokenId Deterministic token ID derived from keccak256(bytes(label)).
     */
    function register(
        string calldata label
    ) external payable whenNotPaused nonReentrant returns (uint256 tokenId) {
        uint256 len = _validateLabel(label);
        tokenId = uint256(keccak256(bytes(label)));

        if (isReserved[tokenId]) {
            revert NameIsReserved(label);
        }
        if (_ownerOf(tokenId) != address(0)) {
            revert NameAlreadyRegistered(label);
        }

        uint256 price = _priceForLength(len);
        if (msg.value < price) {
            revert InsufficientPayment(price, msg.value);
        }

        // Effects before external interactions
        _labels[tokenId] = label;

        bool autoSetPrimary = (_primaryTokenId[msg.sender] == 0);
        if (autoSetPrimary) {
            _primaryTokenId[msg.sender] = tokenId;
        }

        _safeMint(msg.sender, tokenId);

        emit NameRegistered(tokenId, msg.sender, label, price);
        if (autoSetPrimary) {
            emit PrimaryNameSet(msg.sender, tokenId, label);
        }

        if (price > 0) {
            _safeSendOrCredit(treasury, price);
        }

        uint256 excess = msg.value - price;
        if (excess > 0) {
            _safeSendOrCredit(msg.sender, excess);
        }
    }

    /**
     * @notice Set the caller's primary .qom name. Caller must own the label.
     */
    function setPrimaryName(string calldata label) external nonReentrant {
        _validateLabel(label);
        uint256 tokenId = uint256(keccak256(bytes(label)));
        if (_ownerOf(tokenId) != msg.sender) {
            revert NotNameOwner(tokenId);
        }

        _primaryTokenId[msg.sender] = tokenId;
        emit PrimaryNameSet(msg.sender, tokenId, label);
    }

    /**
     * @notice Clear the caller's primary .qom name.
     */
    function clearPrimaryName() external {
        uint256 prev = _primaryTokenId[msg.sender];
        if (prev != 0) {
            delete _primaryTokenId[msg.sender];
            emit PrimaryNameCleared(msg.sender, prev);
        }
    }

    /**
     * @notice Burn a .qom name token. Restricted strictly to the token owner (approved operators cannot burn).
     */
    function burn(uint256 tokenId) external nonReentrant {
        if (_requireOwned(tokenId) != msg.sender) {
            revert NotNameOwner(tokenId);
        }
        _burn(tokenId);
    }

    /**
     * @notice Withdraw any pending QOMX balance credited after a failed direct transfer.
     * @dev Intentionally callable even when paused so funds are never trapped.
     */
    function withdraw() external nonReentrant {
        uint256 amount = pendingWithdrawals[msg.sender];
        if (amount == 0) revert NothingToWithdraw();

        pendingWithdrawals[msg.sender] = 0;

        (bool ok, ) = payable(msg.sender).call{value: amount}("");
        if (!ok) revert WithdrawFailed();

        emit Withdrawn(msg.sender, amount);
    }

    // -------------------------------------------------------------------------
    // View / Resolution Functions
    // -------------------------------------------------------------------------

    function resolve(string calldata label) external view returns (address) {
        if (!_isValidLabel(label)) return address(0);
        return _ownerOf(uint256(keccak256(bytes(label))));
    }

    function reverseResolve(address account) external view returns (string memory) {
        uint256 tokenId = _primaryTokenId[account];
        if (tokenId == 0 || _ownerOf(tokenId) != account) {
            return "";
        }
        return _labels[tokenId];
    }

    function isAvailable(string calldata label) external view returns (bool) {
        if (!_isValidLabel(label)) return false;
        uint256 tokenId = uint256(keccak256(bytes(label)));
        return !isReserved[tokenId] && _ownerOf(tokenId) == address(0);
    }

    function getPrice(string calldata label) external view returns (uint256) {
        uint256 len = _validateLabel(label);
        return _priceForLength(len);
    }

    function getLabel(uint256 tokenId) external view returns (string memory) {
        return _labels[tokenId];
    }

    function tokenIdOf(string calldata label) external pure returns (uint256) {
        _validateLabel(label);
        return uint256(keccak256(bytes(label)));
    }

    function primaryTokenIdOf(address account) external view returns (uint256) {
        return _primaryTokenId[account];
    }

    // -------------------------------------------------------------------------
    // Admin Functions (Owner Only)
    // -------------------------------------------------------------------------

    /**
     * @notice Reserve or unreserve an unregistered label.
     */
    function setReserved(string calldata label, bool reserved) external onlyOwner {
        _validateLabel(label);
        uint256 tokenId = uint256(keccak256(bytes(label)));
        if (reserved && _ownerOf(tokenId) != address(0)) {
            revert NameAlreadyRegistered(label);
        }
        isReserved[tokenId] = reserved;
        emit NameReserved(tokenId, label, reserved);
    }

    /**
     * @notice Mint a reserved label (e.g. "qomzone") to a designated recipient wallet.
     */
    function mintReserved(
        string calldata label,
        address to
    ) external onlyOwner nonReentrant returns (uint256 tokenId) {
        if (to == address(0)) revert ZeroAddress();
        _validateLabel(label);
        tokenId = uint256(keccak256(bytes(label)));
        if (!isReserved[tokenId]) revert NameNotReserved(label);
        if (_ownerOf(tokenId) != address(0)) revert NameAlreadyRegistered(label);

        // Keep isReserved[tokenId] == true so even if burned later, nobody else can register it publicly (N4)
        _labels[tokenId] = label;

        bool autoSetPrimary = (_primaryTokenId[to] == 0);
        if (autoSetPrimary) {
            _primaryTokenId[to] = tokenId;
        }

        _safeMint(to, tokenId);

        emit ReservedNameMinted(tokenId, to, label);
        if (autoSetPrimary) {
            emit PrimaryNameSet(to, tokenId, label);
        }
    }

    function setPrices(
        uint256 p1,
        uint256 p2,
        uint256 p3,
        uint256 p4,
        uint256 p5Plus
    ) external onlyOwner {
        price1Char = p1;
        price2Char = p2;
        price3Char = p3;
        price4Char = p4;
        price5PlusChar = p5Plus;
        emit PricesUpdated(p1, p2, p3, p4, p5Plus);
    }

    function setPriceForTier(uint8 tier, uint256 newPrice) external onlyOwner {
        if (tier == 1) {
            price1Char = newPrice;
        } else if (tier == 2) {
            price2Char = newPrice;
        } else if (tier == 3) {
            price3Char = newPrice;
        } else if (tier == 4) {
            price4Char = newPrice;
        } else if (tier == 5) {
            price5PlusChar = newPrice;
        } else {
            revert InvalidTier(tier);
        }
        emit TierPriceUpdated(tier, newPrice);
    }

    function setTreasury(address newTreasury) external onlyOwner {
        if (newTreasury == address(0)) revert ZeroAddress();
        address old = treasury;
        treasury = newTreasury;
        emit TreasuryUpdated(old, newTreasury);
    }

    function setBaseURI(string calldata newBaseURI) external onlyOwner {
        _baseTokenURI = newBaseURI;
        emit BaseURIUpdated(newBaseURI);
    }

    function pause() external onlyOwner {
        _pause();
    }

    function unpause() external onlyOwner {
        _unpause();
    }

    /**
     * @dev Disabled to prevent accidentally leaving the canonical registry ownerless.
     */
    function renounceOwnership() public view override onlyOwner {
        revert OwnershipRenunciationDisabled();
    }

    // -------------------------------------------------------------------------
    // Internal Hooks & Helpers
    // -------------------------------------------------------------------------

    /**
     * @dev Clears the sender's primary name automatically whenever their primary name NFT
     *      is transferred to another address, sold, or burned. Self-transfers (from == to) preserve primary name.
     *      Increments tokenTransferNonce on transfers/burns to invalidate stale marketplace listings.
     */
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
            if (_primaryTokenId[from] == tokenId) {
                delete _primaryTokenId[from];
                emit PrimaryNameCleared(from, tokenId);
            }
        }

        if (to == address(0)) {
            delete _labels[tokenId];
        }

        return from;
    }

    function _baseURI() internal view override returns (string memory) {
        return _baseTokenURI;
    }

    function _validateLabel(string memory label) internal pure returns (uint256 len) {
        bytes memory b = bytes(label);
        len = b.length;
        if (len < MIN_LABEL_LENGTH || len > MAX_LABEL_LENGTH) {
            revert InvalidLabelLength(len);
        }
        for (uint256 i = 0; i < len; ) {
            bytes1 c = b[i];
            bool valid = (c >= 0x61 && c <= 0x7a) || (c >= 0x30 && c <= 0x39);
            if (!valid) {
                revert InvalidLabelCharacter(c, i);
            }
            unchecked {
                ++i;
            }
        }
    }

    function _isValidLabel(string memory label) internal pure returns (bool) {
        bytes memory b = bytes(label);
        uint256 len = b.length;
        if (len < MIN_LABEL_LENGTH || len > MAX_LABEL_LENGTH) {
            return false;
        }
        for (uint256 i = 0; i < len; ) {
            bytes1 c = b[i];
            bool valid = (c >= 0x61 && c <= 0x7a) || (c >= 0x30 && c <= 0x39);
            if (!valid) return false;
            unchecked {
                ++i;
            }
        }
        return true;
    }

    function _priceForLength(uint256 len) internal view returns (uint256) {
        if (len == 1) return price1Char;
        if (len == 2) return price2Char;
        if (len == 3) return price3Char;
        if (len == 4) return price4Char;
        return price5PlusChar;
    }

    function _safeSendOrCredit(address recipient, uint256 amount) internal {
        (bool ok, ) = payable(recipient).call{value: amount, gas: TRANSFER_GAS_LIMIT}("");
        if (!ok) {
            pendingWithdrawals[recipient] += amount;
            emit WithdrawalCredited(recipient, amount);
        }
    }
}
