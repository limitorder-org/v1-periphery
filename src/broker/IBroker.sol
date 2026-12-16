// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Limitorder Technology Pte. Ltd.
pragma solidity 0.8.38;

import {IClone} from "../interfaces/IClone.sol";
import {MarketWord} from "olobook/src/interfaces/MarketWord.sol";

/// @notice Where a claim or a cancel leaves the amounts that operation released.
/// @dev One value for a standalone claim or cancel, and one value for every claim and cancel in a bulk.
///      There is no per-item destination. Internal keeps the release in the Broker-keyed book account.
///      OwnerWallet sends only that release to the Broker's owner (fixed in the clone's code).
enum Settlement {
    Internal,
    OwnerWallet
}

/// @notice The kind of a book operation in a bulk's op stream (`runBulk`): bits 0-6 of its header byte. Settlement is not
/// a field of the operation. `Stream` is the book's own multicall data, its pool ops and takes run as one book call.
/// `Flip` is a Flip to Make pair's flip, just in time for the take after it (a FlipStrategy's `flip`, anyone's call).
enum OpKind {
    Place,
    Modify,
    Cancel,
    Claim,
    Take,
    TakeAndRest,
    Batch,
    Stream,
    Flip
}

/// @notice One delegate seated during factory initialization, until `expiry` (a unix time after the block's).
/// `actions == 0` selects every action bit (BrokerDelegates' ACT_*), here only: `addDelegate` and `updateDelegate` take
/// the bits as given (63 is every one; 0 reverts `BadActions`). `allMarkets` is the caller's choice; the product
/// default is true.
struct DelegateInit {
    address who;
    uint64 expiry;
    bool allMarkets;
    uint16 actions;
}

/// @title Broker
/// @notice Account id, permissions, and typed execution against one OloBook. Trading tokens sit in the owner wallet or
/// in the book account keyed by this contract. This contract is not a trading balance.
/// @dev Funding: the clone's book account pays first, and what it lacks comes from the owner's wallet straight into the
/// book, by the book's callback (CALLBACK with AUTO), for every operation that pays (a place's escrow, a modify's
/// increase, a take's input, a batch's escrow). Each operation's own words bound what it pays; the account covers what
/// it can. The owner's ERC-20 allowance to the clone is the one bound on what comes from the wallet, the owner's own
/// calls and every delegate's alike: an allowance of 0 keeps every operation to the account, and the clone keeps no cap
/// of its own. The owner is fixed at the clone's creation, in its code
/// (FixedOwnerClone): a new owner means a new clone.
interface IBroker is IClone {
    error ZeroAmount();
    /// `depositToBook` of a token the book has not registered, of 0, or of 2^128 or more: the book's errors (the same
    /// selectors), raised by the clone. The last is the clone's own bound, the DEPOSIT op's 128 bits: the book's
    /// accounts hold up to 2^255 - 1, so a larger deposit goes in parts.
    error UnknownToken();
    error ZeroSize();
    error AmountOverflow();
    error NotAuthorized();
    error Paused();
    /// A relayed bulk past its signed deadline.
    error Expired();
    /// A delegate's call past its seat's expiry.
    error DelegateExpired();
    error ActionDenied();
    error MarketDenied();
    error BadDelegate();
    error AlreadyActive();
    error DelegateCap();
    error NotActive();
    error BadExpiry();
    error BadActions();
    error AllMarketsOn();
    error AllowanceShort();
    error WalletShort();
    /// A token call failed, returned false, or a token did not answer a balance read.
    error TokenCallFailed();
    error SettleFlagRejected();
    error BadFlags();
    error BadBatchKind();
    error BulkTooLarge();
    error EmptyBulk();
    /// An op stream with a header byte of no kind, a first operation that names no key, or an operation cut short.
    error BadOps();
    /// A `Stream` operation the clone refuses before the book reads it: no op, an op cut short or of a code other than
    /// the book's PLACE, CANCEL, CLAIM, MODIFY and TAKE (a DEPOSIT or a WITHDRAW included), an op naming a market past
    /// the header, or a CANCEL or CLAIM under OwnerWallet (the book's multicall releases into the account alone).
    error BadStreamOp();
    /// A `Flip` operation no take follows in its bulk, one whose entry lies outside its take's list (a pool entry's 8
    /// bytes), one naming a take past the stream's TAKE ops, or one naming the book as its strategy.
    error BadFlip();
    error BadSignature();
    error BadGeneration();
    error BadNonce();

