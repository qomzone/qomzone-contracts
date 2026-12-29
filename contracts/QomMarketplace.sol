// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {Ownable2Step} from "@openzeppelin/contracts/access/Ownable2Step.sol";
import {Pausable} from "@openzeppelin/contracts/utils/Pausable.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import {IERC721} from "@openzeppelin/contracts/token/ERC721/IERC721.sol";
import {IERC721Receiver} from "@openzeppelin/contracts/token/ERC721/IERC721Receiver.sol";
import {IERC2981} from "@openzeppelin/contracts/interfaces/IERC2981.sol";
import {ERC165Checker} from "@openzeppelin/contracts/utils/introspection/ERC165Checker.sol";

interface IQomCollectionFactory {
    function isActiveCollection(address collection) external view returns (bool);
}

/**
 * @title QomMarketplace
 * @notice Qomzone NFT Marketplace supporting Fixed-Price Listings, English Auctions (escrow + 5 min anti-snipe
 *         + pull-based NFT claim), and Escrowed Offers on QOM Chain (33303).
 * @dev Coupled to QomCollectionFactory (active collections only) and the canonical QomNameRegistry.
 *      Implements ReentrancyGuard, CEI, bounded-gas & bounded-returndata staticcalls (anti-returnbomb),
 *      pull-payment QOMX fallback, pull-based auction NFT delivery, listing expiration + transferNonce
 *      anti-revival, seller minProceeds protection against royalty hikes, and buyer maxPrice protection.
 */
