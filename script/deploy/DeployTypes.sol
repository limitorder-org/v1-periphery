// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Limitorder Technology Pte. Ltd.
pragma solidity 0.8.38;

// The deploy script's types: DeployOlo's and its bases' (script/deploy/), and what its tests build and read.

/// A market to list: listMarketQuote's parameters in its order, wide so the checks see what the input said.
struct MarketSpec {
    address base;
    address quote;
    uint256 feePpm; // the fee it is listed at: one of the parameters it is found by
    uint256 sigFigs; // 6 .. 3: makers on every tick, or every 10th, 100th or 1000th
    uint256 minQuote; // the least a resting order is worth at its tick, quote wei (below 2^96)
    uint256 positionsToWarm;
}

struct Config {
    uint256 pk; // DEPLOYER_PRIVATE_KEY (0: none, a keyless dry run as `deployer`)
    address deployer; // the key's address, else DEPLOYER (0 with a key: the key's address)
    address feeRecipient;
    address newOwner;
    string routerArtifact; // "": no router
    bool uncross; // UNCROSS: refused (DeployOlo.UNCROSS_RETIRED); a record's is carried over
    bool factories; // FACTORIES: deploy BrokerFactory(book) and FlipStrategyFactory(book), or keep the record's
    address weth;
    address book; // resume on this book (0: deploy one)
    address ext; // BOOK's extension (set with BOOK)
    bool startGiven; // with BOOK: START_BLOCK was given
    uint256 startBlock; // START_BLOCK: a block at or before the reused book's deployment
    bool setGlobalShare; // GLOBAL_MAKER_BPS given
    uint16 globalShareBps;
    bool setGlobalFloor; // GLOBAL_FEE_FLOOR given
    uint24 globalFloorPpm;
    uint256 nativeTokenChecked; // NATIVE_TOKEN_CHECKED: the chain whose native currency was checked (0: none)
    bool setListingFee; // LISTING_FEE given
    uint80 listingFee;
    bool allowLookAlike; // ALLOW_LOOKALIKE: list a market beside one of its pair, spacing and minQuote
    address sentinelAdmin; // SENTINEL_ADMIN (0: no sentinel)
    bool sentinelGuardianGiven; // SENTINEL_GUARDIAN given
    address sentinelGuardian; // 0: none
    bool sentinelDelayGiven; // SENTINEL_DELAY given
    uint256 sentinelDelay; // seconds
    uint256 sentinelEoa; // SENTINEL_EOA: the chain where the admin (the deployer) and the guardian need no code (0: none)
    MarketSpec[] markets;
    string artifacts;
    string out; // "": no file
    string prior; // with BOOK: the record of the book's deployment this run continues ("": none)
    string rpcUrl; // public: no key ("": null)
}

/// A contract a record names, with the runtime code hash it is recorded with (0: none).
struct Recorded {
    address addr;
    bytes32 codeHash;
}

/// With BOOK: what the record of the book's deployment says (the file `prior`, else START_BLOCK alone).
struct Prior {
    uint256 startBlock;
    address router;
    bytes32 routerCodeHash; // the record's routerCodeHash: the code its router was recorded with (0: none recorded)
    address pendingRouter; // with a record: the router of this book's candidate beside it, which may have landed (0: none)
    bytes32 pendingRouterCodeHash; // that candidate's routerCodeHash
    address pendingWeth; // that candidate's WETH
    address weth;
    address deployer; // the book's first owner (0: unknown, null)
    string rpcUrl;
    // OloFlashUncross and the two factories, as the record names them, and as this book's candidate beside it does
    Recorded uncross;
    Recorded pendingUncross;
    Recorded brokerFactory;
    Recorded pendingBrokerFactory;
    Recorded flipFactory;
    Recorded pendingFlipFactory;
}

struct Deployed {
    address book;
    address ext;
    address router;
    bool routerFound; // the router is the record's, deployed before this run
    address sentinel; // the book's owner when it is a sentinel of the book after the run (0: none)
    address brokerFactory; // with FACTORIES: this run's BrokerFactory and FlipStrategyFactory (0: none)
    bool brokerFactoryFound;
    address flipFactory;
    bool flipFactoryFound;
    uint32[] marketIds;
    // each market's C as the run leaves it: a listed one's as predicted (version 1), a found one's as the book had
    // it, or its next version when the run changed its share
    uint256[] configs;
    bool[] found; // listed before this run, found by its listing word and K
}

/// What a run has left to do besides the listings, from what the book shows (a new book: read once deployed).
struct Todo {
    bool[] setShare; // a found market's share is not its target
    uint16[] shares; // a found market's target: its pair's share when set, else GLOBAL_MAKER_BPS
    bool setGlobal;
    bool setFloor; // GLOBAL_FEE_FLOOR is not the book's floor
    bool setFee;
    bool propose; // the book's handover to NEW_OWNER
    bool deploySentinel; // hand the book to a new sentinel: deploy it, propose it, it accepts
    address acceptSentinel; // a sentinel the book proposed already (a run that stopped): it accepts
    bool ownerWrites; // a step the book's owner alone may do is left
}