    event Initialized(address indexed owner);
    event PausedSet(bool paused);
    /// @notice A seat for `who`, as it starts (by `addDelegate` or factory initialization). `seat` packs its expiry
    /// (bits 0-63), its generation (bits 64-127), its action bits (bits 128-143; a `DelegateInit`'s 0 is logged as
    /// every action) and allMarkets (bit 144). One word rather than four: every seat the factory writes logs one, and
    /// a log's data costs 8 gas a byte.
    event DelegateAdded(address indexed who, uint256 seat);
    event DelegateUpdated(address indexed who, bool allMarkets, uint16 actions, uint64 expiry);
    event DelegateRetired(address indexed who, uint64 generation);
    event MarketPermission(address indexed who, uint64 indexed generation, uint32 indexed marketId, bool allowed);
    /// @notice A delegate's pull from the owner's wallet (`actor` the delegate, or a relayed bulk's delegate signer). The
    /// owner's own pulls log nothing here: the token's Transfer from the owner to the book records them.
    event Deposited(address indexed actor, address indexed token, uint256 amount);
    event Withdrew(address indexed owner, address indexed token, uint256 amount);
    event Rescued(address indexed owner, address indexed token, uint256 amount);
    event NoncesInvalidated(address indexed signer, uint256 next);

    // ----------------------------------------------------------- identity

    function book() external view returns (address);

    function paused() external view returns (bool);

    // ------------------------------------------------------------ owner

    /// @notice Pauses (or resumes) every delegate; the owner's own calls run either way. The pause is copied into each
    /// seated delegate's seat, which a delegate's call reads anyway, so a delegate never reads the shared word; a
    /// delegate seated later takes the pause as it stands. The call writes one seat per seated delegate (at most ten).
    function setPaused(bool next) external;

    /// @notice Seats `who` with the scope given, as `updateDelegate` writes it: `actions` (ACT_* bits, not 0), every
    /// market if `allMarkets` or else only those `allowMarket` names, until `expiry` (a unix time after the block's).
    /// A seat without `allMarkets` runs nothing until a market is allowed: seat it so, then allow its markets, and no
    /// transaction in between leaves it wider than meant.
    function addDelegate(address who, bool allMarkets, uint16 actions, uint64 expiry) external;

    /// @notice Rewrites `who`'s scope and expiry in the same generation: its allowlist stays, and so do the
    /// bulks it signed, so a renewal of an expired seat resumes the ones whose deadline is ahead and whose nonce is
    /// unused. To end them, revoke the seat (a later seating is a new generation) or have the signer
    /// `invalidateNonces`.
    function updateDelegate(address who, bool allMarkets, uint16 actions, uint64 expiry) external;

    function allowMarket(address who, uint32 marketId, bool allowed) external;

    /// @notice Retires `who`'s seat, expired or not. What was written for its generation (a market allowlist, a
    /// signature) never applies again: a later seating is a new generation.
    function revokeDelegate(address who) external;

    function depositToBook(address token, uint256 amount) external;

    /// @notice Pays `amount` of the clone's book account of `token` to the owner. `type(uint256).max` is the whole
    /// balance, read when the call runs (nothing to pay: no call of the book and no event), so a series that empties
    /// the clone (`ownerSeries`) needs no balance read before it is signed.
    function withdraw(address token, uint256 amount) external;

    /// @notice Pays `amount` of `token` held at the clone's own address (sent to it by mistake: the clone's trading never
    /// holds a token) to the owner. `type(uint256).max` is the whole balance, read when the call runs (none: no
    /// transfer, no event).
    function rescueToken(address token, uint256 amount) external;

    // ---------------------------------------------------------- trading

    /// @notice `k` is the market key. `place` rests in the book's current version. The escrow the book account lacks
    /// is pulled from the owner's wallet.
    function place(MarketWord k, uint256 params) external returns (uint256 orderId, uint256 stored);

    /// @notice The book's `modify` (a new tick or size for an order of the clone's), named for its selector: the
    /// dispatcher compares selectors in ascending order, and `amend` sorts among the trading entries, before the admin
    /// ones. `params` carries the version tag in bits 206-255, as the book does. With AUTO, an increase the book account
    /// lacks is pulled from the owner's wallet.
    function amend(MarketWord k, uint256 params) external returns (uint256 stored);

    function cancel(MarketWord k, uint256 params, Settlement settlement) external;

    function claim(MarketWord k, uint256 params, Settlement settlement) external returns (uint256 proceeds);