contract QomMarketplace is Ownable2Step, Pausable, ReentrancyGuard, IERC721Receiver {
    uint96 public constant MARKETPLACE_FEE_BPS = 500; // 5%
    uint96 public constant MAX_ROYALTY_BPS = 1_000; // 10% safety cap on ERC-2981 royalties
    uint96 public constant BPS_DENOMINATOR = 10_000;

    uint256 public constant DEFAULT_LISTING_FEE = 10 ether; // 10 QOMX
    uint256 public constant MAX_LISTING_FEE = 1_000 ether;

    uint64 public constant MAX_LISTING_DURATION = 180 days;
    uint64 public constant ANTI_SNIPE_WINDOW = 5 minutes;
    uint64 public constant MIN_AUCTION_DURATION = 15 minutes;
    uint64 public constant MAX_AUCTION_DURATION = 30 days;

    uint96 public constant DEFAULT_MIN_BID_INCREMENT_BPS = 500; // 5%
    uint96 public constant MAX_MIN_BID_INCREMENT_BPS = 2_500; // 25%

    uint256 private constant TRANSFER_GAS_LIMIT = 50_000;
    uint256 private constant EXTERNAL_STATICCALL_GAS = 30_000;

    bytes4 private constant SELECTOR_ROYALTY_INFO = bytes4(keccak256("royaltyInfo(uint256,uint256)"));
    bytes4 private constant SELECTOR_TRANSFER_NONCE = bytes4(keccak256("tokenTransferNonce(uint256)"));
    bytes4 private constant SELECTOR_OWNER_OF = bytes4(keccak256("ownerOf(uint256)"));

    struct Listing {
        address seller;
        uint256 price;
        uint256 minProceeds;
        uint256 transferNonce;
        uint64 sellerNonce;
        uint64 listedAt;
        uint64 deadline;
        bool hasTransferNonce;
    }

    struct Auction {
        address seller;
        address nft;
        uint256 tokenId;
        uint256 reservePrice;
        uint256 highestBid;
        address highestBidder;
        uint64 startTime;
        uint64 endTime;
        bool settled;
        bool cancelled;
        bool nftClaimed;
        address nftClaimant;
    }

    struct Offer {
        address buyer;
        address nft;
        uint256 tokenId;
        uint256 amount;
        uint64 expiration;
        bool active;
    }

    address public treasury;
    address public collectionFactory;
    address public nameRegistry;

    uint256 public listingFee;
    uint96 public minBidIncrementBps;

    uint256 public nextAuctionId = 1;
    uint256 public nextOfferId = 1;

    mapping(address nft => mapping(uint256 tokenId => Listing)) public listings;
    mapping(address seller => uint64 nonce) public sellerListingNonce;
    mapping(uint256 auctionId => Auction) public auctions;
    mapping(uint256 offerId => Offer) public offers;
    mapping(address recipient => uint256 amount) public pendingWithdrawals;

    event ItemListed(
        address indexed nft,
        uint256 indexed tokenId,
        address indexed seller,
        uint256 price,
        uint256 minProceeds,
        uint64 deadline
    );
    event ListingPriceUpdated(
        address indexed nft,
        uint256 indexed tokenId,
        address indexed seller,
        uint256 newPrice,
        uint256 newMinProceeds
    );
    event ListingCancelled(address indexed nft, uint256 indexed tokenId, address indexed seller);
    event SellerListingsInvalidated(address indexed seller, uint64 newNonce);
    event ItemSold(
        address indexed nft,
        uint256 indexed tokenId,
        address indexed seller,
        address buyer,
        uint256 price,
        uint256 marketplaceFee,
        uint256 royaltyAmount,
        address royaltyReceiver
    );

    event AuctionCreated(
        uint256 indexed auctionId,
        address indexed nft,
        uint256 indexed tokenId,
        address seller,
        uint256 reservePrice,
        uint64 startTime,
        uint64 endTime
    );
    event BidPlaced(uint256 indexed auctionId, address indexed bidder, uint256 amount, uint64 newEndTime);
    event AuctionExtended(uint256 indexed auctionId, uint64 newEndTime);
    event AuctionSettled(
        uint256 indexed auctionId,
        address indexed winner,
        uint256 finalPrice,
        address nftClaimant
    );
    event AuctionSettledEscrowMissing(
        uint256 indexed auctionId,
        address indexed refundedBidder,
        uint256 refundedAmount
    );
    event AuctionNFTClaimed(uint256 indexed auctionId, address indexed claimant, address indexed recipient);
    event AuctionCancelled(uint256 indexed auctionId);

    event OfferCreated(
        uint256 indexed offerId,
        address indexed nft,
        uint256 indexed tokenId,
        address buyer,
        uint256 amount,
        uint64 expiration
    );
    event OfferCancelled(uint256 indexed offerId);
    event OfferAccepted(
        uint256 indexed offerId,
        address indexed nft,
        uint256 indexed tokenId,
        address seller,
        address buyer,
        uint256 amount
    );

    event ListingFeeUpdated(uint256 oldFee, uint256 newFee);
    event MinBidIncrementUpdated(uint96 oldBps, uint96 newBps);
    event TreasuryUpdated(address indexed oldTreasury, address indexed newTreasury);
    event CollectionFactoryUpdated(address indexed oldFactory, address indexed newFactory);
    event NameRegistryUpdated(address indexed oldRegistry, address indexed newRegistry);
    event WithdrawalCredited(address indexed recipient, uint256 amount);
    event Withdrawn(address indexed recipient, uint256 amount);

    error ZeroAddress();
    error NotAContract(address target);
    error CollectionNotAllowed(address nft);
    error InvalidPrice();
    error InvalidMinProceeds();
    error InvalidDeadline();
    error InvalidListingFee(uint256 expected, uint256 provided);
    error ListingFeeTooHigh(uint256 fee, uint256 maxAllowed);
    error InvalidBidIncrementBps(uint96 bps);
    error NotTokenOwner();
    error MarketplaceNotApproved();
    error ListingNotFound();
    error ListingExpired();
    error NotListingSeller();
    error StaleListing();
    error CannotBuyOwnItem();
    error PriceExceedsMax(uint256 actualPrice, uint256 maxPrice);
    error IncorrectPayment(uint256 expected, uint256 provided);
    error ProceedsBelowMinimum(uint256 actualProceeds, uint256 minProceeds);
    error InvalidDuration(uint64 duration);
    error AuctionNotFound();
    error AuctionNotActive();
    error AuctionNotSettled();
    error AuctionNFTAlreadyClaimed();
    error NotAuctionClaimant();
    error AuctionEnded();
    error AuctionNotEnded();
    error AuctionEscrowMissing();
    error EscrowTransferFailed();
    error InvalidRecipient();
    error SellerCannotBid();
    error BidTooLow(uint256 minRequired, uint256 provided);
    error NotAuctionSeller();
    error AuctionHasBids();
    error InvalidExpiration();
    error OfferNotActive();
    error OfferExpired();
    error NotOfferBuyer();
    error CannotAcceptOwnOffer();
    error UnsolicitedERC721Transfer();
    error NothingToWithdraw();
    error WithdrawFailed();
    error OwnershipRenunciationDisabled();

    constructor(
        address treasury_,
        address collectionFactory_,
        address nameRegistry_,
        address initialOwner_
    ) Ownable(initialOwner_) {
        if (
            treasury_ == address(0) ||
            collectionFactory_ == address(0) ||
            nameRegistry_ == address(0)
        ) {
            revert ZeroAddress();
        }
        if (collectionFactory_.code.length == 0) revert NotAContract(collectionFactory_);
        if (nameRegistry_.code.length == 0) revert NotAContract(nameRegistry_);
        treasury = treasury_;
        collectionFactory = collectionFactory_;
        nameRegistry = nameRegistry_;
        listingFee = DEFAULT_LISTING_FEE;
        minBidIncrementBps = DEFAULT_MIN_BID_INCREMENT_BPS;
    }

    // -------------------------------------------------------------------------
    // Collection Eligibility Check (Factory + Canonical QomNameRegistry)
    // -------------------------------------------------------------------------

    function isAllowedCollection(address nft) public view returns (bool) {
        if (nft == address(0)) return false;
        if (nft == nameRegistry) return true;
        return IQomCollectionFactory(collectionFactory).isActiveCollection(nft);
    }

    // -------------------------------------------------------------------------
    // Fixed-Price Listings (Non-Custodial, Expiring, Anti-Revival, MinProceeds)
    // -------------------------------------------------------------------------

    /**
     * @notice List an ERC-721 token for fixed-price sale. Requires exact listingFee (default 10 QOMX).
     * @param nft Collection address (must be active in QomCollectionFactory or canonical QomNameRegistry).
     * @param tokenId Token ID to list.
     * @param price Fixed sale price in wei.
     * @param minProceeds Minimum net seller proceeds after 5% marketplace fee & ERC-2981 royalty (0 = no floor).
     * @param deadline Mandatory expiration timestamp (must be > now and <= now + 180 days).
     */
    function listItem(
        address nft,
        uint256 tokenId,
        uint256 price,
        uint256 minProceeds,
        uint64 deadline
    ) external payable whenNotPaused nonReentrant {
        _requireAllowedCollection(nft);
        if (price == 0) revert InvalidPrice();
        if (
            deadline <= block.timestamp ||
            deadline > uint64(block.timestamp) + MAX_LISTING_DURATION
        ) {
            revert InvalidDeadline();
        }
        if (msg.value != listingFee) revert InvalidListingFee(listingFee, msg.value);

        uint256 maxPossibleProceeds = price - ((price * MARKETPLACE_FEE_BPS) / BPS_DENOMINATOR);
        if (minProceeds > maxPossibleProceeds) revert InvalidMinProceeds();

        IERC721 token = IERC721(nft);
        if (token.ownerOf(tokenId) != msg.sender) revert NotTokenOwner();
        if (
            token.getApproved(tokenId) != address(this) &&
            !token.isApprovedForAll(msg.sender, address(this))
        ) {
            revert MarketplaceNotApproved();
        }

        (bool hasNonce, uint256 tNonce) = _safeTokenTransferNonce(nft, tokenId);

        listings[nft][tokenId] = Listing({
            seller: msg.sender,
            price: price,
            minProceeds: minProceeds,
            transferNonce: tNonce,
            sellerNonce: sellerListingNonce[msg.sender],
            listedAt: uint64(block.timestamp),
            deadline: deadline,
            hasTransferNonce: hasNonce
        });

        emit ItemListed(nft, tokenId, msg.sender, price, minProceeds, deadline);

        if (msg.value > 0) {
            _safeSendOrCredit(treasury, msg.value);
        }
    }

    /**
     * @notice Update the price and minProceeds of an active, unexpired listing without paying a new listing fee.
     */
    function updateListingPrice(
        address nft,
        uint256 tokenId,
        uint256 newPrice,
        uint256 newMinProceeds
    ) external whenNotPaused nonReentrant {
        if (newPrice == 0) revert InvalidPrice();
        uint256 maxPossibleProceeds = newPrice -
            ((newPrice * MARKETPLACE_FEE_BPS) / BPS_DENOMINATOR);
        if (newMinProceeds > maxPossibleProceeds) revert InvalidMinProceeds();

        Listing storage listing = listings[nft][tokenId];
        if (listing.seller == address(0)) revert ListingNotFound();
        if (listing.seller != msg.sender) revert NotListingSeller();
        if (block.timestamp > listing.deadline) revert ListingExpired();
        if (listing.sellerNonce != sellerListingNonce[msg.sender]) revert StaleListing();
        if (IERC721(nft).ownerOf(tokenId) != msg.sender) revert StaleListing();
        if (listing.hasTransferNonce) {
            (bool okNonce, uint256 currentNonce) = _safeTokenTransferNonce(nft, tokenId);
            if (!okNonce || currentNonce != listing.transferNonce) revert StaleListing();
        }

        listing.price = newPrice;
        listing.minProceeds = newMinProceeds;
        emit ListingPriceUpdated(nft, tokenId, msg.sender, newPrice, newMinProceeds);
    }

    /**
     * @notice Bulk-invalidate all prior fixed-price listings created by msg.sender.
     */
    function invalidateAllListings() external {
        uint64 newNonce = ++sellerListingNonce[msg.sender];
        emit SellerListingsInvalidated(msg.sender, newNonce);
    }

    /**
     * @notice Cancel an active listing. Callable by seller, marketplace owner, or anyone if demonstrably stale/expired.
     * @dev Transient ownerOf() reverts do NOT allow third-party cancellation (L2).
     */
    function cancelListing(address nft, uint256 tokenId) external nonReentrant {
        Listing memory listing = listings[nft][tokenId];
        if (listing.seller == address(0)) revert ListingNotFound();

        bool canThirdPartyCancel = false;
        if (
            block.timestamp > listing.deadline ||
            listing.sellerNonce != sellerListingNonce[listing.seller]
        ) {
            canThirdPartyCancel = true;
        } else if (listing.hasTransferNonce) {
            (bool okNonce, uint256 currentNonce) = _safeTokenTransferNonce(nft, tokenId);
            if (okNonce && currentNonce != listing.transferNonce) {
                canThirdPartyCancel = true;
            }
        }

        if (!canThirdPartyCancel) {
            try IERC721(nft).ownerOf(tokenId) returns (address currentOwner) {
                if (currentOwner != listing.seller) {
                    canThirdPartyCancel = true;
                }
            } catch {
                // Transient/ambiguous ownerOf revert: only seller or marketplace owner may cancel
            }
        }

        if (msg.sender != listing.seller && msg.sender != owner() && !canThirdPartyCancel) {
            revert NotListingSeller();
        }

        delete listings[nft][tokenId];
        emit ListingCancelled(nft, tokenId, listing.seller);
    }

    /**
     * @notice Purchase a fixed-price listed NFT with buyer maxPrice protection against seller front-running.
     */
    function buyItem(
        address nft,
        uint256 tokenId,
        uint256 maxPrice
    ) external payable whenNotPaused nonReentrant {
        _requireAllowedCollection(nft);

        Listing memory listing = listings[nft][tokenId];
        if (listing.seller == address(0)) revert ListingNotFound();
        if (block.timestamp > listing.deadline) revert ListingExpired();
        if (listing.sellerNonce != sellerListingNonce[listing.seller]) revert StaleListing();
        if (msg.sender == listing.seller) revert CannotBuyOwnItem();
        if (listing.price > maxPrice) revert PriceExceedsMax(listing.price, maxPrice);
        if (msg.value != listing.price) revert IncorrectPayment(listing.price, msg.value);

        if (listing.hasTransferNonce) {
            (bool okNonce, uint256 currentNonce) = _safeTokenTransferNonce(nft, tokenId);
            if (!okNonce || currentNonce != listing.transferNonce) revert StaleListing();
        }

        if (IERC721(nft).ownerOf(tokenId) != listing.seller) {
            revert StaleListing();
        }

        // Effects before interactions
        delete listings[nft][tokenId];

        // Transfer NFT first
        IERC721(nft).safeTransferFrom(listing.seller, msg.sender, tokenId);

        // Distribute proceeds safely with seller minProceeds protection
        (uint256 marketplaceFee, uint256 royaltyAmount, address royaltyReceiver) = _distributeProceeds(
            nft,
            tokenId,
            listing.seller,
            listing.price,
            listing.minProceeds
        );

        emit ItemSold(
            nft,
            tokenId,
            listing.seller,
            msg.sender,
            listing.price,
            marketplaceFee,
            royaltyAmount,
            royaltyReceiver
        );
    }

    // -------------------------------------------------------------------------
    // English Auctions (Escrowed NFT + 5-Min Anti-Snipe + Pull-Based NFT Claim)
    // -------------------------------------------------------------------------

    function createAuction(
        address nft,
        uint256 tokenId,
        uint256 reservePrice,
        uint64 duration
    ) external whenNotPaused nonReentrant returns (uint256 auctionId) {
        _requireAllowedCollection(nft);
        if (reservePrice == 0) revert InvalidPrice();
        if (duration < MIN_AUCTION_DURATION || duration > MAX_AUCTION_DURATION) {
            revert InvalidDuration(duration);
        }
        if (IERC721(nft).ownerOf(tokenId) != msg.sender) revert NotTokenOwner();

        if (listings[nft][tokenId].seller == msg.sender) {
            delete listings[nft][tokenId];
            emit ListingCancelled(nft, tokenId, msg.sender);
        }

        auctionId = nextAuctionId++;
        uint64 startTime = uint64(block.timestamp);
        uint64 endTime = startTime + duration;

        auctions[auctionId] = Auction({
            seller: msg.sender,
            nft: nft,
            tokenId: tokenId,
            reservePrice: reservePrice,
            highestBid: 0,
            highestBidder: address(0),
            startTime: startTime,
            endTime: endTime,
            settled: false,
            cancelled: false,
            nftClaimed: false,
            nftClaimant: address(0)
        });

        IERC721(nft).safeTransferFrom(msg.sender, address(this), tokenId);

        // Verify actual escrow custody after transfer to prevent ghost auctions (E3)
        (bool okOwner, address currentOwner) = _safeOwnerOf(nft, tokenId);
        if (!okOwner || currentOwner != address(this)) revert EscrowTransferFailed();

        emit AuctionCreated(auctionId, nft, tokenId, msg.sender, reservePrice, startTime, endTime);
    }

    function placeBid(uint256 auctionId) external payable whenNotPaused nonReentrant {
        Auction storage auction = auctions[auctionId];
        if (auction.seller == address(0)) revert AuctionNotFound();
        if (auction.settled || auction.cancelled) revert AuctionNotActive();
        if (block.timestamp >= auction.endTime) revert AuctionEnded();
        if (msg.sender == auction.seller) revert SellerCannotBid();

        _requireAllowedCollection(auction.nft);

        // Verify NFT is still held in marketplace escrow (L10)
        if (IERC721(auction.nft).ownerOf(auction.tokenId) != address(this)) {
            revert AuctionEscrowMissing();
        }

        uint256 minRequired;
        if (auction.highestBidder == address(0)) {
            minRequired = auction.reservePrice;
        } else {
            uint256 increment = (auction.highestBid * minBidIncrementBps) / BPS_DENOMINATOR;
            if (increment == 0) increment = 1;
            minRequired = auction.highestBid + increment;
        }

        if (msg.value < minRequired) {
            revert BidTooLow(minRequired, msg.value);
        }

        address prevBidder = auction.highestBidder;
        uint256 prevBid = auction.highestBid;

        auction.highestBidder = msg.sender;
        auction.highestBid = msg.value;

        // 5-minute anti-snipe extension
        if (auction.endTime - uint64(block.timestamp) < ANTI_SNIPE_WINDOW) {
            auction.endTime = uint64(block.timestamp) + ANTI_SNIPE_WINDOW;
            emit AuctionExtended(auctionId, auction.endTime);
        }

        emit BidPlaced(auctionId, msg.sender, msg.value, auction.endTime);

        if (prevBidder != address(0) && prevBid > 0) {
            _safeSendOrCredit(prevBidder, prevBid);
        }
    }

    /**
     * @notice Settle an ended English auction. Distributes QOMX proceeds safely and records the NFT claimant
     *         (pull pattern) so a malicious winner contract can NEVER brick settlement via onERC721Received.
     */
    function settleAuction(uint256 auctionId) external nonReentrant {
        Auction storage auction = auctions[auctionId];
        if (auction.seller == address(0)) revert AuctionNotFound();
        if (auction.settled || auction.cancelled) revert AuctionNotActive();
        if (block.timestamp < auction.endTime) revert AuctionNotEnded();

        auction.settled = true;

        // Verify NFT is still held in marketplace escrow BEFORE paying out seller/treasury/royalty (N1)
        (bool okOwner, address currentOwner) = _safeOwnerOf(auction.nft, auction.tokenId);
        bool inEscrow = okOwner && currentOwner == address(this);

        if (!inEscrow) {
            auction.nftClaimed = true;
            if (auction.highestBidder != address(0) && auction.highestBid > 0) {
                pendingWithdrawals[auction.highestBidder] += auction.highestBid;
                emit WithdrawalCredited(auction.highestBidder, auction.highestBid);
            }
            emit AuctionSettledEscrowMissing(auctionId, auction.highestBidder, auction.highestBid);
            return;
        }

        if (auction.highestBidder == address(0)) {
            auction.nftClaimant = auction.seller;
            emit AuctionSettled(auctionId, address(0), 0, auction.seller);
        } else {
            auction.nftClaimant = auction.highestBidder;
            _distributeProceeds(auction.nft, auction.tokenId, auction.seller, auction.highestBid, 0);
            emit AuctionSettled(
                auctionId,
                auction.highestBidder,
                auction.highestBid,
                auction.highestBidder
            );
        }
    }

    /**
     * @notice Pull/claim the escrowed NFT after auction settlement (safeTransferFrom to any chosen recipient).
     * @dev Callable even when paused so escrowed NFTs are never trapped.
     */
    function claimAuctionNFT(uint256 auctionId, address recipient) external nonReentrant {
        if (recipient == address(0)) revert ZeroAddress();
        if (recipient == address(this)) revert InvalidRecipient();
        Auction storage auction = auctions[auctionId];
        if (auction.seller == address(0)) revert AuctionNotFound();
        if (!auction.settled) revert AuctionNotSettled();
        if (auction.nftClaimed) revert AuctionNFTAlreadyClaimed();
        if (msg.sender != auction.nftClaimant) revert NotAuctionClaimant();

        auction.nftClaimed = true;
        IERC721(auction.nft).safeTransferFrom(address(this), recipient, auction.tokenId);

        emit AuctionNFTClaimed(auctionId, msg.sender, recipient);
    }

    /**
     * @notice Fallback pull/claim using transferFrom (for contract winners that cannot implement IERC721Receiver).
     */
    function claimAuctionNFTUnsafe(uint256 auctionId, address recipient) external nonReentrant {
        if (recipient == address(0)) revert ZeroAddress();
        if (recipient == address(this)) revert InvalidRecipient();
        Auction storage auction = auctions[auctionId];
        if (auction.seller == address(0)) revert AuctionNotFound();
        if (!auction.settled) revert AuctionNotSettled();
        if (auction.nftClaimed) revert AuctionNFTAlreadyClaimed();
        if (msg.sender != auction.nftClaimant) revert NotAuctionClaimant();

        auction.nftClaimed = true;
        IERC721(auction.nft).transferFrom(address(this), recipient, auction.tokenId);

        emit AuctionNFTClaimed(auctionId, msg.sender, recipient);
    }

    /**
     * @notice Cancel an auction before any bids have been placed. Returns escrowed NFT to seller.
     */
    function cancelAuction(uint256 auctionId) external nonReentrant {
        Auction storage auction = auctions[auctionId];
        if (auction.seller == address(0)) revert AuctionNotFound();
        if (msg.sender != auction.seller) revert NotAuctionSeller();
        if (auction.settled || auction.cancelled) revert AuctionNotActive();
        if (auction.highestBidder != address(0)) revert AuctionHasBids();

        auction.cancelled = true;
        auction.nftClaimed = true;
        IERC721(auction.nft).transferFrom(address(this), auction.seller, auction.tokenId);

        emit AuctionCancelled(auctionId);
    }

    // -------------------------------------------------------------------------
    // Offers (Escrowed QOMX)
    // -------------------------------------------------------------------------

    function makeOffer(
        address nft,
        uint256 tokenId,
        uint64 expiration
    ) external payable whenNotPaused nonReentrant returns (uint256 offerId) {
        _requireAllowedCollection(nft);
        if (msg.value == 0) revert InvalidPrice();
        if (expiration <= block.timestamp) revert InvalidExpiration();

        // Verify token currently exists (L10)
        if (IERC721(nft).ownerOf(tokenId) == address(0)) revert NotTokenOwner();

        offerId = nextOfferId++;
        offers[offerId] = Offer({
            buyer: msg.sender,
            nft: nft,
            tokenId: tokenId,
            amount: msg.value,
            expiration: expiration,
            active: true
        });

        emit OfferCreated(offerId, nft, tokenId, msg.sender, msg.value, expiration);
    }

    function cancelOffer(uint256 offerId) external nonReentrant {
        Offer storage offer = offers[offerId];
        if (!offer.active) revert OfferNotActive();
        if (msg.sender != offer.buyer) revert NotOfferBuyer();

        uint256 amount = offer.amount;
        offer.active = false;

        emit OfferCancelled(offerId);
        _safeSendOrCredit(msg.sender, amount);
    }

    /**
     * @notice Accept an active, unexpired offer as the current NFT owner, with minProceeds royalty protection.
     */
    function acceptOffer(
        uint256 offerId,
        uint256 minProceeds
    ) external whenNotPaused nonReentrant {
        Offer storage offer = offers[offerId];
        if (!offer.active) revert OfferNotActive();
        if (block.timestamp > offer.expiration) revert OfferExpired();
        if (msg.sender == offer.buyer) revert CannotAcceptOwnOffer();

        _requireAllowedCollection(offer.nft);

        if (IERC721(offer.nft).ownerOf(offer.tokenId) != msg.sender) {
            revert NotTokenOwner();
        }

        offer.active = false;

        if (listings[offer.nft][offer.tokenId].seller == msg.sender) {
            delete listings[offer.nft][offer.tokenId];
            emit ListingCancelled(offer.nft, offer.tokenId, msg.sender);
        }

        IERC721(offer.nft).safeTransferFrom(msg.sender, offer.buyer, offer.tokenId);
        _distributeProceeds(offer.nft, offer.tokenId, msg.sender, offer.amount, minProceeds);

        emit OfferAccepted(offerId, offer.nft, offer.tokenId, msg.sender, offer.buyer, offer.amount);
    }

    // -------------------------------------------------------------------------
    // Pull-Payment Withdrawal
    // -------------------------------------------------------------------------

    function withdraw() external nonReentrant {
        uint256 amount = pendingWithdrawals[msg.sender];
        if (amount == 0) revert NothingToWithdraw();

        pendingWithdrawals[msg.sender] = 0;

        (bool ok, ) = payable(msg.sender).call{value: amount}("");
        if (!ok) revert WithdrawFailed();

        emit Withdrawn(msg.sender, amount);
    }

    // -------------------------------------------------------------------------
    // Admin Functions (Owner Only)
    // -------------------------------------------------------------------------

    function setListingFee(uint256 newListingFee) external onlyOwner {
        if (newListingFee > MAX_LISTING_FEE) {
            revert ListingFeeTooHigh(newListingFee, MAX_LISTING_FEE);
        }
        uint256 old = listingFee;
        listingFee = newListingFee;
        emit ListingFeeUpdated(old, newListingFee);
    }

    function setMinBidIncrementBps(uint96 newBps) external onlyOwner {
        if (newBps == 0 || newBps > MAX_MIN_BID_INCREMENT_BPS) {
            revert InvalidBidIncrementBps(newBps);
        }
        uint96 old = minBidIncrementBps;
        minBidIncrementBps = newBps;
        emit MinBidIncrementUpdated(old, newBps);
    }

    function setTreasury(address newTreasury) external onlyOwner {
        if (newTreasury == address(0)) revert ZeroAddress();
        address old = treasury;
        treasury = newTreasury;
        emit TreasuryUpdated(old, newTreasury);
    }

    function setCollectionFactory(address newFactory) external onlyOwner {
        if (newFactory == address(0)) revert ZeroAddress();
        if (newFactory.code.length == 0) revert NotAContract(newFactory);
        address old = collectionFactory;
        collectionFactory = newFactory;
        emit CollectionFactoryUpdated(old, newFactory);
    }

    function setNameRegistry(address newRegistry) external onlyOwner {
        if (newRegistry == address(0)) revert ZeroAddress();
        if (newRegistry.code.length == 0) revert NotAContract(newRegistry);
        address old = nameRegistry;
        nameRegistry = newRegistry;
        emit NameRegistryUpdated(old, newRegistry);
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
    // ERC-721 Receiver Hook
    // -------------------------------------------------------------------------

    function onERC721Received(
        address operator,
        address,
        uint256,
        bytes calldata
    ) external view override returns (bytes4) {
        if (operator != address(this)) revert UnsolicitedERC721Transfer();
        return IERC721Receiver.onERC721Received.selector;
    }

    // -------------------------------------------------------------------------
    // Internal Helpers (Bounded Gas + Bounded Returndata Staticcalls)
    // -------------------------------------------------------------------------

    function _requireAllowedCollection(address nft) internal view {
        if (!isAllowedCollection(nft)) revert CollectionNotAllowed(nft);
    }

    function _distributeProceeds(
        address nft,
        uint256 tokenId,
        address seller,
        uint256 salePrice,
        uint256 minProceeds
    )
        internal
        returns (uint256 marketplaceFee, uint256 royaltyAmount, address royaltyReceiver)
    {
        marketplaceFee = (salePrice * MARKETPLACE_FEE_BPS) / BPS_DENOMINATOR;

        if (ERC165Checker.supportsInterface(nft, type(IERC2981).interfaceId)) {
            (bool ok, address receiver, uint256 amount) = _safeRoyaltyInfo(nft, tokenId, salePrice);
            if (ok && receiver != address(0) && amount > 0) {
                uint256 maxRoyalty = (salePrice * MAX_ROYALTY_BPS) / BPS_DENOMINATOR;
                royaltyAmount = amount > maxRoyalty ? maxRoyalty : amount;
                royaltyReceiver = receiver;
            }
        }

        uint256 sellerProceeds = salePrice - marketplaceFee - royaltyAmount;
        if (sellerProceeds < minProceeds) {
            revert ProceedsBelowMinimum(sellerProceeds, minProceeds);
        }

        if (marketplaceFee > 0) {
            _safeSendOrCredit(treasury, marketplaceFee);
        }
        if (royaltyAmount > 0 && royaltyReceiver != address(0)) {
            _safeSendOrCredit(royaltyReceiver, royaltyAmount);
        }
        if (sellerProceeds > 0) {
            _safeSendOrCredit(seller, sellerProceeds);
        }
    }

    /**
     * @dev Gas-bounded (30,000 gas) and returndata-bounded (64 bytes max) staticcall to royaltyInfo(uint256,uint256).
     *      Completely prevents returnbomb and gas-griefing attacks from malicious external NFTs.
     */
    function _safeRoyaltyInfo(
        address nft,
        uint256 tokenId,
        uint256 salePrice
    ) internal view returns (bool ok, address receiver, uint256 amount) {
        bytes4 sel = SELECTOR_ROYALTY_INFO;
        assembly {
            let ptr := mload(0x40)
            mstore(ptr, sel)
            mstore(add(ptr, 4), tokenId)
            mstore(add(ptr, 36), salePrice)
            let outPtr := add(ptr, 68)
            let success := staticcall(EXTERNAL_STATICCALL_GAS, nft, ptr, 68, outPtr, 64)
            if and(success, iszero(lt(returndatasize(), 64))) {
                let rawAddr := mload(outPtr)
                if iszero(shr(160, rawAddr)) {
                    ok := 1
                    receiver := rawAddr
                    amount := mload(add(outPtr, 32))
                }
            }
        }
    }

    /**
     * @dev Gas-bounded (30,000 gas) and returndata-bounded (32 bytes max) staticcall to tokenTransferNonce(uint256).
     */
    function _safeTokenTransferNonce(
        address nft,
        uint256 tokenId
    ) internal view returns (bool supported, uint256 nonce) {
        bytes4 sel = SELECTOR_TRANSFER_NONCE;
        assembly {
            let ptr := mload(0x40)
            mstore(ptr, sel)
            mstore(add(ptr, 4), tokenId)
            let outPtr := add(ptr, 36)
            let success := staticcall(EXTERNAL_STATICCALL_GAS, nft, ptr, 36, outPtr, 32)
            if and(success, iszero(lt(returndatasize(), 32))) {
                supported := 1
                nonce := mload(outPtr)
            }
        }
    }

    /**
     * @dev Gas-bounded (30,000 gas) and returndata-bounded (32 bytes max) staticcall to ownerOf(uint256).
     */
    function _safeOwnerOf(
        address nft,
        uint256 tokenId
    ) internal view returns (bool ok, address tokenOwner) {
        bytes4 sel = SELECTOR_OWNER_OF;
        assembly {
            let ptr := mload(0x40)
            mstore(ptr, sel)
            mstore(add(ptr, 4), tokenId)
            let outPtr := add(ptr, 36)
            let success := staticcall(EXTERNAL_STATICCALL_GAS, nft, ptr, 36, outPtr, 32)
            if and(success, iszero(lt(returndatasize(), 32))) {
                let rawAddr := mload(outPtr)
                if iszero(shr(160, rawAddr)) {
                    ok := 1
                    tokenOwner := rawAddr
                }
            }
        }
    }

    function _safeSendOrCredit(address recipient, uint256 amount) internal {
        (bool ok, ) = payable(recipient).call{value: amount, gas: TRANSFER_GAS_LIMIT}("");
        if (!ok) {
            pendingWithdrawals[recipient] += amount;
            emit WithdrawalCredited(recipient, amount);
        }
    }
}
