// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Limitorder Technology Pte. Ltd.
pragma solidity 0.8.38;

import {Vm} from "forge-std/Vm.sol";
import {IOloBook} from "olobook/src/interfaces/IOloBook.sol";
import {MarketWord} from "olobook/src/types/Market.sol";

/// docs/OLO_INDEXING.md 5 as code: an indexer that rebuilds OloBook from its logs alone, applied in log order (5.2),
/// and then compares what it rebuilt with the chain (`_ixVerify`). A market is its key K, fixed at its listing, and its
/// versions (1.1): each version's C is its MarketListed's (version 1) or its MarketConfigSet's, kept under its market
/// key (id << 16 | version, C's top 48 bits), which every maker event, Take, PoolWarmed and BatchUpdated carries, as the
/// core's test/OloReplay.t.sol keeps them; positions are keyed by (market key, pos) and batch slots by (market key,
/// maker, slot), so each version has its own (1.4, 1.5). The compare: every position word it saw (`orderWord` and the
/// raw slot of 1.4, under its version's C), both words of every batch slot (`batchOf` and the raw slots of 1.5), every
/// fee pot (5.5: `balanceOf(tokenId, address(0))` and its account word), the native listing fees (5.2: at most the
/// book's ETH balance, which also holds any native currency forced in, by no log), the token registry (1.3), each
/// market's current C (`configOf` and the registry word at slot 10 + id), its
/// listing word holding its id, `makerShareOf` of its K and of every version's C (2), the global share and fee floor
/// and every pair's defaults (`pairDefaultsOf` and the raw words of 2), and the book's settings, the listing fee among
/// them; with a router (`_ixSetRouter`), its logs (4.5: it has no owner; its book account is read from the chain, as
/// every account is, 5.2). Besides the state it keeps each order's history (5.3: every incarnation of a position and
/// of a batch slot's index, amounts in base wei), each order's queue ordinal (7), and what each transaction moves for
/// each actor (5.4 and 1.2 with the rounding of 5.6: a maker's escrow, refunds and what a settle or claim owes it, a
/// taker's side of a take, withdrawals and fee collections, a router sweep's wallet transfer; not a router swap's,
/// whose payer and recipient no log names: the book pulls the input by the router's callback and pays the output to
/// the recipient, `ixTxRouterTakes` marking such a transaction), summed over an actor's wallet and book accounts, which
/// a caller compares with the chain (`_ixOnTx`). A take's proceeds are counted the taker's: a `takeAndPay` whose `to`
/// is another wallet pays them there, which Take does not name (only the output token's Transfer from the book does,
/// a log this indexer does not read), so its flows are wrong for such a take, and a caller checks none.
/// While applying it checks what the events state about themselves: an order's q and units (1.2),
/// every resting order on a maker tick, worth minQuote and in its market's current version (3), a listing's C (the
/// structural check of 1.1, version 1), one listing per set of listing parameters, its fee at least its floor and its
/// share its pair's or the global, each MarketConfigSet its market's next version of the same key with exactly one of
/// the fee and the share moved, the fee within 10,000 ppm of the version before and at most 1,000,000, the share at most
/// 10,000 (1.1, 1.7: the reference indexer checks the setters' values; the SDK's reducer checks the
/// structure only), the book's birth (its constructor's FeeRecipientSet, then GlobalFeeFloorSet: the replay's first two
/// logs) and each later floor an owner's call moved by at most 10,000 ppm (GlobalFeeFloorSet against the global floor,
/// a pair's floor set or lifted against the floor its listings met), a modify that keeps an order only with fills to
/// pay, Take's count, base, quote and fee against its records priced at the indexer's ticks with the exact sum at the
/// fee of the version its market key names (3, 4.4, 5.6), each record's q against its order's, Claimed's and
/// Cancelled's amounts, Modified's old tick, the order of 4.3 (a Claimed before the Cancelled or Modified of an order
/// with fills), every Ops stream and fills field parsed to its end (4.4) with each header word an op uses a listed
/// market's K (the version current at that log) or one of its versions' C (3.2), each BatchUpdated's two words against
/// 5.2's rule from the words before (the settlement word whole: the rule of 2 for the bases it leaves), and each router
/// sweep's Swept against its own Withdraw (the router's last withdrawal before it; one earlier in the transaction is a
/// route's leftover given back, which needs a swap in the transaction). It reads only the book's logs
/// and the router's: a sentinel's (4.6) are not indexed. It counts the call paths of 4.3 it saw (`ixPath`). Used by
/// test/OloReplayFull.t.sol (recorded logs, call by call) and script/OloDevnet.s.sol `finish` (the devnet's logs
/// by eth_getLogs). A mismatch reverts with what differs.
abstract contract OloIndexer {
    Vm private constant IXVM = Vm(address(uint160(uint256(keccak256("hevm cheat code")))));

    /// The position word's USED bit (2).
    uint256 private constant USED = 1 << 94;
    /// C's tag, bits 174-223 (makerBps, feePpm, version), and its key K, every other bit (1.1).
    uint256 private constant TAG_FIELD = ((1 << 50) - 1) << 174;
    uint256 private constant KEY_MASK = ~TAG_FIELD;
    /// A market's listing parameters within C: the tokens, the spacing, minQuote (bits 0-169), the proprietary bit
    /// (170) and the fee (188-207); no share, version or id (2: the listing word is keyed by them). Bits 171-173 stay
    /// out. An open market's bit 170 is zero, so its word matches the mask that stopped at bit 169.
    uint256 private constant LISTING = ((1 << 171) - 1) | (0xfffff << 188);
    /// The largest taker fee and fee floor, 100% (MarketLib.MAX_FEE_PPM). A version at 100% settles no taker sell
    /// that fills (SellBelowFee).
    uint256 private constant MAX_FEE_PPM = 1_000_000;
    /// C's id field, bits 224-255.
    uint256 private constant ID_FIELD = uint256(type(uint32).max) << 224;
    /// A market key, id << 16 | version: 48 bits.
    uint256 private constant MK_MASK = (1 << 48) - 1;
    /// The pot's amount bits, 0-254 (2).
    uint256 private constant POT_MASK = (1 << 255) - 1;
    /// The market registry's first slot: market id's current C at slot 10 + id. Two mappings (who may list a
    /// proprietary market, and each proprietary market's policy) sit in front of it at this pin (2).
    uint256 private constant MARKETS_SLOT = 10;
    /// The grid (1.2): ticks per decade, the mantissa of step 0, P's exponent offset, the makers' floor, the top tick.
    uint256 private constant PER_DECADE = 900_000;
    uint256 private constant MANTISSA_BASE = 100_000;
    uint256 private constant EXP_OFFSET = 43;
    uint256 internal constant MIN_MAKER_TICK = 3_600_000;
    uint256 internal constant MAX_TICK = 66_599_999;
    /// An order's units are below 2^30 (1.2); with q > 0 at least floor(2^30 / 10).
    uint256 private constant UNITS_LIMIT = 1 << 30;
    uint256 private constant MIN_UNITS_Q = 107_374_182;
    uint256 private constant TICK_MASK = (1 << 26) - 1;
    uint256 private constant AMOUNT_MASK = (1 << 112) - 1;

    bytes32 internal constant MARKET_LISTED = keccak256("MarketListed(uint32,address,address,uint256)");
    bytes32 internal constant PROPRIETARY_LISTED = keccak256("ProprietaryMarketListed(uint32,address,address)");
    bytes32 internal constant PROPRIETARY_LISTER_SET = keccak256("ProprietaryListerSet(address,bool)");
    bytes32 internal constant FLASH = keccak256("Flash(address,address,uint256)");
    bytes32 internal constant MARKET_CONFIG_SET = keccak256("MarketConfigSet(uint32,uint16,uint256)");
    bytes32 internal constant GLOBAL_FEE_FLOOR_SET = keccak256("GlobalFeeFloorSet(uint24)");
    bytes32 internal constant PAIR_FEE_FLOOR_SET = keccak256("PairFeeFloorSet(address,address,uint24)");
    bytes32 internal constant PAIR_FEE_FLOOR_LIFTED = keccak256("PairFeeFloorLifted(address,address)");
    bytes32 internal constant GLOBAL_MAKER_SHARE_SET = keccak256("GlobalMakerShareSet(uint16)");
    bytes32 internal constant PAIR_MAKER_SHARE_SET = keccak256("PairMakerShareSet(address,address,uint16)");
    bytes32 internal constant PAIR_MAKER_SHARE_LIFTED = keccak256("PairMakerShareLifted(address,address)");
    bytes32 internal constant POOL_WARMED = keccak256("PoolWarmed(uint48,uint32,uint256)");
    bytes32 internal constant PLACED = keccak256("Placed(address,uint256)");
    bytes32 internal constant MODIFIED = keccak256("Modified(address,uint256)");
    bytes32 internal constant CANCELLED = keccak256("Cancelled(address,uint256)");
    bytes32 internal constant CLAIMED = keccak256("Claimed(address,uint256,uint256)");
    bytes32 internal constant OPS = keccak256("Ops(address,bytes)");
    bytes32 internal constant TAKE = keccak256("Take(uint48,address,uint256,uint256,uint256,uint256,bytes)");
    bytes32 internal constant BATCH_UPDATED = keccak256("BatchUpdated(address,uint256,uint256,uint256)");
    bytes32 internal constant DEPOSIT = keccak256("Deposit(address,address,uint256)");
    bytes32 internal constant WITHDRAW = keccak256("Withdraw(address,address,address,uint256)");
    bytes32 internal constant FEES_COLLECTED = keccak256("FeesCollected(address,address,uint256)");
    bytes32 internal constant LISTING_FEE_SET = keccak256("ListingFeeSet(uint80)");
    bytes32 internal constant FEE_RECIPIENT_SET = keccak256("FeeRecipientSet(address)");
    bytes32 internal constant OWNER_PROPOSED = keccak256("OwnerProposed(address)");
    bytes32 internal constant OWNER_SET = keccak256("OwnerSet(address)");
    // the router's (4.5)
    bytes32 internal constant SWEPT = keccak256("Swept(address,address,uint256,uint256)");

    // 5.3 statuses. A pool order (one incarnation of a position):
    uint8 internal constant OPEN = 1;
    uint8 internal constant PARTIALLY_FILLED = 2;
    uint8 internal constant FILLED = 3;
    uint8 internal constant CLAIMED_ = 4;
    uint8 internal constant CANCELLED_ = 5;
    // a batch sub-order: OPEN, PARTIALLY_FILLED, FILLED as above, then
    uint8 internal constant SETTLED = 4;
    // (CANCELLED_ 5: ended with nothing ever filled)

    // the slot's words (2): the main word bit 0 zero | USED 1 | sub-order i at 2 + 61 i: tick 0-25 | q 26-30 |
    // open 31-60 | side D_i at 246 + i (1 a bid, 0 while that sub-order is empty) | bits 250-255 zero. There is no
    // slot-wide side: params bit 3 is BadBatch. The settlement word: base i at 30 i | bits 120-254 zero | USED 255.
    uint256 private constant W_USED = 2;
    uint256 private constant BATCH_SIDES = 246;
    uint256 private constant SIDES_MASK = 0xf << 246;
    uint256 private constant SUB_MASK = (1 << 61) - 1;
    uint256 private constant S_USED = 1 << 255;
    uint256 private constant BASE_MASK = (1 << 30) - 1;
    // BatchUpdated's kinds (3)
    uint256 private constant K_POST = 0;
    uint256 private constant K_REPLACE = 1;
    uint256 private constant K_MODIFY = 2;
    uint256 private constant K_CANCEL = 3;
    uint256 private constant K_CLAIM = 4;
    /// BatchUpdated's packed fields (4.2): kind 0-2, acted 8-11, slot 128-143, market key 144-191.
    uint256 private constant BU_FIELDS = 0x7 | (0xf << 8) | (0xffff << 128) | (MK_MASK << 144);

    // ------------------------------------------------------------------ 5.1: state

    /// Per position (market key, pos): open and filled in units of 10^q.
    struct IxPos {
        uint32 tick;
        uint8 q;
        uint32 open;
        uint32 filled;
        bool isBid;
        address owner;
        bool used;
        bool ended;
        uint32 incarnation;
        uint256 queue; // 7: the order's queue ordinal (0: none)
    }

    /// 5.3: one incarnation of a position, (marketId, version, pos, n); amounts in base wei.
    struct IxOrder {
        uint32 tick0;
        uint256 amount0;
        uint256 filledTotal;
        uint256 claimed;
        uint32 mods;
        uint8 status;
    }

    /// Per batch slot (market key, maker, slot) (5.1): its main word and its settlement word, and per index the current
    /// incarnation (5.3, 0: never rested) and the queue ordinal (7; 0: no place), and the BatchUpdated count.
    struct IxSlot {
        uint256 word;
        uint256 set;
        uint32[4] incarnation;
        uint256[4] queue;
        uint256 updates;
    }

    /// 5.3: one incarnation of a batch slot's index, (marketId, version, maker, slot, index, n); amounts in base wei.
    struct IxSubOrder {
        uint32 tick0;
        uint256 amount0;
        uint256 filledTotal;
        uint256 claimed;
        uint32 mods;
        uint8 status;
    }

    /// A market (5.1): its key K (fixed at its listing), its current version (each version's C in `ixC`), its tokens'
    /// addresses and its listing parameters (C at version 1 without its share, version and id).
    struct IxMarket {
        uint256 k;
        uint16 current;
        address base;
        address quote;
        uint256 listing;
    }

    /// A pair's listing defaults (2, 5.1), keyed by the sorted addresses: its fee floor and maker share when set.
    struct IxPair {
        uint24 floor;
        bool floorSet;
        uint16 share;
        bool shareSet;
    }

    /// What a transaction moved for an actor in a token (wallet and book accounts together).
    struct IxFlow {
        address actor;
        uint256 tokenId;
        int256 amount;
    }

    address internal ixBook;
    mapping(uint32 id => IxMarket) internal ixMarket;
    /// Each version's C, under its market key (id << 16 | version).
    mapping(uint256 marketKey => uint256 c) internal ixC;
    /// The markets listed, ids 1 .. ixMarketCount in order (1.1).
    uint32 internal ixMarketCount;
    /// The market of a set of listing parameters: one listing per set (1.1).
    mapping(uint256 params => uint32) internal ixIdOfParams;
    mapping(bytes32 => IxPos) internal ixPos;
    mapping(bytes32 => mapping(uint32 => IxOrder)) internal ixOrders;
    bytes32[] internal ixPosKeys;
    mapping(bytes32 => bool) internal ixPosSeen;
    /// A position's or a slot's market key and position.
    mapping(bytes32 => uint256) internal ixKeyMarket;
    mapping(bytes32 => uint32) internal ixKeyPos;
    mapping(bytes32 => IxSlot) internal ixSlot;
    mapping(bytes32 => mapping(uint256 index => mapping(uint32 n => IxSubOrder))) internal ixSubOrders;
    bytes32[] internal ixBatchKeys;
    mapping(bytes32 => bool) internal ixBatchSeen;
    mapping(bytes32 => address) internal ixKeyMaker;
    mapping(bytes32 => uint16) internal ixKeySlot;
    mapping(uint256 tokenId => uint256) internal ixPot;
    mapping(uint256 tokenId => address) internal ixToken;
    mapping(address => uint256) internal ixTokenId;
    uint256 internal ixTokenCount;
    /// The registry's count when the replay starts (`_ixSeedTokens`): 0 for a book replayed from its deployment.
    uint256 internal ixTokenBase;
    // the book's settings (4): the constructor logs FeeRecipientSet, then GlobalFeeFloorSet, and not its owner, which
    // is seeded (`_ixSeedOwner`); the global share starts at 0, the global floor at the birth's GlobalFeeFloorSet, and
    // the pairs with none set
    uint16 internal ixGlobalShare;
    uint24 internal ixGlobalFloor;
    /// The birth's GlobalFeeFloorSet applied: every later one is setGlobalFeeFloor's.
    bool internal ixBorn;
    mapping(bytes32 pair => IxPair) internal ixPairs;
    address[] internal ixPairTokens; // token0, token1 of each pair a Pair* event named, in order
    mapping(bytes32 pair => bool) internal ixPairSeen;
    address internal ixOwner;
    address internal ixPendingOwner;
    address internal ixFeeRecipient;
    /// The listing fee in force (ListingFeeSet; 0 at construction, unlogged) and the native currency the listings
    /// paid less what collectFees(address(0)) paid out (5.1, 5.2).
    uint256 internal ixListingFee;
    uint256 internal ixNativeFees;
    /// A proprietary listing's ProprietaryMarketListed is still owed (the market id). PoolWarmed may sit between
    /// MarketListed and it; any other book log before it is a bug.
    uint32 internal ixProprietaryPending;
    mapping(uint32 => address) internal ixProprietaryPolicy;
    mapping(address => bool) internal ixProprietaryLister;
    mapping(address => bool) internal ixListerSeen;
    address[] internal ixListers;
    /// Flashes seen. A flash is free: the callback's own logs are the balance changes, and Flash itself moves nothing.
    uint256 internal ixFlashes;

    // the router (4.5), when `_ixSetRouter` named one, and this transaction's
    // withdrawals from its book account (a sweep's, which its Swept accounts for, or a route's leftovers given back)
    address internal ixRouter;
    mapping(address token => int256) internal ixRouterTx;
    address[] internal ixRouterTxTokens;
    /// The router's last withdrawal from its book account in this transaction (token, `to`, amount): a sweep's Swept
    /// follows its own, so a route's leftover given back earlier in the transaction is not taken for the sweep's.
    address internal ixRouterLastToken;
    address internal ixRouterLastTo;
    uint256 internal ixRouterLastAmount;
    uint256 internal ixSwaps;
    uint256 internal ixSweeps;

    /// The current transaction's flows (`_ixOnTx` reads them; cleared after).
    IxFlow[] internal ixFlows;

    /// What the replay counted: takes, take records, Ops streams, BatchUpdated, incarnations (pool orders placed).
    uint256 internal ixTakes;
    uint256 internal ixRecords;
    uint256 internal ixStreams;
    uint256 internal ixBatchUpdates;
    uint256 internal ixOrdersPlaced;
    /// logs applied, by topic 0, and the book's in all
    mapping(bytes32 topic => uint256) internal ixLogs;
    uint256 internal ixBookLogs;

    // the transaction's context, for the paths of 4.3: a Claimed waiting for its Cancelled or Modified, a Take's
    // taker and market key (a Placed of the taker after it is takeThenRest's rest), whether the router acted in it
    bytes32 private ixClaimKey;
    bool private ixClaimFull;
    address private ixTxTaker;
    uint256 private ixTxTakeKey;
    uint32 private ixListedJust; // the market a listing just logged (its PoolWarmed follows)
    uint32 private ixFeeVersionJust; // the market whose fee version a MarketConfigSet just logged (its PoolWarmed)
    /// The transactions applied, and per market the transaction (plus one) of its last MarketConfigSet.
    uint256 private ixTxCount;
    mapping(uint32 id => uint256) private ixVersionTx;
    bool private ixTxRouterOld; // a router take of the transaction filled an older version
    bool internal ixTxRouter;
    uint256 internal ixTxRouterTakes; // the router's takes in this transaction: a router swap when not 0
    /// The log being applied: blockNumber x 2^40 + logIndex x 2^16, the ordinal of 7 without the sub-order's index.
    uint256 private ixLogOrdinal;
    // recorded logs carry no log index: there it counts the book's logs of the block (`_ixApplyLogs`)
    uint256 private ixLastBlock;
    uint256 private ixBlockLogs;

    // ------------------------------------------------------------------ the call paths of 4.3 seen

    uint256 internal constant P_PLACE = 0;
    uint256 internal constant P_REST = 1; // takeThenRest: a Take, then the taker's Placed
    uint256 internal constant P_CLAIM_PART = 2; // claim: open units left
    uint256 internal constant P_CLAIM_FULL = 3; // claim: nothing open, the word dead
    uint256 internal constant P_CANCEL_EMPTY = 4;
    uint256 internal constant P_CANCEL_FILLS = 5; // Claimed, then Cancelled with an open amount
    uint256 internal constant P_CANCEL_FILLED = 6; // Claimed with nothing open, then Cancelled with 0
    uint256 internal constant P_MODIFY_EMPTY = 7;
    uint256 internal constant P_MODIFY_FILLS = 8;
    uint256 internal constant P_MODIFY_FILLED = 9; // a fully filled order modified: Claimed, then Modified
    uint256 internal constant P_TAKE_BUY = 10;
    uint256 internal constant P_TAKE_SELL = 11;
    uint256 internal constant P_SEG_POOL = 12; // a Take's kind 0 fills
    uint256 internal constant P_SEG_BATCH = 13; // a Take's kind 1 fills
    uint256 internal constant P_TAKE_MIXED = 14; // both in one Take
    uint256 internal constant P_OP_PLACE = 15;
    uint256 internal constant P_OP_CANCEL = 16;
    uint256 internal constant P_OP_CLAIM = 17;
    uint256 internal constant P_OP_MODIFY = 18;
    uint256 internal constant P_OP_DEPOSIT = 19;
    uint256 internal constant P_OP_WITHDRAW = 20;
    uint256 internal constant P_OP_FILLS = 21; // a CANCEL, CLAIM or MODIFY op settling fills
    uint256 internal constant P_OP_MODIFY_FILLED = 22; // a MODIFY op of a fully filled order
    uint256 internal constant P_OPS_TWO_MARKETS = 23; // a stream with ops in two markets
    uint256 internal constant P_POST_FRESH = 24;
    uint256 internal constant P_POST_USED = 25; // its sub-orders all empty, USED kept
    uint256 internal constant P_POST_BIDS = 26;
    uint256 internal constant P_REPLACE = 27; // settling every live sub-order, the side kept
    uint256 internal constant P_REPLACE_FLIP = 28;
    uint256 internal constant P_REPLACE_EMPTY = 29; // a post
    uint256 internal constant P_BMODIFY_FILLS = 30;
    uint256 internal constant P_BMODIFY_EMPTY = 31; // a new sub-order
    uint256 internal constant P_BMODIFY_SUBSET = 32;
    uint256 internal constant P_BCANCEL_SOME = 33;
    uint256 internal constant P_BCANCEL_ALL = 34;
    uint256 internal constant P_BCLAIM_KEPT = 35;
    uint256 internal constant P_BCLAIM_EMPTIED = 36;
    uint256 internal constant P_FILL_SEVERAL = 37; // a group record of n >= 2
    uint256 internal constant P_FILL_AGAIN = 38;
    uint256 internal constant P_FILLS_LONG = 39; // 4.4: a segment's records past 65,535 bytes
    uint256 internal constant P_Q_ORDER = 40; // a pool order of q > 0 (amount at least 2^30)
    uint256 internal constant P_Q_SUB = 41; // a sub-order of q > 0
    uint256 internal constant P_Q_RECORD = 42; // a take record of q > 0
    uint256 internal constant P_Q_MIXED = 43; // a take filling orders of two q
    uint256 internal constant P_TWO_DECADES = 44; // a take filling in two decades: the sum re-aligned (3)
    uint256 internal constant P_ROUNDED = 45; // a take whose exact quote is not a whole wei
    uint256 internal constant P_LEFT_BASE = 46; // a settlement word holding a base at an empty index (2)
    uint256 internal constant P_LEFT_BASE_RESTED = 47; // an index resting again over a left-over base
    uint256 internal constant P_WITHDRAW_ZERO = 48;
    uint256 internal constant P_WITHDRAW_TO = 49;
    uint256 internal constant P_COLLECT = 50;
    uint256 internal constant P_COLLECT_ZERO = 51;
    uint256 internal constant P_PROPOSE_ZERO = 52; // a proposal withdrawn
    uint256 internal constant P_LIST_WARM = 53; // a listing that warms
    uint256 internal constant P_WARM_POOL = 54; // warmPool
    uint256 internal constant P_LISTING_FEE_SET = 55;
    uint256 internal constant P_LIST_PAID = 56; // a listing paying a nonzero listing fee
    uint256 internal constant P_COLLECT_NATIVE = 57; // collectFees(address(0)) paying the listing fees out
    uint256 internal constant P_COLLECT_NATIVE_ZERO = 58; // ... with none left: 0
    uint256 internal constant P_MIN_QUOTE_ZERO = 59; // an order resting on a market of minQuote 0
    uint256 internal constant P_SPACED_PLACE = 60; // a place on a market of fewer than 6 significant figures
    uint256 internal constant P_SPACED_MODIFY = 61;
    uint256 internal constant P_SPACED_OP = 62; // a multicall PLACE or MODIFY there
    uint256 internal constant P_SPACED_POST = 63; // a post or a replace
    uint256 internal constant P_SPACED_BMODIFY = 64;
    uint256 internal constant P_SPACED_REST = 65; // takeThenRest's rest there
    uint256 internal constant P_LIST_GLOBAL_SHARE = 66; // a listing at the global share (no pair share set)
    uint256 internal constant P_LIST_PAIR_SHARE = 67; // a listing at its pair's share
    uint256 internal constant P_LIST_PAIR_ZERO = 68; // ... a pair share of 0 set (not "none")
    uint256 internal constant P_LIST_PAIR_FLOOR = 69; // a listing at a pair's own floor below the global floor
    uint256 internal constant P_SHARE_VERSION = 70; // setMarketMakerShare: a version with a new share
    uint256 internal constant P_FEE_VERSION = 71; // setMarketFee: a version with a new fee
    uint256 internal constant P_SET_BACK = 72; // a fee or share set back to an earlier version's
    uint256 internal constant P_FEE_WARM = 73; // a fee version warming past 512 positions
    uint256 internal constant P_VERSIONS_TX = 74; // two versions of one market in one transaction
    uint256 internal constant P_OLD_TAKE = 75; // a take filling an older version's orders
    uint256 internal constant P_OLD_SETTLE = 76; // cancel or claim in an older version
    uint256 internal constant P_OLD_OP = 77; // a multicall CANCEL or CLAIM under an older version's C
    uint256 internal constant P_OLD_BATCH = 78; // a batch cancel or claim in an older version
    uint256 internal constant P_KEY_HEADER = 79; // a stream with an op under a header K
    uint256 internal constant P_MOVE = 80; // a stream settling under an older version's C and placing under its K
    uint256 internal constant P_REST_ACROSS = 81; // takeThenRest filling an older version, resting in the current
    uint256 internal constant P_TWO_LIVE = 82; // a place on a position number live in an older version
    uint256 internal constant P_SLOT_OVER_OLD = 83; // a post or replace on a slot number live in an older version
    uint256 internal constant P_KEPT_MODIFY = 84; // a modify keeping its order (its tick and open amount), fills paid
    uint256 internal constant P_KEPT_OP = 85; // a multicall MODIFY keeping its order
    uint256 internal constant P_KEPT_BMODIFY = 86; // a batch modify keeping a sub-order with fills
    uint256 internal constant P_KEPT_GIVEBACK = 87; // a kept bid sub-order's wei of rounding given back (3)
    uint256 internal constant P_SHARE_ZERO = 88; // a settle paying fills at a share of 0
    uint256 internal constant P_BIRTH = 89; // the constructor's FeeRecipientSet, then GlobalFeeFloorSet
    uint256 internal constant P_STEP_FULL = 90; // a fee or floor an owner's call moved by exactly 10,000 ppm
    uint256 internal constant P_OP_TAKE = 91; // a multicall TAKE op leading a stream that logs Ops
    uint256 internal constant P_OP_TAKE_REST = 92; // ... with REST
    uint256 internal constant N_BOOK_PATHS = 93;
    // the router's (4.5), seen only with one
    uint256 internal constant P_SWAPPED = 93; // a router swap: a transaction of the router's takes
    uint256 internal constant P_SWAP_TWO_HOPS = 94; // a swap of two takes or more
    uint256 internal constant P_SWAP_REFUND = 95; // a route giving back what it left in the router's account
    uint256 internal constant P_SWEPT_ACCOUNT = 96; // a sweep of the router's book account
    uint256 internal constant P_SWEPT_WALLET = 97; // a sweep of its wallet
    uint256 internal constant P_SWAP_OLD = 98; // a swap filling an older version
    uint256 internal constant N_PATHS = 99;

    uint256[N_PATHS] internal ixPath;

    function _ixPathName(uint256 i) internal pure returns (string memory) {
        string[N_PATHS] memory n = [
            "place",
            "takeThenRest's rest",
            "claim, part filled",
            "claim, fully filled",
            "cancel, no fills",
            "cancel with fills",
            "cancel of a fully filled order",
            "modify, no fills",
            "modify with fills",
            "modify of a fully filled order",
            "take, buy",
            "take, sell",
            "take, kind 0 fills",
            "take, kind 1 fills",
            "take, kind 0 and kind 1",
            "multicall PLACE",
            "multicall CANCEL",
            "multicall CLAIM",
            "multicall MODIFY",
            "multicall DEPOSIT",
            "multicall WITHDRAW",
            "multicall op settling fills",
            "multicall MODIFY of a fully filled order",
            "multicall over two markets",
            "batch post into a never-written slot",
            "batch post into a used slot",
            "batch post of bids",
            "batch replace",
            "batch replace flipping the side",
            "batch replace of a slot with nothing live",
            "batch modify of a sub-order with fills",
            "batch modify of an empty index",
            "batch modify leaving live sub-orders unnamed",
            "batch cancel leaving live sub-orders",
            "batch cancel of every live sub-order",
            "batch claim keeping open units",
            "batch claim emptying a fully filled sub-order",
            "take filling several sub-orders of one slot",
            "take filling a part-filled sub-order again",
            "take, a fills segment past 65,535 bytes",
            "a pool order of q > 0",
            "a sub-order of q > 0",
            "a take record of q > 0",
            "a take filling orders of two q",
            "a take filling in two decades",
            "a take whose exact quote is not a whole wei",
            "a left-over base at an empty index",
            "an index resting over a left-over base",
            "withdraw of 0",
            "withdrawTo another wallet",
            "collectFees",
            "collectFees of an empty pot",
            "ownership proposal withdrawn",
            "listing with warming",
            "warmPool",
            "listing fee set",
            "listing paying a fee",
            "collectFees(address(0))",
            "collectFees(address(0)) of nothing",
            "an order on a market of minQuote 0",
            "place on a spaced market",
            "modify on a spaced market",
            "multicall PLACE or MODIFY on a spaced market",
            "batch post on a spaced market",
            "batch modify on a spaced market",
            "takeThenRest's rest on a spaced market",
            "listing at the global share",
            "listing at its pair's share",
            "listing at its pair's share of 0",
            "listing at a pair's floor below the global floor",
            "a share version (setMarketMakerShare)",
            "a fee version (setMarketFee)",
            "a fee or share set back to an earlier version's",
            "a fee version warming past 512 positions",
            "two versions of one market in one transaction",
            "take in an older version",
            "cancel or claim in an older version",
            "multicall CANCEL or CLAIM under an older version's C",
            "batch cancel or claim in an older version",
            "multicall op under a header K",
            "stream settling under an older C, placing under K",
            "takeThenRest filling an older version, resting in the current",
            "place on a position number live in an older version",
            "batch post or replace on a slot number live in an older version",
            "modify keeping its order, fills paid",
            "multicall MODIFY keeping its order",
            "batch modify keeping a sub-order with fills",
            "kept bid sub-order's rounding given back",
            "settle at a share of 0",
            "the book's birth: FeeRecipientSet, GlobalFeeFloorSet",
            "a fee or floor moved by exactly 10,000 ppm",
            "multicall TAKE op",
            "multicall TAKE op with REST",
            "router swap",
            "router swap of two takes",
            "router route giving back a leftover",
            "router sweep of its book account",
            "router sweep of its wallet",
            "router swap filling an older version"
        ];
        return n[i];
    }

    // ===================================================================== applying

    /// The owner the constructor set (the deployer): the constructor logs no OwnerSet (4).
    function _ixSeedOwner(address owner) internal {
        ixOwner = owner;
    }

    /// The token registry's count where the replay starts (1.3): the next listing's new token takes id `count + 1`.
    /// 0 for a book replayed from its deployment; a book whose count was written otherwise (a test's or the devnet's
    /// ids near 2^32) is seeded with it.
    function _ixSeedTokens(uint256 count) internal {
        require(ixTokenCount == ixTokenBase, "1.3: the registry is seeded before any listing");
        ixTokenCount = count;
        ixTokenBase = count;
    }

    /// Follows `router` too (4.5): its logs are applied with the book's. It has no owner.
    function _ixSetRouter(address router) internal {
        ixRouter = router;
    }

    /// One transaction's logs as recorded (vm.getRecordedLogs), applied, then `_ixOnTx(block.number)`. A recorded
    /// log has no log index: its ordinal (7) counts the book's logs of the block instead (the chain's logIndex counts
    /// every emitter's), which orders them alike.
    function _ixApplyLogs(address book, Vm.Log[] memory logs) internal {
        ixBook = book;
        uint256 bn = IXVM.getBlockNumber(); // via-IR may hold block.number across vm.roll
        if (bn != ixLastBlock) {
            ixLastBlock = bn;
            ixBlockLogs = 0;
        }
        for (uint256 i; i < logs.length; ++i) {
            address emitter = logs[i].emitter;
            if (emitter != book && (emitter != ixRouter || emitter == address(0))) continue;
            ixLogOrdinal = (bn << 40) | (ixBlockLogs++ << 16);
            _ixApply(emitter, logs[i].topics, logs[i].data);
        }
        _ixEndTx(bn);
    }

    /// Logs from eth_getLogs (the book's and, with one, the router's, merged in log order), transaction by transaction
    /// (`_ixOnTx` at each one's end).
    function _ixReplayRpc(address book, Vm.EthGetLogs[] memory logs) internal {
        ixBook = book;
        bytes32 txHash;
        uint256 blk;
        for (uint256 i; i < logs.length; ++i) {
            address emitter = logs[i].emitter;
            if (emitter != book && (emitter != ixRouter || emitter == address(0))) continue;
            if (logs[i].transactionHash != txHash) {
                if (txHash != 0) _ixEndTx(blk);
                txHash = logs[i].transactionHash;
                blk = logs[i].blockNumber;
            }
            ixLogOrdinal = (uint256(logs[i].blockNumber) << 40) | (logs[i].logIndex << 16);
            _ixApply(emitter, logs[i].topics, logs[i].data);
        }
        if (txHash != 0) _ixEndTx(blk);
    }

    /// Called at the end of each transaction with its flows in `ixFlows` (`_ixFlowOf`); the default checks nothing.
    function _ixOnTx(uint256 blockNumber) internal virtual {}

    function _ixEndTx(uint256 blockNumber) internal {
        _ixFinishClaim();
        require(ixProprietaryPending == 0, "ProprietaryMarketListed follows its MarketListed in the same transaction");
        // a router swap: its takes; a withdrawal from the router's account its Swept did not claim is a route's leftover
        // given back, which only a swap makes
        bool refund;
        for (uint256 i; i < ixRouterTxTokens.length; ++i) {
            if (ixRouterTx[ixRouterTxTokens[i]] != 0) refund = true;
        }
        require(!refund || ixTxRouterTakes != 0, "4.5: the router's account pays out in a swap or a sweep only");
        if (ixTxRouterTakes != 0) {
            ixSwaps++;
            ixPath[P_SWAPPED]++;
            if (ixTxRouterTakes > 1) ixPath[P_SWAP_TWO_HOPS]++;
            if (ixTxRouterOld) ixPath[P_SWAP_OLD]++;
            if (refund) ixPath[P_SWAP_REFUND]++;
        }
        _ixOnTx(blockNumber);
        delete ixFlows;
        ixTxTaker = address(0);
        ixTxTakeKey = 0;
        ixListedJust = 0;
        ixFeeVersionJust = 0;
        ixTxCount++;
        ixTxRouter = false;
        ixTxRouterOld = false;
        ixTxRouterTakes = 0;
        for (uint256 i; i < ixRouterTxTokens.length; ++i) {
            ixRouterTx[ixRouterTxTokens[i]] = 0;
        }
        delete ixRouterTxTokens;
        (ixRouterLastToken, ixRouterLastTo, ixRouterLastAmount) = (address(0), address(0), 0);
    }

    /// What the current transaction moved for `actor` in token `tokenId` (5.4, 1.2).
    function _ixFlowOf(address actor, uint256 tokenId) internal view returns (int256) {
        for (uint256 i; i < ixFlows.length; ++i) {
            if (ixFlows[i].actor == actor && ixFlows[i].tokenId == tokenId) return ixFlows[i].amount;
        }
        return 0;
    }

    function _ixApply(address emitter, bytes32[] memory topics, bytes memory data) internal {
        bytes32 t = topics[0];
        if (emitter != ixBook) {
            _ixApplyRouter(t, topics, data);
            return;
        }
        ixLogs[t]++;
        ixBookLogs++;
        if (ixProprietaryPending != 0 && t != PROPRIETARY_LISTED && t != POOL_WARMED) {
            revert("ProprietaryMarketListed follows its MarketListed (only a listing's PoolWarmed may sit between)");
        }
        // a listing's or a fee version's PoolWarmed is the log right after its MarketListed or MarketConfigSet
        (uint32 listed, uint32 feeVersion) = (ixListedJust, ixFeeVersionJust);
        (ixListedJust, ixFeeVersionJust) = (0, 0);
        if (t == CLAIMED) {
            (uint256 pk, uint256 amount) = abi.decode(data, (uint256, uint256));
            _ixClaimed(_addr(topics[1]), pk, amount);
            return;
        }
        if (t == CANCELLED) {
            _ixCancelled(_addr(topics[1]), abi.decode(data, (uint256)));
            return;
        }
        if (t == MODIFIED) {
            _ixModified(_addr(topics[1]), abi.decode(data, (uint256)));
            return;
        }
        _ixFinishClaim(); // anything else after a Claimed: it was a claim
        if (t == PLACED) {
            uint256 pk = abi.decode(data, (uint256));
            address maker = _addr(topics[1]);
            uint256 mk = _ixMarketOf(pk);
            bool rest = maker == ixTxTaker;
            if (rest) ixPath[P_REST]++;
            else ixPath[P_PLACE]++;
            if (rest && ixTxTakeKey != mk) ixPath[P_REST_ACROSS]++; // its fills in another version
            if (_spacing(ixC[mk]) != 1) ixPath[rest ? P_SPACED_REST : P_SPACED_PLACE]++;
            require(pk >> 224 == 0, "4.1: Placed's bits 224-255 are zero");
            (uint256 q, uint256 units) = _ixEventUnits(pk);
            _ixPlaced(mk, uint32(pk >> 144), pk & TICK_MASK, (pk >> 26) & 1 == 1, q, units, maker);
        } else if (t == TAKE) {
            (uint256 pk, uint256 baseAmount, uint256 quote, uint256 fee, bytes memory fills) =
                abi.decode(data, (uint256, uint256, uint256, uint256, bytes));
            _ixTake(_mkTopic(topics[1]), _addr(topics[2]), pk, baseAmount, quote, fee, fills);
        } else if (t == OPS) {
            _ixOps(_addr(topics[1]), abi.decode(data, (bytes)));
        } else if (t == BATCH_UPDATED) {
            (uint256 pk, uint256 word, uint256 set) = abi.decode(data, (uint256, uint256, uint256));
            _ixBatchUpdated(_addr(topics[1]), pk, word, set);
        } else if (t == POOL_WARMED) {
            (uint32 from, uint256 n) = abi.decode(data, (uint32, uint256));
            _ixWarmed(_mkTopic(topics[1]), from, n, listed, feeVersion);
        } else if (t == MARKET_LISTED) {
            (address base, address quote, uint256 c) = abi.decode(data, (address, address, uint256));
            _ixListed(_id(topics[1]), base, quote, c);
        } else if (t == PROPRIETARY_LISTED) {
            _ixProprietaryListed(_id(topics[1]), _addr(topics[2]), abi.decode(data, (address)));
        } else if (t == PROPRIETARY_LISTER_SET) {
            _ixProprietaryLister(_addr(topics[1]), abi.decode(data, (bool)));
        } else if (t == FLASH) {
            // logged after the callback. The credit and the debit are the same amount: the callback's logs, already
            // applied, are the only balance change. A token transferred to the book is not in this event.
            uint256 amount = abi.decode(data, (uint256));
            require(amount != 0 && _addr(topics[1]) != address(0), "Flash: a borrower and an amount");
            ixFlashes++;
        } else if (t == MARKET_CONFIG_SET) {
            (uint16 version, uint256 c) = abi.decode(data, (uint16, uint256));
            _ixConfigSet(_id(topics[1]), version, c);
        } else if (t == GLOBAL_FEE_FLOOR_SET) {
            uint24 fee = abi.decode(data, (uint24));
            require(fee <= MAX_FEE_PPM, "GlobalFeeFloorSet: at most 1,000,000 ppm (else BadMarketConfig)");
            if (ixBorn) {
                _ixStep(ixGlobalFloor, fee, "GlobalFeeFloorSet: within 10,000 ppm of the global floor");
            } else {
                // the book's birth (4): its constructor logs FeeRecipientSet, then the floor it is born with, which
                // takes no step; the replay starts at the deployment, so these are its first two logs (an owner's
                // batch of the two setters logs the same pair later)
                require(
                    ixBookLogs == 2 && ixLogs[FEE_RECIPIENT_SET] == 1,
                    "4: the replay's first GlobalFeeFloorSet is the constructor's, its second log, after FeeRecipientSet"
                );
                ixBorn = true;
                ixPath[P_BIRTH]++;
            }
            ixGlobalFloor = fee;
        } else if (t == GLOBAL_MAKER_SHARE_SET) {
            uint16 bps = abi.decode(data, (uint16));
            require(bps <= 10_000, "GlobalMakerShareSet: at most 10,000 bps (else MakerShareTooHigh)");
            ixGlobalShare = bps;
        } else if (
            t == PAIR_FEE_FLOOR_SET || t == PAIR_FEE_FLOOR_LIFTED || t == PAIR_MAKER_SHARE_SET
                || t == PAIR_MAKER_SHARE_LIFTED
        ) {
            _ixPairSet(t, _addr(topics[1]), _addr(topics[2]), data);
        } else if (t == DEPOSIT) {
            uint256 id = ixTokenId[_addr(topics[2])];
            require(id != 0, "1.3: a deposit of a registered token");
            // the router pays the book by callback: it never deposits
            require(_addr(topics[1]) != ixRouter || ixRouter == address(0), "4.5: the router never deposits");
        } else if (t == WITHDRAW) {
            (address to, uint256 amount) = abi.decode(data, (address, uint256));
            address user = _addr(topics[1]);
            address token = _addr(topics[2]);
            uint256 id = ixTokenId[token];
            require(id != 0, "1.3: a withdrawal of a registered token");
            if (amount == 0) ixPath[P_WITHDRAW_ZERO]++;
            if (to != user) {
                ixPath[P_WITHDRAW_TO]++;
                _ixFlow(user, id, -int256(amount));
                _ixFlow(to, id, int256(amount));
            }
            if (user == ixRouter && ixRouter != address(0)) {
                _ixRouterMove(token, -int256(amount));
                (ixRouterLastToken, ixRouterLastTo, ixRouterLastAmount) = (token, to, amount);
            }
        } else if (t == FEES_COLLECTED && _addr(topics[1]) == address(0)) {
            // collectFees(address(0)): the book's whole native balance (logged also at 0): the listing fees, and any
            // native currency forced in (a SELFDESTRUCT's or a block reward's, which no log names)
            (, uint256 amount) = abi.decode(data, (address, uint256));
            require(amount >= ixNativeFees, "FeesCollected(0): at least the listing fees not yet collected");
            ixNativeFees = 0;
            ixPath[amount == 0 ? P_COLLECT_NATIVE_ZERO : P_COLLECT_NATIVE]++;
        } else if (t == LISTING_FEE_SET) {
            ixListingFee = abi.decode(data, (uint80));
            ixPath[P_LISTING_FEE_SET]++;
        } else if (t == FEES_COLLECTED) {
            (address to, uint256 amount) = abi.decode(data, (address, uint256));
            uint256 id = ixTokenId[_addr(topics[1])];
            require(id != 0, "FeesCollected of a registered token (collectFees of another reverts UnknownToken)");
            require(to == ixFeeRecipient, "FeesCollected: to the fee recipient");
            require(amount == ixPot[id], "FeesCollected: the whole pot (5.5)");
            ixPot[id] = 0;
            _ixFlow(to, id, int256(amount));
            ixPath[amount == 0 ? P_COLLECT_ZERO : P_COLLECT]++;
        } else if (t == FEE_RECIPIENT_SET) {
            ixFeeRecipient = abi.decode(data, (address));
        } else if (t == OWNER_PROPOSED) {
            ixPendingOwner = _addr(topics[1]);
            if (ixPendingOwner == address(0)) ixPath[P_PROPOSE_ZERO]++;
        } else if (t == OWNER_SET) {
            require(_addr(topics[1]) == ixPendingOwner, "OwnerSet: the proposed owner accepts");
            ixOwner = ixPendingOwner;
            ixPendingOwner = address(0);
        } else {
            revert("an event OLO_INDEXING 4.2 does not list");
        }
    }

    // ------------------------------------------------------------------ markets and their versions

    /// MarketListed (1.1, 1.3, 1.7, 5.2): a new id in listing order, C at version 1 passing the structural check and
    /// holding the id, one listing per set of listing parameters, the tokens registered base then quote; its fee at
    /// least its pair's floor, else the global floor, and its share (C's) its pair's when set (0 included), else the
    /// global share, both as they are at that log; it paid the listing fee in force (BadListingFee otherwise), held by
    /// the book as native currency.
    function _ixListed(uint32 id, address base, address quote, uint256 c) internal {
        require(id == ixMarketCount + 1, "MarketListed: a new market, ids from 1 in listing order");
        require(c >> 224 == id, "1.1: C's top 4 bytes are the market id");
        require((c >> 171) & 7 == 0, "1.1: C's bits 171-173 are zero");
        if ((c >> 170) & 1 == 1) ixProprietaryPending = id;
        else require(ixProprietaryPending == 0, "an open listing while a proprietary one is unfinished");
        require(_version(c) == 1, "1.1: MarketListed's C is the market's version 1");
        require(_share(c) <= 10_000, "1.1: makerBps at most 10,000");
        uint256 sp = _spacing(c);
        require(sp == 1 || sp == 10 || sp == 100 || sp == 1000, "1.1: spacing 1, 10, 100 or 1000 (6 to 3 figures)");
        require(_fee(c) <= MAX_FEE_PPM, "1.1: feePpm at most 1,000,000");
        require(_baseId(c) != 0 && _quoteId(c) != 0 && _baseId(c) != _quoteId(c), "1.1: two distinct token ids");
        uint256 params = c & LISTING;
        require(ixIdOfParams[params] == 0, "1.1: one listing per set of listing parameters (else MarketExists)");
        ixMarket[id] = IxMarket(c & KEY_MASK, 1, base, quote, params);
        ixC[_mk(id, 1)] = c;
        ixIdOfParams[params] = id;
        ixMarketCount = id;
        require(_ixRegister(base) == _baseId(c), "1.3: the base's id");
        require(_ixRegister(quote) == _quoteId(c), "1.3: the quote's id");
        IxPair storage pr = ixPairs[_pairKey(base, quote)];
        uint256 floor = pr.floorSet ? pr.floor : ixGlobalFloor;
        require(_fee(c) >= floor, "1.7: a listing's fee is at least its floor (else FeeTooLow)");
        if (pr.floorSet && pr.floor < ixGlobalFloor) ixPath[P_LIST_PAIR_FLOOR]++;
        require(
            _share(c) == (pr.shareSet ? pr.share : ixGlobalShare),
            "1.7: a listing's share is its pair's when set, else the global share"
        );
        if (!pr.shareSet) ixPath[P_LIST_GLOBAL_SHARE]++;
        else ixPath[pr.share == 0 ? P_LIST_PAIR_ZERO : P_LIST_PAIR_SHARE]++;
        ixNativeFees += ixListingFee;
        if (ixListingFee != 0) ixPath[P_LIST_PAID]++;
        ixListedJust = id;
    }

    /// MarketConfigSet(id, version, C) (1.1, 5.2): `setMarketFee` or `setMarketMakerShare` made the market's next
    /// version, in place: a listed id, the version one more than its current (at most 65,535, TooManyVersions), C's
    /// version field the event's, the same key K, exactly one of the fee and the share moved (NoChange otherwise),
    /// the fee within 10,000 ppm of the current version's (FeeStepTooLarge) and at most 1,000,000, the share at most
    /// 10,000. The version becomes current; the versions before keep their C and their orders.
    function _ixConfigSet(uint32 id, uint16 version, uint256 c) internal {
        IxMarket storage mk = ixMarket[id];
        require(mk.k != 0, "MarketConfigSet: a listed market");
        require(c >> 224 == id, "MarketConfigSet: C's id is its market's");
        require(version == uint256(mk.current) + 1, "MarketConfigSet: the market's next version (else a gap)");
        require(_version(c) == version, "MarketConfigSet: C's version field is the event's");
        require(c & KEY_MASK == mk.k, "MarketConfigSet: the market's key K, unchanged");
        uint256 prev = ixC[_mk(id, mk.current)];
        bool feeChanged = _fee(c) != _fee(prev);
        require(feeChanged != (_share(c) != _share(prev)), "1.1: a version moves the fee or the share (else NoChange)");
        bool back;
        if (feeChanged) {
            require(_fee(c) <= MAX_FEE_PPM, "1.1: feePpm at most 1,000,000 (else BadMarketConfig)");
            _ixStep(_fee(prev), _fee(c), "1.1: a fee version within 10,000 ppm of the version before");
            ixPath[P_FEE_VERSION]++;
            for (uint256 v = 1; v < mk.current && !back; ++v) {
                back = _fee(ixC[_mk(id, v)]) == _fee(c);
            }
        } else {
            require(_share(c) <= 10_000, "1.1: makerBps at most 10,000 (else MakerShareTooHigh)");
            ixPath[P_SHARE_VERSION]++;
            for (uint256 v = 1; v < mk.current && !back; ++v) {
                back = _share(ixC[_mk(id, v)]) == _share(c);
            }
        }
        if (back) ixPath[P_SET_BACK]++; // a new, higher version: never the earlier one again
        if (ixVersionTx[id] == ixTxCount + 1) ixPath[P_VERSIONS_TX]++;
        ixVersionTx[id] = ixTxCount + 1;
        ixC[_mk(id, version)] = c;
        mk.current = version;
        if (feeChanged) ixFeeVersionJust = id;
    }

    /// PoolWarmed(market key, from, n) (5.2): positions of that version written USED. A listing's (version 1, right
    /// after its MarketListed), a fee version's (the version just made, right after its MarketConfigSet: any n), or
    /// warmPool's (the market's current version, 1 .. 512).
    function _ixWarmed(uint256 mk, uint32 from, uint256 n, uint32 listed, uint32 feeVersion) internal {
        uint32 id = uint32(mk >> 16);
        require(ixC[mk] != 0, "PoolWarmed: a version of a listed market");
        if (listed == id) {
            require(mk == _mk(id, 1), "PoolWarmed: a listing warms version 1");
            ixPath[P_LIST_WARM]++;
        } else {
            require(mk == _ixCurrentKey(id), "PoolWarmed: the market's current version");
            if (feeVersion == id) {
                if (n > 512) ixPath[P_FEE_WARM]++; // setMarketFee's warming has no 512 bound (warmPool's)
            } else {
                require(n >= 1 && n <= 512, "PoolWarmed: warmPool warms 1 .. 512 positions (else BadWarmRange)");
                ixPath[P_WARM_POOL]++;
            }
        }
        for (uint256 i; i < n; ++i) {
            ixPos[_ixKey(mk, uint32((uint256(from) + i) & 0xffffffff))].used = true;
        }
    }

    /// PairFeeFloorSet, PairFeeFloorLifted, PairMakerShareSet, PairMakerShareLifted (2, 5.2): the pair named sorted
    /// (token0 < token1); each sets or lifts its own field and keeps the other.
    function _ixPairSet(bytes32 t, address token0, address token1, bytes memory data) internal {
        require(token0 < token1, "4.2: a pair event names token0 < token1");
        bytes32 k = _pairKey(token0, token1);
        if (!ixPairSeen[k]) {
            ixPairSeen[k] = true;
            ixPairTokens.push(token0);
            ixPairTokens.push(token1);
        }
        IxPair storage pr = ixPairs[k];
        if (t == PAIR_FEE_FLOOR_SET) {
            uint24 fee = abi.decode(data, (uint24));
            require(fee <= MAX_FEE_PPM, "PairFeeFloorSet: at most 1,000,000 ppm (else BadMarketConfig)");
            // the floor the pair's listings meet moves by at most 10,000: from its own when set, else the global one
            _ixStep(
                pr.floorSet ? pr.floor : ixGlobalFloor, fee, "PairFeeFloorSet: within 10,000 ppm of the pair's floor"
            );
            (pr.floor, pr.floorSet) = (fee, true);
        } else if (t == PAIR_FEE_FLOOR_LIFTED) {
            require(data.length == 0, "4.2: PairFeeFloorLifted has no data");
            // ... to the global one
            _ixStep(pr.floorSet ? pr.floor : ixGlobalFloor, ixGlobalFloor, "PairFeeFloorLifted: within 10,000 ppm");
            (pr.floor, pr.floorSet) = (0, false);
        } else if (t == PAIR_MAKER_SHARE_SET) {
            uint16 bps = abi.decode(data, (uint16));
            require(bps <= 10_000, "PairMakerShareSet: at most 10,000 bps (else MakerShareTooHigh)");
            (pr.share, pr.shareSet) = (bps, true);
        } else {
            require(data.length == 0, "4.2: PairMakerShareLifted has no data");
            (pr.share, pr.shareSet) = (0, false);
        }
    }

    /// An owner's call moves a fee or a floor from `fromPpm` to `toPpm` by at most 10,000 ppm, up or down (1.1, 1.7):
    /// reverts with `what` and "(else FeeStepTooLarge)" past it; a move of exactly 10,000 counted.
    function _ixStep(uint256 fromPpm, uint256 toPpm, string memory what) internal {
        uint256 step = toPpm > fromPpm ? toPpm - fromPpm : fromPpm - toPpm;
        require(step <= 10_000, string.concat(what, " (else FeeStepTooLarge)"));
        if (step == 10_000) ixPath[P_STEP_FULL]++;
    }

    /// A pair's key: its two addresses sorted.
    function _pairKey(address a, address b) internal pure returns (bytes32) {
        return a < b ? keccak256(abi.encode(a, b)) : keccak256(abi.encode(b, a));
    }

    // ------------------------------------------------------------------ pool orders

    /// The q and units of a maker event's amount (4.1): q 27-31, amount 32-143, a whole number of units below 2^30
    /// (and, with q > 0, at least floor(2^30 / 10): q is the smallest exponent, 1.2).
    function _ixEventUnits(uint256 pk) internal pure returns (uint256 q, uint256 units) {
        require(pk >> 250 == 0, "4.1: packed bits 250-255 are zero");
        q = (pk >> 27) & 0x1f;
        uint256 amount = (pk >> 32) & AMOUNT_MASK;
        require(q <= 25 && amount % 10 ** q == 0, "4.1: an amount of whole units of 10^q");
        units = amount / 10 ** q;
        _ixUnitsOk(q, units);
    }

    /// 1.2: units below 2^30, at least one, and at least floor(2^30 / 10) when q > 0.
    function _ixUnitsOk(uint256 q, uint256 units) internal pure {
        require(units != 0 && units < UNITS_LIMIT && (q == 0 || units >= MIN_UNITS_Q), "1.2: an order's q and units");
    }

    /// Placed (and a multicall PLACE): a fresh order in the position of version `mk`, its market's current one (a
    /// place, a rest and a stream's PLACE rest there only), its escrow from the maker (an ask its stored base, a bid
    /// quoteUp of it), on a maker tick and worth minQuote (1.2).
    function _ixPlaced(uint256 mk, uint32 pos, uint256 tick, bool isBid, uint256 q, uint256 units, address maker)
        internal
    {
        uint256 c = ixC[mk];
        require(c != 0, "Placed in a version of a listed market");
        uint32 id = uint32(mk >> 16);
        require(mk == _ixCurrentKey(id), "3: an order rests in its market's current version");
        uint256 stored = units * 10 ** q;
        require(_makerTick(c, tick), "1.2: a maker tick, at or above the floor and on the spacing");
        require(_worthMin(c, tick, stored), "1.2: an order worth minQuote at its tick (else SizeOutOfRange)");
        bytes32 k = _ixKey(mk, pos);
        IxPos storage p = ixPos[k];
        require(p.open == 0 && p.filled == 0, "a place lands on a free position");
        uint32 inc = p.incarnation + 1;
        ixPos[k] = IxPos(uint32(tick), uint8(q), uint32(units), 0, isBid, maker, true, false, inc, ixLogOrdinal);
        ixOrders[k][inc] = IxOrder(uint32(tick), stored, 0, 0, 0, OPEN);
        ixOrdersPlaced++;
        if (q != 0) ixPath[P_Q_ORDER]++;
        if (_minQuote(c) == 0) ixPath[P_MIN_QUOTE_ZERO]++;
        // the position number live in an older version too: two orders, one in each (1.4)
        for (uint256 v = 1; v < _version(c); ++v) {
            bytes32 o = keccak256(abi.encode(_mk(id, v), pos));
            if (ixPosSeen[o] && !ixPos[o].ended && uint256(ixPos[o].open) + ixPos[o].filled != 0) {
                ixPath[P_TWO_LIVE]++;
                break;
            }
        }
        if (isBid) _ixFlow(maker, _quoteId(c), -int256(_quoteUp(stored, tick)));
        else _ixFlow(maker, _baseId(c), -int256(stored));
    }

    /// 5.4, 5.5: a pool order's filled amount settles at its version's fee and share: the maker is paid (an ask its
    /// quoteDown, a bid its base) and its part of the fee, feeDown, floored at the share; the pot takes the rest.
    function _ixSettlePool(bytes32 k) internal {
        IxPos storage p = ixPos[k];
        if (p.filled == 0) return;
        uint256 c = ixC[ixKeyMarket[k]];
        uint256 f = uint256(p.filled) * 10 ** p.q;
        uint256 fee = _feeDown(f, p.tick, _fee(c));
        uint256 part = fee * _share(c) / 10_000;
        ixPot[_quoteId(c)] += fee - part;
        if (fee != 0 && _share(c) == 0) ixPath[P_SHARE_ZERO]++;
        if (p.isBid) {
            _ixFlow(p.owner, _baseId(c), int256(f));
            _ixFlow(p.owner, _quoteId(c), int256(part));
        } else {
            _ixFlow(p.owner, _quoteId(c), int256(_quoteDown(f, p.tick) + part));
        }
        ixOrders[k][p.incarnation].claimed += f;
        p.filled = 0;
    }

    function _ixClaimed(address maker, uint256 pk, uint256 amount) internal {
        _ixFinishClaim();
        uint256 mk = _ixMarketOf(pk);
        bytes32 k = _ixKey(mk, uint32(pk >> 144));
        IxPos storage p = ixPos[k];
        require(p.owner == maker && !p.ended && p.filled != 0, "Claimed: the maker's order with fills");
        require((pk >> 27) & 0x1f == p.q, "Claimed: the order's q");
        uint256 f = uint256(p.filled) * 10 ** p.q;
        require((pk >> 32) & AMOUNT_MASK == f, "Claimed: its amount is the filled amount, filled units x 10^q");
        require(pk & TICK_MASK == p.tick && ((pk >> 26) & 1 == 1) == p.isBid, "Claimed: the order's tick and side");
        require(pk >> 224 == 0, "4.1: Claimed's bits 224-255 are zero");
        require(
            amount == (p.isBid ? f : _quoteDown(f, p.tick)), "Claimed: amount is what the fills pay, without the part"
        );
        // a claim, or a cancel's or modify's Claimed: a modify of an older version's order is refused
        if (mk != _ixCurrentKey(uint32(mk >> 16))) ixPath[P_OLD_SETTLE]++;
        _ixSettlePool(k);
        if (p.open == 0) {
            p.ended = true;
            p.queue = 0;
            ixOrders[k][p.incarnation].status = CLAIMED_;
        }
        ixClaimKey = k;
        ixClaimFull = p.open == 0;
    }

    /// A Claimed no Cancelled or Modified of its order followed: a claim (5.3).
    function _ixFinishClaim() internal {
        if (ixClaimKey == 0) return;
        ixPath[ixClaimFull ? P_CLAIM_FULL : P_CLAIM_PART]++;
        ixClaimKey = 0;
    }

    /// Whether the transaction's last log was a Claimed of order `k` (a cancel or modify with fills, 4.3); its
    /// Claimed is taken, and one of another order is finished as a claim.
    function _ixAfterClaim(bytes32 k) internal returns (bool after_, bool full) {
        if (ixClaimKey == k) {
            after_ = true;
            full = ixClaimFull;
            ixClaimKey = 0;
        } else {
            _ixFinishClaim();
        }
    }

    function _ixCancelled(address maker, uint256 pk) internal {
        uint256 mk = _ixMarketOf(pk);
        bytes32 k = _ixKey(mk, uint32(pk >> 144));
        (bool afterClaim, bool full) = _ixAfterClaim(k);
        IxPos storage p = ixPos[k];
        require(p.owner == maker, "Cancelled: the maker's order");
        require(pk & TICK_MASK == p.tick && (pk >> 27) & 0x1f == p.q, "Cancelled: the order's tick and q");
        require(pk >> 224 == 0, "4.1: Cancelled's bits 224-255 are zero");
        require((pk >> 32) & AMOUNT_MASK == uint256(p.open) * 10 ** p.q, "Cancelled: its amount is the open amount");
        require(p.filled == 0, "4.3: a cancel of an order with fills logs its Claimed first");
        require(afterClaim || (!p.ended && p.open != 0), "Cancelled: a live order");
        ixPath[afterClaim ? (full ? P_CANCEL_FILLED : P_CANCEL_FILLS) : P_CANCEL_EMPTY]++;
        if (!afterClaim && mk != _ixCurrentKey(uint32(mk >> 16))) ixPath[P_OLD_SETTLE]++;
        _ixCancel(k);
    }

    /// A cancel: the fills settle (a multicall CANCEL; a `cancel` logged its Claimed), the open amount refunds (an
    /// ask's base, a bid's quoteDown), the word is dead.
    function _ixCancel(bytes32 k) internal {
        _ixSettlePool(k);
        IxPos storage p = ixPos[k];
        uint256 c = ixC[ixKeyMarket[k]];
        uint256 open = uint256(p.open) * 10 ** p.q;
        if (p.isBid) _ixFlow(p.owner, _quoteId(c), int256(_quoteDown(open, p.tick)));
        else _ixFlow(p.owner, _baseId(c), int256(open));
        p.open = 0;
        p.ended = true;
        p.queue = 0;
        ixOrders[k][p.incarnation].status = CANCELLED_;
    }

    function _ixModified(address maker, uint256 pk) internal {
        uint256 mk = _ixMarketOf(pk);
        bytes32 k = _ixKey(mk, uint32(pk >> 144));
        (bool afterClaim, bool full) = _ixAfterClaim(k);
        IxPos storage p = ixPos[k];
        require(p.owner == maker && ((pk >> 26) & 1 == 1) == p.isBid, "Modified: the maker's order, its side");
        require((pk >> 224) & TICK_MASK == p.tick, "Modified: the old tick at 224-249");
        require(p.filled == 0, "4.3: a modify of an order with fills logs its Claimed first");
        require(afterClaim || (!p.ended && p.open != 0), "Modified: a live order");
        ixPath[afterClaim ? (full ? P_MODIFY_FILLED : P_MODIFY_FILLS) : P_MODIFY_EMPTY]++;
        if (_spacing(ixC[mk]) != 1) ixPath[P_SPACED_MODIFY]++;
        (uint256 q, uint256 units) = _ixEventUnits(pk);
        if (_ixModify(k, pk & TICK_MASK, q, units, afterClaim)) ixPath[P_KEPT_MODIFY]++;
    }

    /// A modify: the fills settle (a multicall MODIFY), then the order rests `units` of 10^q at `tick` in place, moving
    /// only the escrow's difference: an ask's base, a bid's quoteDown of the old open amount less quoteUp of the new.
    /// The order's version is its market's current one (MarketFrozen otherwise), the new tick a maker tick and the new
    /// amount worth minQuote. An order kept (its tick and open amount, base wei) needs fills to pay (`filled`; else
    /// NoChange) and moves no escrow: its fills paid as a claim pays them, it rests on. The same incarnation continues
    /// (5.2); its queue place is kept unless it moves the tick or raises the open amount (7). Returns whether it kept
    /// the order.
    function _ixModify(bytes32 k, uint256 tick, uint256 q, uint256 units, bool filled) internal returns (bool kept) {
        uint256 mk = ixKeyMarket[k];
        require(mk == _ixCurrentKey(uint32(mk >> 16)), "3: a modify rests in the current version (else MarketFrozen)");
        _ixSettlePool(k);
        IxPos storage p = ixPos[k];
        uint256 c = ixC[mk];
        uint256 stored = units * 10 ** q;
        uint256 open = uint256(p.open) * 10 ** p.q;
        require(_makerTick(c, tick), "1.2: a modify's maker tick");
        require(_worthMin(c, tick, stored), "1.2: a modify's amount worth minQuote (else SizeOutOfRange)");
        kept = tick == p.tick && stored == open;
        require(!kept || filled, "3: a modify changes the tick or the amount, or pays fills (else NoChange)");
        if (kept) {
            // no escrow moves: the order rests on with the escrow it holds
        } else if (p.isBid) {
            _ixFlow(p.owner, _quoteId(c), int256(_quoteDown(open, p.tick)) - int256(_quoteUp(stored, tick)));
        } else {
            _ixFlow(p.owner, _baseId(c), int256(open) - int256(stored));
        }
        if (tick != p.tick || stored > open || p.queue == 0) p.queue = ixLogOrdinal;
        p.tick = uint32(tick);
        p.q = uint8(q);
        p.open = uint32(units);
        p.ended = false;
        if (q != 0) ixPath[P_Q_ORDER]++;
        IxOrder storage o = ixOrders[k][p.incarnation];
        o.mods++;
        o.status = o.filledTotal == 0 ? OPEN : PARTIALLY_FILLED;
    }

    // ------------------------------------------------------------------ multicall

    /// What a stream did under each header word (bit i: word i): any op, an op under a K, a CANCEL or CLAIM under an
    /// older version's C, a PLACE under a K.
    struct IxStream {
        uint256 used;
        uint256 keyUsed;
        uint256 oldSettle;
        uint256 keyPlace;
    }

    /// Ops: the header's words, then each op in order (3.2, 5.2): a PLACE at the position it logs (where it landed)
    /// with `toUnits` of its amount, a CANCEL, CLAIM or MODIFY of the maker's live order (a MODIFY's amount through
    /// `toUnits`), a DEPOSIT or WITHDRAW of a registered token (the maker's own account of it), each TAKE op leading it
    /// skipped (its Take, and a REST's Placed, logged before this event). Op codes 0 and 8 up, and a TAKE after another
    /// op, revert BadOp on chain, and a PLACE's side bits 1-3 BadFlags, so a stream holding one is malformed. The book reads
    /// a header word only when an op names its index, so a header may also hold words naming no market: only what the
    /// ops use is checked. A word an op uses is a listed market's K (bits 174-223 zero), which names the version current
    /// at this log, or one of its versions' C (another C finds nothing in its slots and reverts NoOrder, MarketFrozen or
    /// UnknownMarket); a PLACE or MODIFY rests in the current version only. A stream of the header alone is valid.
    function _ixOps(address maker, bytes memory d) internal {
        uint256 nM = uint8(d[0]);
        require(d.length >= 1 + 32 * nM, "Ops: the header within the stream (else BadOp)");
        uint256[] memory words = new uint256[](nM);
        uint256 p = 1;
        for (uint256 i; i < nM; ++i) {
            words[i] = _rd(d, p, 256);
            p += 32;
        }
        IxStream memory st;
        // TAKE ops (7) lead the stream (3.2): each was applied as it ran, by its own Take (and a REST's Placed), logged
        // before this event, so it is skipped here: c 1 | flags 1 | amount 14 | maxLeft 10 | len 2 | list
        while (p < d.length && uint8(d[p]) == 7) {
            require(p + 29 <= d.length, "Ops: a whole TAKE op (else BadOp)");
            uint256 ci = uint8(d[p + 1]);
            require(ci < nM, "Ops: a header market");
            _ixHeaderKey(words[ci]);
            st.used |= 1 << ci;
            ixPath[uint8(d[p + 2]) & 0x04 != 0 ? P_OP_TAKE_REST : P_OP_TAKE]++;
            p += 29 + _rd(d, p + 27, 16);
            require(p <= d.length, "Ops: a whole TAKE op (else BadOp)");
        }
        while (p < d.length) {
            uint256 op = uint8(d[p]);
            require(
                op >= 1 && op <= 6, "Ops: an op code 1 .. 6 after the TAKE ops (a TAKE among them, 0 or 8 up, BadOp)"
            );
            if (op == 5 || op == 6) {
                // tokenId u32 | amount u128
                require(p + 21 <= d.length, "Ops: a whole op (else BadOp)");
                uint256 id = _rd(d, p + 1, 32);
                require(ixToken[id] != address(0), "Ops: DEPOSIT and WITHDRAW of a registered token (else BadOp)");
                ixPath[op == 5 ? P_OP_DEPOSIT : P_OP_WITHDRAW]++;
                p += 21; // balances only: wallet and account, the same actor
                continue;
            }
            uint256 ci = uint8(d[p + 1]);
            require(ci < nM, "Ops: a header market");
            (uint256 mk, bool isKey) = _ixHeaderKey(words[ci]);
            bool current = mk == _ixCurrentKey(uint32(mk >> 16));
            st.used |= 1 << ci;
            if (isKey) st.keyUsed |= 1 << ci;
            if (op == 1 || op == 4) {
                require(current, "3.2: a PLACE or MODIFY rests in the current version (a header C: else MarketFrozen)");
                if (_spacing(ixC[mk]) != 1) ixPath[P_SPACED_OP]++;
            }
            if (op == 1) {
                // PLACE: c 1 | tick 4 | side 1 | amount 14 | pos 4
                require(p + 25 <= d.length, "Ops: a whole op (else BadOp)");
                require(uint8(d[p + 6]) & 0x0e == 0, "Ops: a PLACE's side bits 1-3 are zero (else BadFlags)");
                ixPath[P_OP_PLACE]++;
                if (isKey) st.keyPlace |= 1 << ci;
                (uint256 q, uint256 units) = _toUnits(_rd(d, p + 7, 112));
                _ixUnitsOk(q, units);
                _ixPlaced(mk, uint32(_rd(d, p + 21, 32)), _rd(d, p + 2, 32), uint8(d[p + 6]) & 1 == 1, q, units, maker);
                p += 25;
                continue;
            }
            require(p + (op == 4 ? 24 : 6) <= d.length, "Ops: a whole op (else BadOp)");
            bytes32 k = _ixKey(mk, uint32(_rd(d, p + 2, 32)));
            IxPos storage o = ixPos[k];
            require(o.owner == maker && !o.ended && uint256(o.open) + o.filled != 0, "Ops: the maker's live order");
            if (o.filled != 0) ixPath[P_OP_FILLS]++;
            if (op != 4 && !current) {
                ixPath[P_OLD_OP]++;
                st.oldSettle |= 1 << ci;
            }
            if (op == 2) {
                ixPath[P_OP_CANCEL]++;
                _ixCancel(k);
                p += 6;
            } else if (op == 3) {
                require(o.filled != 0, "Ops: a CLAIM of an order with fills");
                ixPath[P_OP_CLAIM]++;
                _ixSettlePool(k);
                if (o.open == 0) {
                    o.ended = true;
                    o.queue = 0;
                    ixOrders[k][o.incarnation].status = CLAIMED_;
                }
                p += 6;
            } else {
                // MODIFY: c 1 | pos 4 | newTick 4 | newAmount 14
                ixPath[P_OP_MODIFY]++;
                if (o.open == 0) ixPath[P_OP_MODIFY_FILLED]++;
                (uint256 q, uint256 units) = _toUnits(_rd(d, p + 10, 112));
                _ixUnitsOk(q, units);
                if (_ixModify(k, _rd(d, p + 6, 32), q, units, o.filled != 0)) ixPath[P_KEPT_OP]++;
                p += 24;
            }
        }
        require(p == d.length, "Ops: the stream parses to its end");
        _ixStreamPaths(words, st);
        ixStreams++;
    }

    /// The market key a header word names (3.2): a K (no tag) a listed market's very key, naming its version current
    /// at this log; a C one of its market's versions' C, naming that version.
    function _ixHeaderKey(uint256 w) internal view returns (uint256 mk, bool isKey) {
        uint32 id = uint32(w >> 224);
        if (w & TAG_FIELD == 0) {
            IxMarket storage m = ixMarket[id];
            require(m.k != 0 && m.k == w, "Ops: a header K is a listed market's key (else UnknownMarket)");
            return (_mk(id, m.current), true);
        }
        mk = w >> 208;
        require(ixC[mk] == w, "Ops: a header C is a version's C of a listed market (an op under another reverts)");
    }

    /// The stream's paths: ops under a K, ops in two markets, and the move of 3.2 (a CANCEL or CLAIM under an older
    /// version's C and a PLACE under the market's K in one stream).
    function _ixStreamPaths(uint256[] memory words, IxStream memory st) internal {
        if (st.keyUsed != 0) ixPath[P_KEY_HEADER]++;
        uint32 first;
        bool two;
        bool moved;
        for (uint256 i; i < words.length; ++i) {
            if ((st.used >> i) & 1 == 0) continue;
            uint32 id = uint32(words[i] >> 224);
            if (first == 0) first = id;
            else if (id != first) two = true;
            if ((st.oldSettle >> i) & 1 == 0) continue;
            for (uint256 j; j < words.length; ++j) {
                if ((st.keyPlace >> j) & 1 == 1 && uint32(words[j] >> 224) == id) moved = true;
            }
        }
        if (two) ixPath[P_OPS_TWO_MARKETS]++;
        if (moved) ixPath[P_MOVE]++;
    }

    // ------------------------------------------------------------------ takes

    /// A take's running sums (3): the base filled, the exact quote aligned to the lowest decade met, the records.
    struct IxTakeSums {
        uint256 base;
        uint256 sum;
        uint256 low;
        uint256 count;
        uint256 qs; // bit q: a record of q
        uint256 decades; // fills in another decade than the first
        bool pool;
        bool batch;
    }

    /// Take: each fill record in order (4.4, 5.2), in the version its market key names (any version of a listed market:
    /// a tag no version has fills nothing and logs nothing), checked against the event's count, base, quote and fee at
    /// that version's fee (3, 5.6). The segments are read in order, each `kind u8 | len u24`; the fills must parse to
    /// their end with `count` records.
    function _ixTake(
        uint256 mk,
        address taker,
        uint256 pk,
        uint256 baseAmount,
        uint256 quote,
        uint256 fee,
        bytes memory f
    ) internal {
        uint256 c = ixC[mk];
        require(c != 0, "Take: a version of a listed market");
        require(pk >> 8 != 0 && (pk & 0xfe) == 0, "Take: packed is buyBase | count << 8");
        bool old = mk != _ixCurrentKey(uint32(mk >> 16)); // an older version's orders fill at its own fee
        if (old) ixPath[P_OLD_TAKE]++;
        bool buy = pk & 1 == 1;
        IxTakeSums memory s;
        bool long;
        for (uint256 p; p < f.length;) {
            uint256 end = _ixSeg(f, p);
            require(end != 0, "Take: the fills parse to their end with count records (4.4)");
            if (end - p - 4 > 65_535) long = true;
            uint256 kind = uint8(f[p]);
            p += 4;
            if (kind == 0) {
                s.pool = true;
                for (; p < end; p += 9) {
                    _ixPoolFill(mk, uint32(_rd(f, p, 32)), uint8(f[p + 4]), _rd(f, p + 5, 32), buy, s);
                }
            } else {
                s.batch = true;
                while (p < end) {
                    address maker = address(uint160(_rd(f, p, 160)));
                    uint16 slot = uint16(_rd(f, p + 20, 16));
                    uint256 n = uint8(f[p + 22]);
                    if (n > 1) ixPath[P_FILL_SEVERAL]++;
                    p += 23;
                    for (uint256 j; j < n; ++j) {
                        _ixBatchFill(mk, maker, slot, uint8(f[p]), uint8(f[p + 1]), _rd(f, p + 2, 32), buy, s);
                        p += 6;
                    }
                }
            }
        }
        require(s.count == pk >> 8, "Take: the fills parse to their end with count records (4.4)");
        if (long) ixPath[P_FILLS_LONG]++;
        require(baseAmount == s.base, "Take: baseAmount = the records' units x 10^q");
        _ixTakeQuote(c, buy, quote, fee, s);
        if (!buy) require(quote > fee, "Take: a sell receives its quote less the fee, at least a wei");
        if (taker == ixRouter && taker != address(0)) {
            // a router take: paid by its payer's callback or from its account, its output to a recipient or into its
            // account, which no log says; the flows are the payer's and the recipient's, not the router's
            ixTxRouter = true;
            ++ixTxRouterTakes;
            if (old) ixTxRouterOld = true;
        } else if (buy) {
            _ixFlow(taker, _quoteId(c), -int256(quote + fee));
            _ixFlow(taker, _baseId(c), int256(baseAmount));
        } else {
            _ixFlow(taker, _baseId(c), -int256(baseAmount));
            _ixFlow(taker, _quoteId(c), int256(quote - fee));
        }
        ixPath[buy ? P_TAKE_BUY : P_TAKE_SELL]++;
        if (s.pool) ixPath[P_SEG_POOL]++;
        if (s.batch) ixPath[P_SEG_BATCH]++;
        if (s.pool && s.batch) ixPath[P_TAKE_MIXED]++;
        if (s.qs & (s.qs - 1) != 0) ixPath[P_Q_MIXED]++;
        if (s.decades != 0) ixPath[P_TWO_DECADES]++;
        ixTxTaker = taker;
        ixTxTakeKey = mk;
        ixTakes++;
        ixRecords += s.count;
    }

    /// 3: the quote is the exact sum rounded once (up a buy, down a sell), the fee its version's feePpm rounded up.
    function _ixTakeQuote(uint256 c, bool buy, uint256 quote, uint256 fee, IxTakeSums memory s) internal {
        uint256 ppm = _fee(c);
        uint256 q;
        uint256 f;
        if (s.low >= EXP_OFFSET) {
            q = s.sum * 10 ** (s.low - EXP_OFFSET);
            f = _up(q * ppm, 1e6);
        } else {
            uint256 div = 10 ** (EXP_OFFSET - s.low);
            q = buy ? _up(s.sum, div) : s.sum / div;
            f = _up(s.sum * ppm, 1e6 * div);
            if (s.sum % div != 0) ixPath[P_ROUNDED]++;
        }
        require(quote == q, "Take: quote = the exact sum, up for a buy, down for a sell (3, 5.6)");
        require(fee == f, "Take: fee = ceil(exact sum x feePpm / 10^6), the version's feePpm (3, 5.6)");
    }

    /// Adds a fill of `amount` base wei at `tick` to the take's exact sum, kept at the lowest decade met (3), written
    /// from the spec rather than the book's code.
    function _ixAccrue(IxTakeSums memory s, uint256 amount, uint256 tick) internal pure {
        uint256 d = tick / PER_DECADE;
        uint256 v = amount * (MANTISSA_BASE + tick % PER_DECADE);
        if (s.count == 0) {
            (s.sum, s.low) = (v, d);
        } else if (d == s.low) {
            s.sum += v;
        } else if (d > s.low) {
            s.sum += v * 10 ** (d - s.low);
            s.decades++;
        } else {
            s.sum = s.sum * 10 ** (s.low - d) + v;
            s.low = d;
            s.decades++;
        }
        require(s.sum < 1 << 235, "3: the take's exact sum below 2^235 (else AmountOverflow)");
        s.base += amount;
        s.count++;
    }

    /// A pool record (5.2): the position's live order in the take's version on the consumed side, the record's q its
    /// order's, its units within the open units; open -> filled, priced at the order's tick.
    function _ixPoolFill(uint256 mk, uint32 pos, uint256 q, uint256 units, bool buy, IxTakeSums memory s) internal {
        bytes32 k = _ixKey(mk, pos);
        IxPos storage o = ixPos[k];
        require(!o.ended && units != 0 && units <= o.open, "Take: a pool fill within the open units");
        require(o.isBid != buy, "Take: a pool fill on the consumed side");
        require(q == o.q, "Take: a pool record's q is its order's");
        o.open -= uint32(units);
        o.filled += uint32(units);
        uint256 amount = units * 10 ** q;
        IxOrder storage h = ixOrders[k][o.incarnation];
        h.filledTotal += amount;
        h.status = o.open == 0 ? FILLED : PARTIALLY_FILLED;
        if (q != 0) ixPath[P_Q_RECORD]++;
        s.qs |= 1 << q;
        _ixAccrue(s, amount, o.tick);
    }

    /// The end of the fills segment whose header is at `p` (4.4, `kind u8 | len u24`), or 0 unless it is of kind 0 or
    /// 1, not empty, within the fills and its records end at its end (a pool record 9 bytes, a group of n >= 1
    /// records 23 + 6n).
    function _ixSeg(bytes memory f, uint256 p) internal pure returns (uint256 end) {
        if (p + 4 > f.length) return 0;
        uint256 kind = uint8(f[p]);
        uint256 len = _rd(f, p + 1, 24);
        uint256 q = p + 4;
        end = q + len;
        if (kind > 1 || len == 0 || end > f.length) return 0;
        if (kind == 0) return len % 9 == 0 ? end : 0;
        while (q < end) {
            if (q + 23 > end || f[q + 22] == 0) return 0;
            q += 23 + 6 * uint256(uint8(f[q + 22]));
        }
        if (q != end) return 0;
    }

    /// A batch fill record (5.2): `units` of sub-order `i` of the slot in the take's version, on the side the take
    /// consumes, its q the sub-order's, within its open units; open_i -= units in the main word only (the settlement
    /// word keeps base_i), at the sub-order's tick.
    function _ixBatchFill(
        uint256 mk,
        address maker,
        uint16 slot,
        uint256 i,
        uint256 q,
        uint256 units,
        bool buy,
        IxTakeSums memory s
    ) internal {
        bytes32 key = _ixSlotKey(mk, maker, slot);
        IxSlot storage b = ixSlot[key];
        uint256 w = b.word;
        require(i < 4, "Take: a batch record's index below 4");
        require(_isBid(w, i) != buy, "Take: a batch fill of a sub-order on the consumed side");
        uint256 sub = _sub(w, i);
        require(sub != 0 && q == (sub >> 26) & 0x1f, "Take: a batch record's q is its sub-order's");
        require(units != 0 && units <= sub >> 31, "Take: a batch fill within the sub-order's open units");
        IxSubOrder storage h = ixSubOrders[key][i][b.incarnation[i]];
        if (h.filledTotal != 0) ixPath[P_FILL_AGAIN]++;
        b.word = w - (units << (2 + 61 * i + 31));
        uint256 amount = units * 10 ** q;
        h.filledTotal += amount;
        h.status = _sub(b.word, i) >> 31 == 0 ? FILLED : PARTIALLY_FILLED;
        if (q != 0) ixPath[P_Q_RECORD]++;
        s.qs |= 1 << q;
        _ixAccrue(s, amount, sub & TICK_MASK);
    }

    // ------------------------------------------------------------------ batches

    /// What one BatchUpdated settles, claims and rests (3), the words the rule expects (5.2), and what it moves (5.4).
    struct IxSlotOp {
        uint256 kind;
        uint256 acted;
        uint256 settle;
        uint256 claim;
        uint256 rest;
        uint256 expW;
        uint256 expS;
        bool rebuilt; // the settlement word rebuilt from USED (a post, a replace of a slot with nothing live)
        uint256 fees; // Σ fee_i, each floored
        uint256 quoteIn;
        uint256 baseIn;
        uint256 quoteOut;
        uint256 baseOut;
    }

    /// BatchUpdated (5.2): the slot of the version its market key names, W and B its words before (0 unseen), `word`
    /// and `set` the event's. The sets S, K, R from the kind, W, B and acted (3); S and K paid each on its sub-order's
    /// side in W (D_i) at W's sub-orders and B's bases, R escrowed each on the event word's side (D_i of `word`) at the
    /// event word's sub-orders, each sub-order rounded alone;
    /// the summed fee's part floored once at the version's share, the pot the rest; the words rebuilt from W and B (2)
    /// must be the event's, the settlement word whole. A post, a replace and a modify rest in the market's current
    /// version only; a cancel and a claim settle in any. History (5.3) and queue ordinals (7) follow.
    function _ixBatchUpdated(address maker, uint256 pk, uint256 word, uint256 set) internal {
        require(pk & ~BU_FIELDS == 0, "4.2: BatchUpdated's packed bits outside its fields are zero");
        uint256 mk = (pk >> 144) & MK_MASK;
        uint16 slot = uint16(pk >> 128);
        uint256 c = ixC[mk];
        require(c != 0, "BatchUpdated in a version of a listed market");
        uint32 id = uint32(mk >> 16);
        bytes32 key = _ixSlotKey(mk, maker, slot);
        IxSlot storage b = ixSlot[key];
        uint256 pw = b.word;
        uint256 ps = b.set;
        IxSlotOp memory o = _ixSlotSets(pk & 0x7, (pk >> 8) & 0xf, pw, ps, word);
        if (o.rest != 0) {
            require(mk == _ixCurrentKey(id), "3: a batch rests in its market's current version");
            if (o.kind <= K_REPLACE) {
                // the slot number live in an older version: two slots, one in each (1.5)
                for (uint256 v = 1; v < _version(c); ++v) {
                    bytes32 ok = keccak256(abi.encode(_mk(id, v), maker, slot, "slot"));
                    if (ixBatchSeen[ok] && _liveMask(ixSlot[ok].word) != 0) {
                        ixPath[P_SLOT_OVER_OLD]++;
                        break;
                    }
                }
            }
        } else if (mk != _ixCurrentKey(id)) {
            ixPath[P_OLD_BATCH]++;
        }
        require(
            word & 1 == 0 && word & W_USED != 0 && word >> 250 == 0,
            "2: a written main word: bit 0 clear, USED, bits 250-255 zero"
        );
        for (uint256 s; s < 4; ++s) {
            if (_sub(word, s) == 0) require(!_isBid(word, s), "2: an empty sub-order's side is 0");
        }
        require(set & S_USED != 0 && (set >> 120) & ((1 << 135) - 1) == 0, "2: a settlement word: USED, 120-254 zero");
        _ixSlotPaths(c, o, pw, ps, word);
        for (uint256 i; i < 4; ++i) {
            _ixSlotStep(key, c, o, i, pw, ps, word);
        }
        require(o.expW == word, "5.2: BatchUpdated's word is the rule's from the words before");
        require(o.expS == set, "2, 5.2: BatchUpdated's set is the rule's from the words before");
        for (uint256 i; i < 4; ++i) {
            if (_sub(word, i) == 0 && (set >> (30 * i)) & BASE_MASK != 0) {
                ixPath[P_LEFT_BASE]++; // 2: an empty sub-order's base, left over
                break;
            }
        }
        uint256 part = o.fees * _share(c) / 10_000;
        ixPot[_quoteId(c)] += o.fees - part;
        if (o.fees != 0 && _share(c) == 0) ixPath[P_SHARE_ZERO]++;
        _ixFlow(maker, _quoteId(c), int256(o.quoteIn + part) - int256(o.quoteOut));
        _ixFlow(maker, _baseId(c), int256(o.baseIn) - int256(o.baseOut));
        b.word = word;
        b.set = set;
        b.updates++;
        ixBatchUpdates++;
    }

    /// The sets of 3 from the kind, acted and the words before (each check the book's refusal would have made), and
    /// the words the rule starts from: the main word USED with the event word's side bits for a post or replace,
    /// else W; the settlement word USED alone for a post and a replace of a slot with nothing live (rebuilt), else B.
    function _ixSlotSets(uint256 kind, uint256 acted, uint256 pw, uint256 ps, uint256 word)
        internal
        pure
        returns (IxSlotOp memory o)
    {
        require(kind <= K_CLAIM, "4.2: BatchUpdated's kind 0 .. 4");
        o.kind = kind;
        o.acted = acted;
        uint256 live = _liveMask(pw);
        require(acted != 0, "4.2: BatchUpdated acts on a sub-order");
        if (kind == K_POST || kind == K_REPLACE) {
            if (kind == K_POST) require(live == 0, "BatchUpdated: a post into a slot with nothing live (SlotBusy)");
            o.settle = live;
            o.rest = acted;
            // the sides being rested; each empty index is 0. The bodies are written by the walk.
            o.expW = W_USED | (word & SIDES_MASK);
            o.rebuilt = live == 0;
            o.expS = live == 0 ? S_USED : ps;
            return o;
        }
        o.expW = pw;
        o.expS = ps;
        if (kind == K_MODIFY) {
            require(live != 0, "BatchUpdated: a modify of a slot with a live sub-order (NoOrder)");
            o.settle = acted & live;
            o.rest = acted;
        } else if (kind == K_CANCEL) {
            require(acted & ~live == 0, "BatchUpdated: a cancel's sub-orders are live (NoOrder)");
            o.settle = acted;
        } else {
            require(acted == _filledMask(pw, ps), "BatchUpdated: a claim pays every filled sub-order");
            o.claim = acted;
        }
    }

    /// The call paths of 4.3 an operation takes.
    function _ixSlotPaths(uint256 c, IxSlotOp memory o, uint256 pw, uint256 ps, uint256 word) internal {
        uint256 live = _liveMask(pw);
        if (o.kind == K_POST) {
            ixPath[pw == 0 ? P_POST_FRESH : P_POST_USED]++;
            if ((word & SIDES_MASK) != 0) ixPath[P_POST_BIDS]++;
        } else if (o.kind == K_REPLACE) {
            // A flip is a live sub-order rested again on the other side. An index that was empty, or whose side
            // bit cleared because the order was settled, is not a flip: the side of what still rests was kept.
            bool flipped;
            for (uint256 i; i < 4; ++i) {
                if (_sub(word, i) != 0 && _sub(pw, i) != 0 && _isBid(word, i) != _isBid(pw, i)) flipped = true;
            }
            ixPath[live == 0 ? P_REPLACE_EMPTY : flipped ? P_REPLACE_FLIP : P_REPLACE]++;
        } else if (o.kind == K_MODIFY) {
            if (o.acted & _filledMask(pw, ps) != 0) ixPath[P_BMODIFY_FILLS]++;
            if (o.acted & ~live != 0) ixPath[P_BMODIFY_EMPTY]++;
            if (live & ~o.acted != 0) ixPath[P_BMODIFY_SUBSET]++;
            if (_spacing(c) != 1) ixPath[P_SPACED_BMODIFY]++;
        } else if (o.kind == K_CANCEL) {
            ixPath[live & ~o.acted != 0 ? P_BCANCEL_SOME : P_BCANCEL_ALL]++;
        } else {
            for (uint256 i; i < 4; ++i) {
                if ((o.claim >> i) & 1 == 1) ixPath[_sub(pw, i) >> 31 != 0 ? P_BCLAIM_KEPT : P_BCLAIM_EMPTIED]++;
            }
        }
        if (o.kind <= K_REPLACE && _spacing(c) != 1) ixPath[P_SPACED_POST]++;
    }

    /// Index `i` of an operation (5.2, 3): S or K pays its fills (base_i - open_i) x 10^q (a feeDown each at the
    /// version's fee, floored; an ask's quoteDown, a bid's base) and moves base_i to open_i, S refunds the open amount
    /// (an ask's base, a bid's quoteDown) and empties it (its base left), K keeps it resting or empties it with nothing
    /// open (its base left), R checks and escrows the event word's sub-order (an ask's stored base, a bid's quoteUp)
    /// with base_i := its units; with its history (5.3) and queue ordinal (7).
    function _ixSlotStep(bytes32 key, uint256 c, IxSlotOp memory o, uint256 i, uint256 pw, uint256 ps, uint256 word)
        internal
    {
        bool s = (o.settle >> i) & 1 == 1;
        bool k = (o.claim >> i) & 1 == 1;
        bool r = (o.rest >> i) & 1 == 1;
        if (!s && !k && !r) return;
        IxSlot storage b = ixSlot[key];
        uint256 p = _sub(pw, i);
        uint256 next = p;
        uint256 base = (ps >> (30 * i)) & BASE_MASK;
        uint256 nextBase = base;
        if (s || k) {
            uint256 tick = p & TICK_MASK;
            uint256 unit = 10 ** ((p >> 26) & 0x1f);
            uint256 open = p >> 31;
            require(base >= open, "2: a live sub-order's base is at least its open units");
            uint256 fills = (base - open) * unit;
            if (fills != 0) {
                o.fees += _feeDown(fills, tick, _fee(c));
                if (_isBid(pw, i)) o.baseIn += fills;
                else o.quoteIn += _quoteDown(fills, tick);
            }
            nextBase = open;
            if (open == 0) next = 0;
            if (s) {
                if (open != 0) {
                    if (_isBid(pw, i)) o.quoteIn += _quoteDown(open * unit, tick);
                    else o.baseIn += open * unit;
                }
                next = 0;
            }
            IxSubOrder storage h = ixSubOrders[key][i][b.incarnation[i]];
            h.claimed += fills;
            if (next == 0) h.status = h.filledTotal == 0 ? CANCELLED_ : SETTLED;
        }
        if (r) (next, nextBase) = _ixRest(key, c, o, i, p, base, pw, word);
        uint256 low = 2 + 61 * i;
        o.expW = (o.expW & ~(SUB_MASK << low)) | (next << low);
        o.expW = _setSide(o.expW, i, next != 0 && (r ? _isBid(word, i) : _isBid(pw, i)));
        if (next != 0) o.expS = (o.expS & ~(BASE_MASK << (30 * i))) | (nextBase << (30 * i));
        if (next == 0) b.queue[i] = 0; // 7.1: no place
    }

    /// R at index `i` (5.2, 5.3, 7): the event word's sub-order, checked as a maker's order (a maker tick, q and units
    /// of 1.2, worth minQuote; a modify's not its sub-order's tick and open amount unless the sub-order has fills to
    /// pay, base_i != open_i: then it is kept, and a kept bid gets back the rounding between its refund, rounded down,
    /// and its escrow, rounded up, so no escrow moves for it) and escrowed; a new incarnation unless a modify
    /// continues a live one; its queue ordinal kept iff it rests at its tick on its side with no more than its open
    /// amount.
    function _ixRest(
        bytes32 key,
        uint256 c,
        IxSlotOp memory o,
        uint256 i,
        uint256 p,
        uint256 base,
        uint256 pw,
        uint256 word
    ) internal returns (uint256 n, uint256 units) {
        IxSlot storage b = ixSlot[key];
        n = _sub(word, i);
        uint256 tick = n & TICK_MASK;
        uint256 q = (n >> 26) & 0x1f;
        units = n >> 31;
        _ixUnitsOk(q, units);
        uint256 stored = units * 10 ** q;
        uint256 openBefore = (p >> 31) * 10 ** ((p >> 26) & 0x1f);
        require(_makerTick(c, tick), "BatchUpdated: a rested sub-order on a maker tick (1.2)");
        require(_worthMin(c, tick, stored), "BatchUpdated: a rested sub-order worth minQuote (1.2)");
        // A modify that keeps the tick, the open amount and the side, and has no fills, is NoChange. A side change
        // is a different order: settled on the old side, escrowed on the new one (OloBookBatches).
        if (o.kind == K_MODIFY && tick == (p & TICK_MASK) && stored == openBefore && _isBid(word, i) == _isBid(pw, i)) {
            require(p != 0 && base != p >> 31, "BatchUpdated: a modify changes a named sub-order or pays its fills");
            ixPath[P_KEPT_BMODIFY]++;
            if (_isBid(word, i)) {
                uint256 back = _quoteUp(stored, tick) - _quoteDown(stored, tick);
                o.quoteIn += back;
                if (back != 0) ixPath[P_KEPT_GIVEBACK]++;
            }
        }
        if (_isBid(word, i)) o.quoteOut += _quoteUp(stored, tick);
        else o.baseOut += stored;
        if (q != 0) ixPath[P_Q_SUB]++;
        if (_minQuote(c) == 0) ixPath[P_MIN_QUOTE_ZERO]++;
        if (p == 0 && base != 0 && !o.rebuilt) ixPath[P_LEFT_BASE_RESTED]++;
        bool keep = p != 0 && _isBid(pw, i) == _isBid(word, i) && tick == p & TICK_MASK && stored <= openBefore;
        if (!keep) b.queue[i] = ixLogOrdinal | i;
        if (o.kind == K_MODIFY && p != 0) {
            IxSubOrder storage h = ixSubOrders[key][i][b.incarnation[i]];
            h.mods++;
            h.status = h.filledTotal == 0 ? OPEN : PARTIALLY_FILLED;
            return (n, units);
        }
        uint32 inc = ++b.incarnation[i];
        ixSubOrders[key][i][inc] = IxSubOrder(uint32(tick), stored, 0, 0, 0, OPEN);
    }

    /// The key of `maker`'s batch slot `slot` in version `version` of market `mid` (5.1).
    function _ixSlotKeyOf(uint32 mid, uint16 version, address maker, uint16 slot) internal pure returns (bytes32) {
        return keccak256(abi.encode(_mk(mid, version), maker, slot, "slot"));
    }

    /// The queue ordinal of 7 of sub-order `i` of a slot of version `version` (0: it has no place).
    function _ixQueueOf(uint32 mid, uint16 version, address maker, uint16 slot, uint256 i)
        internal
        view
        returns (uint256)
    {
        return ixSlot[_ixSlotKeyOf(mid, version, maker, slot)].queue[i];
    }

    /// The queue ordinal of 7 of the pool order in a position of version `version` (0: none).
    function _ixPoolQueueOf(uint32 mid, uint16 version, uint32 pos) internal view returns (uint256) {
        return ixPos[keccak256(abi.encode(_mk(mid, version), pos))].queue;
    }

    /// Sub-order `i`'s 61 bits of a main word.
    function _sub(uint256 w, uint256 i) internal pure returns (uint256) {
        return (w >> (2 + 61 * i)) & SUB_MASK;
    }

    /// Sub-order `i`'s side: bit 246 + i, 1 a bid.
    function _isBid(uint256 w, uint256 i) internal pure returns (bool) {
        return (w >> (BATCH_SIDES + i)) & 1 == 1;
    }

    /// `w` with sub-order `i`'s side set (`bid`) or cleared.
    function _setSide(uint256 w, uint256 i, bool bid) internal pure returns (uint256) {
        uint256 bit = uint256(1) << (BATCH_SIDES + i);
        return bid ? w | bit : w & ~bit;
    }

    /// ProprietaryListerSet: the owner allows or withdraws `lister`.
    function _ixProprietaryLister(address lister, bool allowed) internal {
        require(lister != address(0), "ProprietaryListerSet: a lister");
        if (!ixListerSeen[lister]) {
            ixListerSeen[lister] = true;
            ixListers.push(lister);
        }
        ixProprietaryLister[lister] = allowed;
    }

    /// ProprietaryMarketListed: the market just listed with bit 170 set, by an allowed lister, naming its policy.
    function _ixProprietaryListed(uint32 id, address lister, address policy) internal {
        require(id != 0 && id == ixProprietaryPending, "ProprietaryMarketListed: the proprietary market just listed");
        require(ixProprietaryLister[lister], "ProprietaryMarketListed: a lister the owner allowed");
        require(policy != address(0), "ProprietaryMarketListed: a policy");
        ixProprietaryPolicy[id] = policy;
        ixProprietaryPending = 0;
    }

    /// The indices of the sub-orders that are not empty.
    function _liveMask(uint256 w) internal pure returns (uint256 m) {
        for (uint256 i; i < 4; ++i) {
            if (_sub(w, i) != 0) m |= 1 << i;
        }
    }

    /// The live indices whose base is not their open units: fills to pay (2).
    function _filledMask(uint256 w, uint256 set) internal pure returns (uint256 m) {
        for (uint256 i; i < 4; ++i) {
            uint256 sub = _sub(w, i);
            if (sub != 0 && (set >> (30 * i)) & BASE_MASK != sub >> 31) m |= 1 << i;
        }
    }

    // ------------------------------------------------------------------ the router (4.5)

    /// A withdrawal from the router's book account in this transaction: its Swept accounts for a sweep's; what is left
    /// is a route's leftover given back (`_ixEndTx`).
    function _ixRouterMove(address token, int256 amount) internal {
        ixTxRouter = true;
        if (amount == 0) return;
        if (ixRouterTx[token] == 0) {
            bool listed;
            for (uint256 i; i < ixRouterTxTokens.length; ++i) {
                if (ixRouterTxTokens[i] == token) listed = true;
            }
            if (!listed) ixRouterTxTokens.push(token);
        }
        ixRouterTx[token] += amount;
    }

    function _ixApplyRouter(bytes32 t, bytes32[] memory topics, bytes memory data) internal {
        ixTxRouter = true;
        if (t == SWEPT) {
            (uint256 account, uint256 wallet) = abi.decode(data, (uint256, uint256));
            address token = _addr(topics[1]);
            if (account != 0) {
                // its own Withdraw(router, token, to, account), the router's last withdrawal; what the router withdrew
                // before it in the transaction is a route's leftover given back (`_ixEndTx`)
                require(
                    ixRouterLastToken == token && ixRouterLastTo == _addr(topics[2]) && ixRouterLastAmount == account,
                    "4.5: a sweep's Swept follows its own Withdraw of its account amount"
                );
                ixRouterTx[token] += int256(account);
                ixRouterLastAmount = 0;
            }
            // the wallet part: a token transfer from the router's wallet to `to`
            if (wallet != 0 && token != address(0) && ixTokenId[token] != 0) {
                _ixFlow(_addr(topics[2]), ixTokenId[token], int256(wallet));
            }
            ixSweeps++;
            if (account != 0) ixPath[P_SWEPT_ACCOUNT]++;
            if (wallet != 0) ixPath[P_SWEPT_WALLET]++;
        } else {
            revert("a router event OLO_INDEXING 4.5 does not list");
        }
    }

    // ===================================================================== verifying

    /// Compares everything the replay rebuilt with the chain (see the contract's notice).
    function _ixVerify() internal view {
        IOloBook book = IOloBook(ixBook);
        for (uint256 i; i < ixPosKeys.length; ++i) {
            _ixVerifyPos(book, ixPosKeys[i]);
        }
        for (uint256 i; i < ixBatchKeys.length; ++i) {
            _ixVerifyBatch(book, ixBatchKeys[i]);
        }
        require(book.marketCount() == ixMarketCount, "1.1: marketCount");
        require(MarketWord.unwrap(book.configOf(ixMarketCount + 1)) == 0, "1.1: configOf an id never listed is zero");
        for (uint32 id = 1; id <= ixMarketCount; ++id) {
            _ixVerifyMarket(book, id);
        }
        require(book.tokenCount() == ixTokenCount, "1.3: token count");
        for (uint256 id = ixTokenBase + 1; id <= ixTokenCount; ++id) {
            require(book.tokenId(ixToken[id]) == id && book.tokenAddr(id) == ixToken[id], "1.3: token ids");
            uint256 pot = book.balanceOf(id, address(0));
            if (pot != ixPot[id]) {
                revert(
                    string.concat(
                        "5.5: the fee pot of token ",
                        IXVM.toString(id),
                        ": chain ",
                        IXVM.toString(pot),
                        " rebuilt ",
                        IXVM.toString(ixPot[id])
                    )
                );
            }
            // _accounts: slot 6, the pot is owner 0's account, key tokenId
            uint256 aw = uint256(IXVM.load(ixBook, keccak256(abi.encode(id, uint256(6)))));
            require(aw & POT_MASK == pot, "2: the account word of the pot (amount 0-254)");
            if (ixRouter != address(0)) {
                // 4.5: the router's book account is the chain's (5.2); its word under key id | router << 32 holds it
                uint256 key = id | (uint256(uint160(ixRouter)) << 32);
                uint256 rw = uint256(IXVM.load(ixBook, keccak256(abi.encode(key, uint256(6)))));
                require(rw & ((1 << 128) - 1) == book.balanceOf(id, ixRouter), "2: the router's account word (0-127)");
            }
        }
        require(book.listingFeeCurrent() == ixListingFee, "listingFeeCurrent");
        // at least: native currency forced in (no log) is in the balance too, until collectFees(address(0)) pays it out
        require(
            ixBook.balance >= ixNativeFees, "5.2: the book's native balance is at least the listing fees not collected"
        );
        _ixVerifyDefaults(book);
        require(book.feeRecipient() == ixFeeRecipient, "feeRecipient");
        require(book.pendingOwner() == ixPendingOwner, "pendingOwner");
        if (ixOwner != address(0)) require(book.owner() == ixOwner, "owner");
        for (uint256 i; i < ixListers.length; ++i) {
            address lister = ixListers[i];
            require(
                book.canListProprietaryMarkets(lister) == ixProprietaryLister[lister],
                "canListProprietaryMarkets follows ProprietaryListerSet"
            );
        }
    }

    /// A market (1.1, 2): its current C is `configOf(id)` and the registry word at slot 10 + id, its K the current C
    /// without its tag; its listing word holds its id; `makerShareOf` of its K and its current C is (share, true,
    /// true), of each older version's C (0, true, false), of its K under another id (0, false, false); positions the
    /// logs never named are zero in every version.
    function _ixVerifyMarket(IOloBook book, uint32 id) internal view {
        IxMarket storage mk = ixMarket[id];
        uint256 cur = ixC[_mk(id, mk.current)];
        require(MarketWord.unwrap(book.configOf(id)) == cur && cur >> 224 == id, "1.1: configOf(id) is the current C");
        require(
            uint256(IXVM.load(ixBook, bytes32(MARKETS_SLOT + id))) == cur,
            "2: the registry word at slot 10 + id is the current C"
        );
        require(cur & KEY_MASK == mk.k, "1.1: the current C's key is the market's K");
        (uint16 bps, bool listed, bool active) = book.makerShareOf(MarketWord.wrap(mk.k));
        require(listed && active && bps == _share(cur), "2: makerShareOf(K) is the current version's share");
        (bps, listed, active) = book.makerShareOf(MarketWord.wrap(cur));
        require(listed && active && bps == _share(cur), "2: makerShareOf(the current C) is its share");
        uint256 lw = uint256(IXVM.load(ixBook, keccak256(abi.encodePacked(bytes28(uint224(mk.listing)), uint8(4)))));
        require(lw == id, "2: the listing word (keccak256(listing parameters bytes 4-31 | 0x04)) holds the id");
        require(
            book.marketIdGivenListingWord(MarketWord.wrap(mk.listing)) == id,
            "marketIdGivenListingWord: the id of the listing parameters"
        );
        bool proprietary = (cur >> 170) & 1 == 1;
        require(proprietary == (ixProprietaryPolicy[id] != address(0)), "a proprietary market names its policy");
        if (proprietary) {
            require(
                book.proprietaryMarketPolicy(id) == ixProprietaryPolicy[id],
                "proprietaryMarketPolicy is the ProprietaryMarketListed policy"
            );
        }
        // a K with this market's parameters and another id names no market (1.1, 2)
        MarketWord other = MarketWord.wrap((mk.k & ~ID_FIELD) | (uint256(ixMarketCount + 1) << 224));
        (bps, listed, active) = book.makerShareOf(other);
        require(!listed && !active && bps == 0, "2: makerShareOf a K with another id is (0, false, false)");
        for (uint256 v = 1; v <= mk.current; ++v) {
            uint256 c = ixC[_mk(id, v)];
            require(_version(c) == v && c & KEY_MASK == mk.k, "1.1: each version's C: its version, the market's K");
            if (v < mk.current) {
                (bps, listed, active) = book.makerShareOf(MarketWord.wrap(c));
                require(listed && !active && bps == 0, "2: makerShareOf an older version's C is (0, true, false)");
            }
            // positions the logs never named are never written
            for (uint32 q; q < 2; ++q) {
                uint32 pos = 4_000_000 + q;
                if (!ixPosSeen[keccak256(abi.encode(_mk(id, v), pos))]) {
                    require(book.orderWord(MarketWord.wrap(c), pos) == 0, "a position the logs never named is zero");
                }
            }
        }
    }

    /// The global share and floor (`pairDefaultsOf` of any pair, slot 1 bits 192-215 and slot 2 bits 160-175) and each
    /// pair a Pair* event named (`pairDefaultsOf` and its word at slot 7: floorPpm 0-23 | FLOOR_SET 24 | makerBps 32-45
    /// | SHARE_SET 46), as the replay left them (2, 5.1).
    function _ixVerifyDefaults(IOloBook book) internal view {
        (, uint24 gFloor,,, uint16 gBps,) = book.pairDefaultsOf(address(0), address(1));
        require(gFloor == ixGlobalFloor && gBps == ixGlobalShare, "pairDefaultsOf: the global floor and share");
        uint256 s1 = uint256(IXVM.load(ixBook, bytes32(uint256(1))));
        uint256 s2 = uint256(IXVM.load(ixBook, bytes32(uint256(2))));
        require((s1 >> 192) & 0xffffff == ixGlobalFloor, "2: the global floor, slot 1 bits 192-215");
        require((s2 >> 160) & 0xffff == ixGlobalShare, "2: the global share, slot 2 bits 160-175");
        for (uint256 i; i < ixPairTokens.length; i += 2) {
            address t0 = ixPairTokens[i];
            address t1 = ixPairTokens[i + 1];
            IxPair storage pr = ixPairs[_pairKey(t0, t1)];
            (uint24 floor,, bool floorSet, uint16 bps,, bool shareSet) = book.pairDefaultsOf(t1, t0);
            require(
                floorSet == pr.floorSet && floor == (pr.floorSet ? pr.floor : ixGlobalFloor),
                "pairDefaultsOf: a pair's floor (either token order)"
            );
            require(
                shareSet == pr.shareSet && bps == (pr.shareSet ? pr.share : ixGlobalShare),
                "pairDefaultsOf: a pair's share (either token order)"
            );
            uint256 w = uint256(IXVM.load(ixBook, keccak256(abi.encode(t1, keccak256(abi.encode(t0, uint256(7)))))));
            uint256 want = uint256(pr.floor) | (pr.floorSet ? 1 << 24 : 0) | (uint256(pr.share) << 32)
                | (pr.shareSet ? 1 << 46 : 0);
            require(w == want, "2: the pair word (slot 7, token0 then token1)");
        }
    }

    function _ixVerifyPos(IOloBook book, bytes32 k) internal view {
        uint256 c = ixC[ixKeyMarket[k]];
        uint32 pos = ixKeyPos[k];
        IxPos storage p = ixPos[k];
        uint256 want = _ixWord(p);
        uint256 got = book.orderWord(MarketWord.wrap(c), pos);
        if (got != want) {
            revert(
                string.concat(
                    "position word of market key ",
                    IXVM.toString(ixKeyMarket[k]),
                    " pos ",
                    IXVM.toString(uint256(pos)),
                    ": chain ",
                    IXVM.toString(bytes32(got)),
                    " rebuilt ",
                    IXVM.toString(bytes32(want))
                )
            );
        }
        uint256 slot = uint256(keccak256(abi.encodePacked(c, pos, uint8(1))));
        require(uint256(IXVM.load(ixBook, bytes32(slot))) == got, "1.4: the position's storage slot");
        if (p.incarnation != 0) {
            // the market's K alone, and its version's C under another id, name no position (1.1, 1.4)
            require(book.orderWord(MarketWord.wrap(c & KEY_MASK), pos) == 0, "1.4: K alone names no version");
            uint256 other = (c & ~ID_FIELD) | (uint256(ixMarketCount + 1) << 224);
            require(book.orderWord(MarketWord.wrap(other), pos) == 0, "1.1: a C with another id names no market");
        }
        // orderOf decodes a live word in base wei (2)
        (uint256 t, uint256 open, uint256 filled, bool isBid, address owner) = book.orderOf(MarketWord.wrap(c), pos);
        if (!p.ended && uint256(p.open) + p.filled != 0) {
            uint256 unit = 10 ** p.q;
            require(
                t == p.tick && open == uint256(p.open) * unit && filled == uint256(p.filled) * unit && isBid == p.isBid
                    && owner == p.owner,
                "2: orderOf, in base wei"
            );
            require(p.queue != 0, "7: a live pool order has a queue place");
        } else {
            require(t == 0 && open == 0 && filled == 0 && !isBid && owner == address(0), "2: orderOf of no order");
        }
        // 5.3: every incarnation's history agrees with its amounts
        for (uint32 n = 1; n <= p.incarnation; ++n) {
            IxOrder storage o = ixOrders[k][n];
            bool current = n == p.incarnation;
            uint256 unclaimed = current ? uint256(p.filled) * 10 ** p.q : 0;
            require(o.claimed + unclaimed == o.filledTotal, "5.3: claimed and unclaimed fills sum to the fills");
            if (!current || p.ended) {
                require(o.status == CLAIMED_ || o.status == CANCELLED_, "5.3: an ended order is claimed or cancelled");
                require(o.status == CANCELLED_ || o.filledTotal != 0, "5.3: a claimed order filled");
            } else if (p.open != 0) {
                require(o.status == (o.filledTotal == 0 ? OPEN : PARTIALLY_FILLED), "5.3: an open order's status");
            } else {
                require(o.status == FILLED && p.filled != 0, "5.3: a filled order waits for its claim");
            }
        }
    }

    /// A batch slot: `batchOf` and its two raw slots (1.5), under its version's C, are the rebuilt words; each index's
    /// history (5.3) and queue ordinal (7) agree with them.
    function _ixVerifyBatch(IOloBook book, bytes32 k) internal view {
        IxSlot storage b = ixSlot[k];
        uint256 c = ixC[ixKeyMarket[k]];
        address maker = ixKeyMaker[k];
        uint16 slot = ixKeySlot[k];
        (uint256 got, uint256 gotSet) = book.batchOf(MarketWord.wrap(c), maker, slot);
        if (got != b.word || gotSet != b.set) {
            revert(
                string.concat(
                    "batch slot words of slot ",
                    IXVM.toString(uint256(slot)),
                    ": chain ",
                    IXVM.toString(bytes32(got)),
                    " ",
                    IXVM.toString(bytes32(gotSet)),
                    " rebuilt ",
                    IXVM.toString(bytes32(b.word)),
                    " ",
                    IXVM.toString(bytes32(b.set))
                )
            );
        }
        bytes32 raw = keccak256(abi.encodePacked(c, maker, slot, uint8(2)));
        require(uint256(IXVM.load(ixBook, raw)) == got, "1.5: the slot's main word, keccak256(C | maker | slot | 0x02)");
        require(uint256(IXVM.load(ixBook, bytes32(uint256(raw) + 1))) == gotSet, "1.5: the settlement word, key + 1");
        for (uint256 i; i < 4; ++i) {
            uint256 sub = _sub(b.word, i);
            require((sub == 0) == (b.queue[i] == 0), "7: a sub-order has a queue place iff it is not empty");
            uint256 unit = 10 ** ((sub >> 26) & 0x1f);
            uint256 open = sub >> 31;
            uint256 base = (b.set >> (30 * i)) & BASE_MASK;
            for (uint32 n = 1; n <= b.incarnation[i]; ++n) {
                IxSubOrder storage h = ixSubOrders[k][i][n];
                bool current = n == b.incarnation[i] && sub != 0;
                uint256 unclaimed = current ? (base - open) * unit : 0;
                require(h.claimed + unclaimed == h.filledTotal, "5.3: claimed and unclaimed fills sum to the fills");
                if (!current) {
                    require(h.status == (h.filledTotal == 0 ? CANCELLED_ : SETTLED), "5.3: an ended sub-order's status");
                } else if (open != 0) {
                    require(
                        h.status == (h.filledTotal == 0 ? OPEN : PARTIALLY_FILLED), "5.3: an open sub-order's status"
                    );
                } else {
                    require(h.status == FILLED && base > open, "5.3: a filled sub-order waits for its claim");
                }
            }
        }
    }

    /// 5.1's rebuilt position word.
    function _ixWord(IxPos storage p) internal view returns (uint256) {
        return (p.ended ? 0 : uint256(p.tick) | (uint256(p.q) << 26)) | (uint256(p.open) << 33)
            | (uint256(p.filled) << 63) | (p.isBid ? 1 << 93 : 0) | (p.used ? USED : 0)
            | (uint256(uint160(p.owner)) << 96);
    }

    /// How many pool orders and batch sub-orders (every incarnation) are in each status of 5.3 (index: the status), for
    /// summaries.
    function _ixStatusCounts() internal view returns (uint256[6] memory pool, uint256[6] memory batch) {
        for (uint256 i; i < ixPosKeys.length; ++i) {
            bytes32 k = ixPosKeys[i];
            for (uint32 n = 1; n <= ixPos[k].incarnation; ++n) {
                pool[ixOrders[k][n].status]++;
            }
        }
        for (uint256 i; i < ixBatchKeys.length; ++i) {
            bytes32 k = ixBatchKeys[i];
            for (uint256 j; j < 4; ++j) {
                for (uint32 n = 1; n <= ixSlot[k].incarnation[j]; ++n) {
                    batch[ixSubOrders[k][j][n].status]++;
                }
            }
        }
    }

    // ===================================================================== keys, config, money and bytes

    function _ixFlow(address actor, uint256 tokenId, int256 amount) internal {
        if (amount == 0) return;
        for (uint256 i; i < ixFlows.length; ++i) {
            if (ixFlows[i].actor == actor && ixFlows[i].tokenId == tokenId) {
                ixFlows[i].amount += amount;
                return;
            }
        }
        ixFlows.push(IxFlow(actor, tokenId, amount));
    }

    /// A position's key: (market key, pos).
    function _ixKey(uint256 mk, uint32 pos) internal returns (bytes32 k) {
        k = keccak256(abi.encode(mk, pos));
        if (!ixPosSeen[k]) {
            ixPosSeen[k] = true;
            ixPosKeys.push(k);
            ixKeyMarket[k] = mk;
            ixKeyPos[k] = pos;
        }
    }

    /// A batch slot's key: (market key, maker, slot).
    function _ixSlotKey(uint256 mk, address maker, uint16 slot) internal returns (bytes32 k) {
        k = keccak256(abi.encode(mk, maker, slot, "slot"));
        if (!ixBatchSeen[k]) {
            ixBatchSeen[k] = true;
            ixBatchKeys.push(k);
            ixKeyMarket[k] = mk;
            ixKeyMaker[k] = maker;
            ixKeySlot[k] = slot;
        }
    }

    /// 1.3: the n-th distinct token among MarketListed's (base, quote), in log order, is id n.
    function _ixRegister(address token) internal returns (uint256 id) {
        id = ixTokenId[token];
        if (id == 0) {
            id = ++ixTokenCount;
            ixTokenId[token] = id;
            ixToken[id] = token;
        }
    }

    /// A market key: id << 16 | version (C's top 48 bits).
    function _mk(uint32 id, uint256 version) internal pure returns (uint256) {
        return (uint256(id) << 16) | version;
    }

    /// The market key of market `id`'s current version (0 for an id never listed).
    function _ixCurrentKey(uint32 id) internal view returns (uint256) {
        return ixMarket[id].k == 0 ? 0 : _mk(id, ixMarket[id].current);
    }

    /// The market key of a maker event's `packed` (4.1: bits 176-223, the version 176-191, the id 192-223).
    function _ixMarketOf(uint256 pk) internal pure returns (uint256) {
        return (pk >> 176) & MK_MASK;
    }

    /// An indexed uint32 topic (a market id).
    function _id(bytes32 topic) internal pure returns (uint32) {
        require(uint256(topic) >> 32 == 0, "an indexed uint32");
        return uint32(uint256(topic));
    }

    /// An indexed uint48 topic (a market key).
    function _mkTopic(bytes32 topic) internal pure returns (uint256) {
        require(uint256(topic) >> 48 == 0, "an indexed uint48");
        return uint256(topic);
    }

    // C's fields (1.1): baseId 0-31 | quoteId 32-63 | spacing 64-73 | minQuote 74-169 | proprietary 170 |
    // 171-173 zero | makerBps 174-187
    // | feePpm 188-207 | version 208-223 | marketId 224-255, read here from the spec's bit ranges rather than the book's
    // library, so a layout that drifts from 1.1 fails the replay

    function _baseId(uint256 c) internal pure returns (uint256) {
        return c & 0xffffffff;
    }

    function _quoteId(uint256 c) internal pure returns (uint256) {
        return (c >> 32) & 0xffffffff;
    }

    /// The maker tick spacing: 1, 10, 100 or 1000 (6, 5, 4 or 3 significant figures).
    function _spacing(uint256 c) internal pure returns (uint256) {
        return (c >> 64) & 0x3ff;
    }

    function _minQuote(uint256 c) internal pure returns (uint256) {
        return (c >> 74) & ((1 << 96) - 1);
    }

    /// The version's maker share, bps.
    function _share(uint256 c) internal pure returns (uint256) {
        return (c >> 174) & 0x3fff;
    }

    function _fee(uint256 c) internal pure returns (uint256) {
        return (c >> 188) & 0xfffff;
    }

    function _version(uint256 c) internal pure returns (uint256) {
        return (c >> 208) & 0xffff;
    }

    /// 1.2: a tick a maker may rest at: 3,600,000 .. 66,599,999 and a multiple of the market's spacing.
    function _makerTick(uint256 c, uint256 tick) internal pure returns (bool) {
        return tick >= MIN_MAKER_TICK && tick <= MAX_TICK && tick % _spacing(c) == 0;
    }

    /// 1.2: `toUnits`, the smallest q with fewer than 2^30 units (one division by 10 at a time: the spec's result).
    function _toUnits(uint256 amount) internal pure returns (uint256 q, uint256 units) {
        units = amount;
        while (units >= UNITS_LIMIT) {
            units /= 10;
            ++q;
        }
    }

    /// The exact quote of `amount` base wei at `tick`, as a numerator over 10^(43 - d) (d < 43) or an integer.
    function _value(uint256 amount, uint256 tick) private pure returns (uint256 v, uint256 div) {
        uint256 d = tick / PER_DECADE;
        v = amount * (MANTISSA_BASE + tick % PER_DECADE);
        if (d >= EXP_OFFSET) return (v * 10 ** (d - EXP_OFFSET), 1);
        return (v, 10 ** (EXP_OFFSET - d));
    }

    function _quoteDown(uint256 amount, uint256 tick) internal pure returns (uint256) {
        (uint256 v, uint256 div) = _value(amount, tick);
        return v / div;
    }

    function _quoteUp(uint256 amount, uint256 tick) internal pure returns (uint256) {
        (uint256 v, uint256 div) = _value(amount, tick);
        return _up(v, div);
    }

    function _feeDown(uint256 amount, uint256 tick, uint256 ppm) internal pure returns (uint256) {
        (uint256 v, uint256 div) = _value(amount, tick);
        return v * ppm / (1e6 * div);
    }

    /// 1.2: stored x P(t) >= minQuote (stored 0 never).
    function _worthMin(uint256 c, uint256 tick, uint256 stored) internal pure returns (bool) {
        if (stored == 0) return false;
        (uint256 v, uint256 div) = _value(stored, tick);
        return v >= _minQuote(c) * div;
    }

    function _up(uint256 a, uint256 b) internal pure returns (uint256) {
        return a / b + (a % b == 0 ? 0 : 1);
    }

    function _addr(bytes32 topic) internal pure returns (address) {
        return address(uint160(uint256(topic)));
    }

    /// `bits` (at most 256) big-endian bits of `b` from byte `from`.
    function _rd(bytes memory b, uint256 from, uint256 bits) internal pure returns (uint256 v) {
        require(from + bits / 8 <= b.length, "a read within the bytes");
        assembly ("memory-safe") {
            v := shr(sub(256, bits), mload(add(add(b, 0x20), from)))
        }
    }
}