    /// @notice `claim(k, claimParams, Settlement.Internal)` then `place(k, placeParams)`, in one call: the fills into the
    /// clone's book account, then an order, each checked as its own entry checks it (the caller's CLAIM and PLACE
    /// actions, the market, the flags). A FlipStrategy's flip, which rests the opposite of the order it claims.
    function claimToPlace(MarketWord k, uint256 claimParams, uint256 placeParams)
        external
        returns (uint256 orderId, uint256 stored);

    /// @notice `claim(k, claimParams, Settlement.Internal)` then `amend(k, modifyParams)`, in one call: the fills into the
    /// clone's book account, then a modify, each checked as its own entry checks it (the caller's CLAIM and MODIFY
    /// actions, the market, the flags). A FlipStrategy's flip, which grows the opposite of the order it claims.
    function claimToAmendRest(MarketWord k, uint256 claimParams, uint256 modifyParams) external returns (uint256 stored);

    /// @notice The input the book account lacks is pulled from the owner's wallet. What the take pays is bounded by its
    /// own words: its amount, and the orders and ticks its list names.
    function take(MarketWord k, bytes calldata list, uint256 params)
        external
        returns (uint256 baseAmount, uint256 quoteAmount);

    function takeThenRest(MarketWord k, bytes calldata list, uint256 params)
        external
        returns (uint256 baseAmount, uint256 quoteAmount, uint256 rested, uint256 restOrderId);

    function manageBatch(MarketWord k, uint256 params, uint256[2] calldata amountWords, Settlement settlement) external;

    /// @notice The caller's own bulk: 1 to 64 operations, all or nothing, each checked as the same single call. `ops` is
    /// the op stream: each operation's bytes right after the one before, unpadded:
    /// - a header byte: the operation's `OpKind` in bits 0-6 (a value above `Stream` is BadOps), and bit 7, SAME_KEY,
    ///   set when the operation's market key is the operation before's;
    /// - the market key K (C with its tag bits clear; a full C is the book's `UnknownMarket`), 32 bytes, unless
    ///   SAME_KEY (the first operation's SAME_KEY is BadOps);
    /// - the params word, 32 bytes;
    /// - a `Batch`'s two amount words, 32 bytes each;
    /// - a `Take`'s or a `TakeAndRest`'s list: its length in 3 bytes, then its bytes.
    /// A stream that ends inside an operation reverts. A place is 65 bytes, 33 on the key before (the ABI's array of
    /// structs spent 256). The name's selector sorts where `bulk`'s did: no other entry's dispatch moves.
    ///
    /// A `Stream` operation is the header byte (bit 7, which names no key here, is AUTO: the account first, then the
    /// owner's wallet, as a single operation's AUTO), its length in 3 bytes, then the book's `multicall` data as the book
    /// reads it: a header of market words (a word of 0 is the new key under `listOpenAndRun`) and its PLACE, CANCEL,
    /// CLAIM, MODIFY and TAKE ops (TAKE ops first: a take, or a `takeThenRest` with REST). The book runs them in one call
    /// under one lock and settles one net amount a token, so what a CLAIM or a CANCEL releases pays for a TAKE or a PLACE
    /// in the same stream, and the wallet is asked once a token for what the account lacks. Each op needs the action its
    /// own entry needs, on its header market (a delegate's markets and actions checked once for the stream); each counts
    /// toward the 64 operations. It names no key: SAME_KEY after it is the key of the last operation that named one. A
    /// DEPOSIT or WITHDRAW op, and a CANCEL or CLAIM under OwnerWallet, are BadStreamOp. It returns nothing: the book logs
    /// each take's Take event and the stream's Ops event, the PLACE ops' landed positions in it.
    ///
    /// A `Flip` operation is 68 bytes: the header byte (bit 7 clear; set is BadOps), then the strategy (20 bytes), the
    /// market's current C (32), the pair's id (4), the pair's version tag (7: its C's bits 174-223, 0 for C's own
    /// version), the probes (1), the take (1) and the entry (2). The clone calls `flip(c, id | tag << 206, 0, probes)` on
    /// the strategy (a FlipStrategy's anyone's call: a filled Flip to Make leg's fills claimed into its own clone's book
    /// account and added to the pair's other leg, which rests or grows), as OloRouter's FLIPS hop does, at once. The
    /// next take of the bulk (a `Take`, a `TakeAndRest` or a `Stream`) takes it up: when the flip's return names a
    /// position on the side that take takes (REST_KNOWN, bit 32 | REST_BID, bit 33 for a bid | the position; a sell takes
    /// bids, a buy asks), it is written into the first 4 bytes of the pool entry at byte `entry` of that take's list
    /// (for a `Stream`, of its TAKE op number `take`, 0 the first; a typed take is take 0), so the take reaches the leg
    /// wherever the book rested it. A flip that reverts, returns short data or names anything else is skipped: its entry
    /// keeps the position the caller named, and the take's own words bound what it fills. An entry of 0xffff writes
    /// nothing. A Flip needs no action bit of its own (anyone may flip) and makes the take after it no wider: that take
    /// is checked as it always is, and a Flip no take follows is BadFlip, as is an entry outside its take's list, a take
    /// past the stream's TAKE ops, and the book named as the strategy. Each counts toward the 64 operations and names no
    /// key (SAME_KEY after it is the key of the last operation that named one). The flip runs under this clone's lock: a
    /// strategy that calls this clone back is Locked, so a flip of this clone's own pair is skipped.
    function runBulk(Settlement settlement, bytes calldata ops) external;

    /// @notice The owner's own calls on this clone, in order, in one transaction: each is `abi.encodeCall` of an entry
    /// here (`addDelegate`, `allowMarket`, `depositToBook`, `withdraw`, `runBulk`, ...), run as the
    /// owner's direct call with its own checks; the first that reverts reverts the whole with its reason. Not the book's
    /// multicall (a bulk's `Stream` operation is). Sends no value: a listing with a fee is `listOpenAndRun` itself.
    function ownerSeries(bytes[] calldata calls) external;

    /// @notice The owner lists an open market (`listMarketQuote`, `msg.value` the listing fee) and runs `ops` on its key
    /// as its own bulk (`runBulk`'s stream): every typed operation runs on the new key, any key in the stream ignored,
    /// so every operation may set SAME_KEY, the first too. A `Stream` operation's header words that are 0 are the new
    /// key; one that is not 0 names its own market, as in `runBulk`. A failing op reverts the listing.
    function listOpenAndRun(
        address base,
        address quote,
        uint24 feePpm,
        uint8 sigFigs,
        uint96 minQuote,
        uint16 positionsToWarm,
        bytes calldata ops,
        Settlement settlement
    ) external payable returns (uint32 marketId, MarketWord k);

    /// @notice Runs a bulk signed by the owner (generation 0) or a delegate (its current generation), at the
    /// signer's next nonce, until `deadline` (Expired after it). Each operation is checked as the signer's own. A
    /// delegate's expired seat pauses its bulks and a renewal resumes them (`updateDelegate`). The signed `ops` is a
    /// hash: a signer builds and checks the operations itself, never signing an `ops` value it was handed. `ops` is
    /// `runBulk`'s stream. The parameters' order puts the selector where it was: no other entry's dispatch moves.
    function relayBulk(
        Settlement settlement,
        bytes calldata ops,
        uint64 generation,
        uint64 deadline,
        uint256 nonce,
        bytes calldata signature
    ) external;

    /// @notice Moves the caller's own relay nonce forward to `next` (BadNonce unless it is above the current one and at
    /// most 2^64 - 1), so no bulk the caller signed with a lower nonce can be relayed any more. A signer's way to cancel
    /// a signed bulk it has handed out; it changes no other signer's nonce. At 2^64 - 1 the caller relays nothing more.
    function invalidateNonces(uint256 next) external;

    // ------------------------------------------------------------ views

    function delegateOf(address who)
        external
        view
        returns (uint64 expiry, uint64 generation, uint16 actions, uint8 index, bool active, bool allMarkets);

    /// @notice The seated delegates, at most ten (their count is this array's length).
    function activeDelegates() external view returns (address[] memory);

    function marketAllowed(address who, uint64 generation, uint32 marketId) external view returns (bool);

    /// @notice The next nonce a relayed bulk signed by `signer` must carry: 64 bits, though the signed struct types it
    /// `uint256`. At 2^64 - 1, the last value, no bulk of `signer`'s relays.
    function signedNonce(address signer) external view returns (uint256);

    /// @notice The EIP-712 domain a relayed bulk is signed under: name `Broker`, version `1`, this chain, this clone.
    /// The signer signs `Bulk(uint8 settlement,bytes ops,uint64 generation,uint256 nonce,uint64 deadline)`, `ops` the
    /// op stream as relayed (`runBulk`), which EIP-712 hashes as `keccak256(ops)` (BrokerSigned).
    function domainSeparator() external view returns (bytes32);
}

/// @notice A clone's factory-only setup. Called once, by the factory, before any other caller can act.
interface IBrokerInit {
    /// @notice Seats `delegates` (none for a bare clone) for the owner the factory wrote into the clone's code. Does not
    /// approve tokens: the owner's ERC-20 allowance to the clone is a prior transaction.
    function initialize(address owner_, DelegateInit[] calldata delegates) external;
}
