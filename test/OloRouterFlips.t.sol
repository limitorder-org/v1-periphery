// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Limitorder Technology Pte. Ltd.
pragma solidity 0.8.38;

import {RouterBase} from "./RouterBase.sol";
import {OloRouter} from "../src/router/OloRouter.sol";
import {IOloRouter} from "../src/router/IOloRouter.sol";
import {Broker} from "../src/broker/Broker.sol";
import {BrokerFactory} from "../src/broker/BrokerFactory.sol";
import {DelegateInit} from "../src/broker/IBroker.sol";
import {ModuleSetup} from "../src/broker/IBrokerFactory.sol";
import {FlipStrategy} from "../src/hosting/FlipStrategy.sol";
import {FlipStrategyFactory} from "../src/hosting/FlipStrategyFactory.sol";
import {FlipPolicy, FlipPair, IFlipStrategy} from "../src/hosting/IFlipStrategy.sol";
import {OloOps} from "olobook/test/OloOps.sol";
import {SettleFlags} from "olobook/src/libraries/Flags.sol";
import {MarketLib, MarketWord} from "olobook/src/types/Market.sol";
import {Vm} from "forge-std/Vm.sol";

using MarketLib for MarketWord;

/// A strategy that misbehaves when the router calls it: it reenters the router, calls its pay callback, names a rest of
/// its choosing, returns short data, or returns far more data than asked.
contract RogueStrategy {
    OloRouter internal router;
    uint256 public mode;
    uint256 public fakeRest;
    bool public reentered;
    bool public calledBack;

    constructor(OloRouter router_) {
        router = router_;
    }

    function set(uint256 mode_, uint256 fakeRest_) external {
        mode = mode_;
        fakeRest = fakeRest_;
    }

    function flip(uint256, uint256, uint32, uint8) external returns (uint256, uint256) {
        if (mode == 1) {
            // reenter a swap and the sweep: both Locked, so both fail here
            (bool ok1,) = address(router).call(abi.encodeCall(IOloRouter.swapRoute, (0, 0, "")));
            (bool ok2,) = address(router).call(abi.encodeCall(IOloRouter.sweepToFees, (address(0))));
            reentered = ok1 || ok2;
            // the pay callback answers only the book
            (bool ok3,) =
                address(router).call(abi.encodeWithSignature("oloPayCallback(address,uint256)", address(1), 1));
            calledBack = ok3;
            return (0, 0);
        }
        if (mode == 2) return (fakeRest, 1);
        if (mode == 3) {
            assembly ("memory-safe") {
                return(0, 0x20)
            }
        }
        if (mode == 4) {
            // far more return data than the router reads
            assembly ("memory-safe") {
                mstore(0, or(shl(32, 3), 1))
                return(0, 0x10000)
            }
        }
        revert("rogue");
    }
}

/// The FLIPS fixture: a Flip to Make clone and its pair strategy on the router's book, and the hops' builders.
abstract contract RouterFlipsBase is RouterBase {
    BrokerFactory internal brokers;
    FlipStrategyFactory internal flips;
    Broker internal clone;
    FlipStrategy internal strategy;
    address internal ftm = address(0xF7A);
    /// A pair's legs: the ask at TA (P 2.334, under the fixture's ask) and the bid at PB, SPREAD below.
    uint256 internal constant TA = 34_334_000;
    uint256 internal constant SPREAD = 1000;
    uint256 internal constant PB = TA - SPREAD;
    uint256 internal constant SIZE = 1e12;
    uint256 internal constant FLIPS = 1 << 200;
    uint256 internal constant REST_KNOWN = 1 << 32;
    uint256 internal constant REST_BID = 1 << 33;
    /// place, amend, cancel, claim
    uint16 internal constant SEAT = 1 | 2 | 4 | 8;

    struct Flip {
        address strategy;
        uint32 pos;
        uint32 restPos;
        uint8 probes;
        uint16 entry;
        /// The pair's version tag (its C's bits 174-223), 0 for the hop's own version.
        uint56 tag;
    }

    function setUp() public virtual {
        _setUpRouter();
        brokers = _newBrokerFactory(address(book));
        flips = _newFlipFactory(address(book), address(brokers));
        ModuleSetup[] memory modules = new ModuleSetup[](1);
        modules[0] = ModuleSetup({
            factory: address(flips),
            init: abi.encode(FlipPolicy({enabled: true, minEligibleFilled: 0})),
            value: 0,
            expiry: uint64(block.timestamp + 365 days),
            allMarkets: true,
            actions: SEAT
        });
        vm.prank(ftm);
        (address b, address[] memory made) = brokers.createWith(new DelegateInit[](0), modules);
        clone = Broker(b);
        strategy = FlipStrategy(made[0]);
        _give(ftm, address(base), 1e24);
        _give(ftm, address(quote), 1e24);
        vm.startPrank(ftm);
        base.approve(address(clone), type(uint256).max);
        quote.approve(address(clone), type(uint256).max);
        vm.stopPrank();
        _fund(bob);
    }

    // ------------------------------------------------------------- helpers

    /// The FTM owner's pair: a bid of `bidAmount` at PB in `bidPos` and an ask of `askAmount` at TA in `askPos`, the
    /// escrow from its wallet (AUTO). Returns the pair's id.
    function _pair(uint32 bidPos, uint256 bidAmount, uint32 askPos, uint256 askAmount) internal returns (uint32) {
        vm.prank(ftm);
        return strategy.hostPairs(
            c,
            abi.encodePacked(bidPos, uint32(PB), uint112(bidAmount), askPos, uint32(TA), uint112(askAmount)),
            uint8(SettleFlags.AUTO)
        );
    }

    /// The fixture's taker buys `amount` of the FTM ask at `pos` straight from the book.
    function _fill(uint32 pos, uint256 amount) internal {
        vm.prank(taker);
        book.take(
            OloOps.key(c),
            OloOps.poolList(OloOps.poolEntry(pos, TA)),
            OloOps.tagW(c, OloOps.takeW(true, amount, OloOps.WALLET))
        );
    }

    /// A sell of `amount` base for quote, FROM_PAYER | TO_RECIPIENT, with `flips` before it.
    function _sellHop(uint256 amount, bytes memory list) internal view returns (RouteHop memory) {
        return _rh(c, OloOps.takeW(false, amount, 0), true, true, 0, list);
    }

    function _one(Flip memory f) internal pure returns (Flip[] memory fs) {
        fs = new Flip[](1);
        fs[0] = f;
    }

    /// A hop packed with its flips (FLIPS set when there are any).
    function _packFlipHop(RouteHop memory h, Flip[] memory fs) internal pure returns (bytes memory packed) {
        packed = abi.encodePacked(
            h.c, h.take | (fs.length != 0 ? FLIPS : 0), uint112(h.keep), uint16(h.list.length), h.list
        );
        if (fs.length == 0) return packed;
        packed = bytes.concat(packed, abi.encodePacked(uint8(fs.length)));
        for (uint256 i; i < fs.length; ++i) {
            packed = bytes.concat(
                packed, abi.encodePacked(fs[i].strategy, fs[i].pos, fs[i].restPos, fs[i].probes, fs[i].entry, fs[i].tag)
            );
        }
    }

    function _routeCall(uint256 amountIn, uint256 amountOut, bytes memory hops) internal view returns (bytes memory) {
        return abi.encodeCall(
            IOloRouter.swapRoute, (_amounts(amountIn, amountOut), _dest(rcpt, block.timestamp, false), hops)
        );
    }

    /// `hops` from `from`, checked as `_routeAs` checks a route: the payer paid what the router charged, the recipient
    /// got what it says, the router's wallets, ETH and accounts unmoved, and it logged nothing.
    function _flipRouteAs(
        address from,
        address tIn,
        address tOut,
        uint256 amountIn,
        uint256 amountOut,
        bytes memory hops
    ) internal returns (uint256 charged, uint256 received) {
        Snap memory b = _snap(from, tIn, tOut, rcpt, false, 0);
        vm.recordLogs();
        vm.prank(from);
        (charged, received) = _send(router, _routeCall(amountIn, amountOut, hops), 0);
        _checkMoved(b, from, tIn, tOut, rcpt, false, 0, charged, received);
        assertLe(charged, amountIn);
        assertGe(received, amountOut);
        uint256[4] memory none;
        _checkRouter(b, none);
    }

    /// What selling `amount` base into the pair's bid leg delivers, the flip done first by hand: the reference a FLIPS
    /// hop must match to the wei. The state is put back after.
    function _reference(uint32 pairId, uint256 amount) internal returns (uint256 received) {
        uint256 snap = vm.snapshotState();
        (uint256 rest,) = strategy.flip(c, pairId, 0, 0);
        bytes memory hop =
            _packFlipHop(_sellHop(amount, OloOps.poolList(OloOps.poolEntry(uint32(rest), PB))), new Flip[](0));
        vm.prank(bob);
        (, received) = _send(router, _routeCall(amount, 0, hop), 0);
        vm.revertToState(snap);
    }

    /// A sell hop into the pair's bid leg at `bidPos`, flipping the pair first.
    function _flipSell(uint32 pairId, uint32 bidPos, uint256 amount, uint8 probes)
        internal
        view
        returns (bytes memory)
    {
        return _packFlipHop(
            _sellHop(amount, OloOps.poolList(OloOps.poolEntry(bidPos, PB))),
            _one(Flip(address(strategy), pairId, 0, probes, 3, 0))
        );
    }
}

/// OloRouter's FLIPS hops: a Flip to Make pair's filled leg flipped into its other leg just in time by the taker that
/// takes it.
contract OloRouterFlipsTest is RouterFlipsBase {
    // ------------------------------------------------------------- flip, then take

    /// The selector the router calls is IFlipStrategy's `flip(c, order, restPos, probes)`.
    function test_theSelectorIsTheStrategys() public pure {
        assertEq(IFlipStrategy.flip.selector, bytes4(keccak256("flip(uint256,uint256,uint32,uint8)")));
    }

    /// A one-sided pair whose ask filled: the hop rests the bid leg from the ask's proceeds and sells into it, to the
    /// wei of the same flip done by hand and the same take.
    function test_aFilledAskIsFlippedIntoItsBidAndTaken() public {
        uint32 id = _pair(7000, 0, 7100, SIZE);
        _fill(7100, SIZE);
        uint256 expected = _reference(id, SIZE);
        (uint256 charged, uint256 received) =
            _flipRouteAs(alice, address(base), address(quote), SIZE, expected, _flipSell(id, 7000, SIZE, 0));
        assertEq(charged, SIZE);
        assertEq(received, expected, "to the wei");
        (uint256 tick, uint256 open, uint256 filled, bool isBid, address maker) = book.orderOf(c, 7000);
        assertEq(tick, PB);
        assertGt(open, 0, "compounded: more base than the ask sold");
        assertEq(filled, SIZE, "the bid leg filled, its own flip back pending");
        assertTrue(isBid);
        assertEq(maker, address(clone));
    }

    /// A two-sided pair: the ask's proceeds are added to the bid leg already resting, and the sell takes from it.
    function test_aLiveBidLegGrowsAndIsTaken() public {
        uint32 id = _pair(7001, SIZE, 7101, SIZE);
        _fill(7101, SIZE);
        uint256 expected = _reference(id, 2 * SIZE);
        (uint256 charged, uint256 received) =
            _flipRouteAs(alice, address(base), address(quote), 2 * SIZE, expected, _flipSell(id, 7001, 2 * SIZE, 0));
        assertEq(charged, 2 * SIZE, "both the resting part and the flipped part");
        assertEq(received, expected, "to the wei");
    }

    /// A busy bid position: the flip rests the leg past it, the router writes where it landed into the entry, and the
    /// take reaches it.
    function test_aProbedLegIsPatchedIntoTheList() public {
        uint32 id = _pair(7002, 0, 7102, SIZE);
        _fill(7102, SIZE);
        vm.prank(taker);
        book.place(OloOps.key(c), OloOps.placeW(true, TA - 5000, SIZE, 7002, SettleFlags.WALLET));
        (, uint256 received) = _flipRouteAs(alice, address(base), address(quote), SIZE, 1, _flipSell(id, 7002, SIZE, 3));
        (,, uint256 filled, bool isBid, address maker) = book.orderOf(c, 7003);
        assertEq(maker, address(clone), "probed to 7003");
        assertTrue(isBid);
        assertEq(filled, SIZE, "and taken there");
        (,, filled,,) = book.orderOf(c, 7002);
        assertEq(filled, 0, "the other order untouched");
        assertGt(received, 0);
        (FlipPair memory p,) = strategy.pairOf(c, id);
        assertEq(p.bidPos, 7003, "the pair follows its leg");
    }

    /// Another taker flipped first and took part of the bid leg: this taker's flip finds nothing to flip, and its
    /// entry, the leg's position, fills what is left. No revert.
    function test_alreadyFlippedTakesTheRemainder() public {
        uint32 id = _pair(7004, 0, 7104, 2 * SIZE);
        _fill(7104, 2 * SIZE);
        vm.prank(bob);
        _send(router, _routeCall(SIZE, 1, _flipSell(id, 7004, SIZE, 0)), 0);
        (, uint256 left,,,) = book.orderOf(c, 7004);
        assertGt(left, 0, "part of the leg left");
        (uint256 charged, uint256 received) =
            _flipRouteAs(alice, address(base), address(quote), left, 1, _flipSell(id, 7004, left, 0));
        assertEq(charged, left, "the remainder filled");
        assertGt(received, 0);
    }

    /// A rest on the other side from the one the hop takes is not written into its list: a sell's entry is patched only
    /// to a bid. A strategy naming an ask leaves the entry as the caller named it, which fills there.
    function test_aRestOnTheOtherSideIsNotPatched() public {
        RogueStrategy rogue = new RogueStrategy(router);
        rogue.set(2, REST_KNOWN | oAsk.pos); // an ask's position, no REST_BID
        bytes memory hop = _packFlipHop(_sellHop(SIZE, _l(oBid)), _one(Flip(address(rogue), 1, 1, 0, 3, 0)));
        (uint256 charged, uint256 received) = _flipRouteAs(alice, address(base), address(quote), SIZE, 1, hop);
        assertEq(charged, SIZE, "the fixture's bid, as the entry named it");
        assertGt(received, 0);
        rogue.set(2, (1 << 34) | REST_KNOWN | REST_BID | oAsk.pos); // a bit above REST_BID: names no rest
        (charged,) = _flipRouteAs(alice, address(base), address(quote), SIZE, 1, hop);
        assertEq(charged, SIZE, "unpatched");
    }

    /// A pair whose bid filled: the flip grows the ask leg, a rest on the side a sell does not take, so the sell's
    /// entry is not patched and fills where it named.
    function test_aFlipOfTheOtherSideLeavesTheEntry() public {
        uint32 id = _pair(7005, SIZE, 7105, SIZE);
        vm.prank(taker);
        book.take(
            OloOps.key(c),
            OloOps.poolList(OloOps.poolEntry(7005, PB)),
            OloOps.tagW(c, OloOps.takeW(false, SIZE, OloOps.WALLET))
        );
        bytes memory hop = _packFlipHop(_sellHop(SIZE, _l(oBid)), _one(Flip(address(strategy), id, 0, 0, 3, 0)));
        (uint256 charged,) = _flipRouteAs(alice, address(base), address(quote), SIZE, 1, hop);
        assertEq(charged, SIZE, "the fixture's bid, as named");
        (, uint256 open,,,) = book.orderOf(c, 7105);
        assertEq(open, 2 * SIZE, "the ask leg grew by the bid's base");
    }

    /// The flip reverts (the clone paused): the take goes on with its list as given, past the entry that finds nothing,
    /// to the next one; amountOut still decides.
    function test_aFailedFlipIsSkipped() public {
        uint32 id = _pair(7006, 0, 7106, SIZE);
        _fill(7106, SIZE);
        vm.prank(ftm);
        clone.setPaused(true);
        Flip[] memory fs = _one(Flip(address(strategy), id, 0, 0, 3, 0));
        bytes memory list = OloOps.poolList(bytes.concat(OloOps.poolEntry(7006, PB), OloOps.poolEntry(oBid.pos, TB)));
        (uint256 charged,) =
            _flipRouteAs(alice, address(base), address(quote), SIZE, 1, _packFlipHop(_sellHop(SIZE, list), fs));
        assertEq(charged, SIZE, "filled from the fixture's bid");
        (,, uint256 filled,,) = book.orderOf(c, 7106);
        assertEq(filled, SIZE, "the ask unflipped");
        bytes memory alone = _packFlipHop(_sellHop(SIZE, OloOps.poolList(OloOps.poolEntry(7006, PB))), fs);
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(IOloRouter.InsufficientOutput.selector, 0, 1));
        _send(router, _routeCall(SIZE, 1, alone), 0);
    }

    /// A hop quoted before a fee change names the older version: its flip is UnknownMarket and skipped, and the take
    /// goes on in the hop's version, past the leg that is still empty, to the next entry.
    function test_aStaleHopsFlipIsSkipped() public {
        MarketWord c1 = c;
        uint32 id = _pair(7007, 0, 7107, SIZE);
        _fill(7107, SIZE);
        bytes memory list = OloOps.poolList(bytes.concat(OloOps.poolEntry(7007, PB), _e(oBid)));
        bytes memory hop = _packFlipHop(_sellHop(SIZE, list), _one(Flip(address(strategy), id, 0, 0, 3, 0)));
        _setMarketFee(100);
        assertTrue(MarketWord.unwrap(c) != MarketWord.unwrap(c1), "a new version");
        (uint256 charged,) = _flipRouteAs(bob, address(base), address(quote), SIZE, 1, hop);
        assertEq(charged, SIZE);
        (,, uint256 filled1,,) = book.orderOf(c1, 7107);
        assertEq(filled1, SIZE, "the hop's version's ask unflipped");
        (,, uint256 filledFixture,,) = book.orderOf(c1, oBid.pos);
        assertEq(filledFixture, SIZE, "the fixture's bid took the sale");
    }

    /// A pair hosted before a fee change, its ask filled in its version: a FLIPS hop of the current version names it by
    /// its version's tag, moves it into the current version (the ask's proceeds into its bid leg there) and sells into
    /// the bid leg, to the wei of the same flip by hand. Without the tag it names the current version's pair id, none:
    /// nothing flipped, nothing taken there.
    function test_anOlderVersionsPairFlipsIntoTheHopsVersion() public {
        uint32 id = _pair(7040, 0, 7140, SIZE);
        _fill(7140, SIZE);
        MarketWord old = c;
        _setMarketFee(100);
        uint56 tag = uint56(MarketWord.unwrap(old) >> 174);
        bytes memory list = OloOps.poolList(OloOps.poolEntry(7040, PB));
        uint256 snap = vm.snapshotState();
        (uint256 rest,) = strategy.flip(c, uint256(id) | uint256(tag) << 206, 0, 0);
        assertEq(rest, REST_KNOWN | REST_BID | 7040, "the bid leg in the current version");
        vm.prank(bob);
        (, uint256 expected) = _send(router, _routeCall(SIZE, 0, _packFlipHop(_sellHop(SIZE, list), new Flip[](0))), 0);
        assertGt(expected, 0);
        vm.revertToState(snap);
        uint256 snap2 = vm.snapshotState();
        vm.prank(alice);
        (, uint256 none) = _send(
            router,
            _routeCall(SIZE, 0, _packFlipHop(_sellHop(SIZE, list), _one(Flip(address(strategy), id, 0, 0, 3, 0)))),
            0
        );
        assertEq(none, 0, "by id alone: nothing flipped, nothing taken");
        vm.revertToState(snap2);
        bytes memory hop = _packFlipHop(_sellHop(SIZE, list), _one(Flip(address(strategy), id, 0, 0, 3, tag)));
        (uint256 charged, uint256 received) = _flipRouteAs(alice, address(base), address(quote), SIZE, expected, hop);
        assertEq(charged, SIZE);
        assertEq(received, expected, "to the wei");
        (, uint256 open, uint256 filled,,) = book.orderOf(old, 7140);
        assertEq(open + filled, 0, "the older ask settled");
        (FlipPair memory p, bool live) = strategy.pairOf(c, id);
        assertTrue(live, "the pair is the current version's");
        assertEq(p.bidPos, 7040);
        (,, uint256 legFilled, bool isBid, address maker) = book.orderOf(c, 7040);
        assertTrue(isBid);
        assertEq(maker, address(clone));
        assertGt(legFilled, 0, "the current version's bid leg took the sale");
    }

    /// Two pairs flipped in one hop, two entries: both bid legs taken.
    function test_twoFlipsInOneHop() public {
        uint32 a = _pair(7010, 0, 7110, SIZE);
        uint32 b = _pair(7011, 0, 7111, SIZE);
        _fill(7110, SIZE);
        _fill(7111, SIZE);
        Flip[] memory fs = new Flip[](2);
        fs[0] = Flip(address(strategy), a, 0, 0, 3, 0);
        fs[1] = Flip(address(strategy), b, 0, 0, 11, 0);
        bytes memory list = OloOps.poolList(bytes.concat(OloOps.poolEntry(7010, PB), OloOps.poolEntry(7011, PB)));
        (uint256 charged,) =
            _flipRouteAs(alice, address(base), address(quote), 2 * SIZE, 1, _packFlipHop(_sellHop(2 * SIZE, list), fs));
        assertEq(charged, 2 * SIZE);
    }

    /// A FLIPS hop in the middle of a route, from and to the router's account (the book's `take`): C sold for Q into a
    /// bid on N, Q spent on the base of a pair's ask leg (its bid filled: the flip moves the base into the ask), base
    /// sold for Q to the recipient.
    function test_aMiddleHopFlipsBeforeItsAccountTake() public {
        uint32 id = _pair(7020, SIZE, 7021, 0);
        vm.prank(taker);
        book.take(
            OloOps.key(c),
            OloOps.poolList(OloOps.poolEntry(7020, PB)),
            OloOps.tagW(c, OloOps.takeW(false, SIZE, OloOps.WALLET))
        );
        Rest memory nBid = _rest(cN, true, TC - 100, 5e12);
        bytes memory hops = bytes.concat(
            _packFlipHop(_rh(cN, OloOps.takeW(false, SIZE, 0), true, false, 0, _l(nBid)), new Flip[](0)),
            _packFlipHop(
                _rh(
                    c, OloOps.takeW(true, 0, OloOps.QUOTE), false, false, 0, OloOps.poolList(OloOps.poolEntry(7021, TA))
                ),
                _one(Flip(address(strategy), id, 0, 0, 3, 0))
            ),
            _packFlipHop(_rh(c, OloOps.takeW(false, 0, 0), false, true, 0, _l(oBid)), new Flip[](0))
        );
        (uint256 charged, uint256 received) = _flipRouteAs(alice, address(tokC), address(quote), SIZE, 1, hops);
        assertEq(charged, SIZE);
        assertGt(received, 0);
        (,, uint256 filled, bool isBid, address maker) = book.orderOf(c, 7021);
        assertEq(maker, address(clone));
        assertFalse(isBid, "the pair's ask leg");
        assertGt(filled, 0, "bought by the middle hop");
    }

    // ------------------------------------------------------------- the router's checks

    /// An entry past the list, or flips past the hops, is BadHop.
    function test_badFlipsAreBadHop() public {
        bytes memory list = OloOps.poolList(OloOps.poolEntry(7000, PB)); // 11 bytes
        bytes memory hop = _packFlipHop(_sellHop(SIZE, list), _one(Flip(address(strategy), 0, 0, 0, 4, 0)));
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(IOloRouter.BadHop.selector, 0));
        _send(router, _routeCall(SIZE, 0, hop), 0);
        // the count says two flips, one follows
        hop = _packFlipHop(_sellHop(SIZE, list), _one(Flip(address(strategy), 0, 0, 0, 3, 0)));
        bytes memory head = new bytes(hop.length);
        for (uint256 i; i < hop.length; ++i) {
            head[i] = hop[i];
        }
        head[80 + list.length] = bytes1(uint8(2));
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(IOloRouter.BadHop.selector, 0));
        _send(router, _routeCall(SIZE, 0, head), 0);
    }

    /// A strategy that reenters, calls the callback, names a rest of its choosing, returns short or long data, or
    /// reverts: the swap still runs within its bounds, and the router's balances do not move.
    function test_aRogueStrategyCannotBreakTheSwap() public {
        RogueStrategy rogue = new RogueStrategy(router);
        bytes memory list = _l(oBid);
        uint256[6] memory modes = [uint256(0), 1, 2, 3, 4, 5];
        for (uint256 i; i < modes.length; ++i) {
            // mode 2: a rest it calls a bid at the fixture's ask, a position on the other side: the entry's tick and
            // side still bound it
            rogue.set(modes[i], REST_KNOWN | REST_BID | oAsk.pos);
            bytes memory hop = _packFlipHop(_sellHop(SIZE, list), _one(Flip(address(rogue), 1, 1, 0, 3, 0)));
            uint256 snap = vm.snapshotState();
            (uint256 charged, uint256 received) = _flipRouteAs(alice, address(base), address(quote), SIZE, 0, hop);
            if (modes[i] == 2 || modes[i] == 4) {
                // the patched entry names the fixture's ask (mode 2) or an empty position (mode 4): a sell fills nothing
                assertEq(charged + received, 0, "the entry's tick and side still bound the take");
            } else {
                assertEq(charged, SIZE, "the fixture's bid filled");
            }
            assertFalse(rogue.reentered());
            assertFalse(rogue.calledBack());
            vm.revertToState(snap);
        }
    }

    /// A skipped flip in a later hop patches nothing, though an earlier hop's call data was written where its patches
    /// go: B sold into the router's account, then Q spent on C to the recipient, its hop's flip reverting.
    function test_aSkippedFlipAfterAnEarlierHopPatchesNothing() public {
        RogueStrategy rogue = new RogueStrategy(router);
        rogue.set(5, 0); // reverts
        bytes memory hops = bytes.concat(
            _packFlipHop(_rh(c, OloOps.takeW(false, SIZE, 0), true, false, 0, _l(oBid)), new Flip[](0)),
            _packFlipHop(
                _rh(cN, OloOps.takeW(true, 0, OloOps.QUOTE), false, true, 0, _l(oC)),
                _one(Flip(address(rogue), 1, 1, 0, 3, 0))
            )
        );
        (uint256 charged, uint256 received) = _flipRouteAs(alice, address(base), address(tokC), SIZE, 1, hops);
        assertEq(charged, SIZE);
        assertGt(received, 0, "C bought from the fixture's ask on N, its entry as given");
    }

    /// The permit entry runs a FLIPS route as `swapRoute` does (one route body): a permit that does nothing (this token
    /// has none) leaves the allowance alice gave, and the hop flips and takes to the wei of the same flip by hand.
    function test_aFlipsRouteThroughThePermitEntry() public {
        uint32 id = _pair(7000, 0, 7100, SIZE);
        _fill(7100, SIZE);
        uint256 expected = _reference(id, SIZE);
        IOloRouter.Permit memory none = IOloRouter.Permit(address(base), 0, 0, 0, 0, 0);
        vm.prank(alice);
        (uint256 charged, uint256 received) = _send(
            router,
            abi.encodeCall(
                IOloRouter.swapRouteWithPermit,
                (_amounts(SIZE, expected), _dest(rcpt, block.timestamp, false), _flipSell(id, 7000, SIZE, 0), none)
            ),
            0
        );
        assertEq(charged, SIZE);
        assertEq(received, expected, "to the wei");
        (,, uint256 filled, bool isBid, address maker) = book.orderOf(c, 7000);
        assertEq(filled, SIZE, "the bid leg filled");
        assertTrue(isBid);
        assertEq(maker, address(clone));
    }

    /// A swap's take word with FLIPS set reads no flips (a swap's router bits are not read).
    function test_aSwapIgnoresTheFlipsBit() public {
        Swap memory s = _sw(address(base), address(quote), SIZE, 1, c, OloOps.takeW(false, SIZE, 0) | FLIPS, _l(oBid));
        (uint256 charged,) = _swapAs(alice, s, 0);
        assertEq(charged, SIZE);
    }
}

/// The FLIPS bench rows (`forge test --isolate --match-contract GasBench -vv`, receipt gas as `rc_`), every row a sell of
/// SIZE to a recipient that already holds the quote, from a clone whose book account already holds some of both tokens
/// (a first delivery, or a clone's first flip into an account of 0, would add a balance's first write, about 17,100, to
/// whichever row came first): a one-hop route selling into a resting bid leg; the same hop flipping a pair's filled ask
/// into its resting bid leg first (the claim, the modify that grows the leg); and into its empty bid leg (the claim and
/// the place, in a never-written position).
contract GasBenchRouterFlips is RouterFlipsBase {
    function test_gas_flipHop() public {
        vm.startPrank(ftm);
        clone.depositToBook(address(base), 1);
        clone.depositToBook(address(quote), 1);
        vm.stopPrank();
        // the recipient's first quote, outside the rows
        uint32 warm = _pair(7029, 2 * SIZE, 7129, 0);
        vm.prank(alice);
        _send(router, _routeCall(SIZE, 0, _flipSell(warm, 7029, SIZE, 0)), 0);
        // a bid leg resting, the plain row's
        uint32 plain = _pair(7030, SIZE, 7130, 0);
        uint32 live = _pair(7031, SIZE, 7131, SIZE);
        uint32 empty = _pair(7032, 0, 7132, SIZE);
        _fill(7131, SIZE);
        _fill(7132, SIZE);
        bytes memory hop = _packFlipHop(_sellHop(SIZE, OloOps.poolList(OloOps.poolEntry(7030, PB))), new Flip[](0));
        vm.prank(alice);
        _send(router, _routeCall(SIZE, 0, hop), 0);
        _logGas("route_sell_resting_bid");
        plain;
        vm.prank(alice);
        _send(router, _routeCall(SIZE, 0, _flipSell(live, 7031, SIZE, 0)), 0);
        _logGas("route_flip_into_live_bid_then_sell");
        vm.prank(alice);
        _send(router, _routeCall(SIZE, 0, _flipSell(empty, 7032, SIZE, 0)), 0);
        _logGas("route_flip_into_empty_bid_then_sell");
        // a pair hosted before a fee change, its ask filled there: the flip moves it into the current version (both legs
        // settled in the older one, both placed in the current one, into never-written positions), then the sale
        uint32 moved = _pair(7033, SIZE, 7133, SIZE);
        _fill(7133, SIZE);
        MarketWord old = c;
        _setMarketFee(100);
        bytes memory move = _packFlipHop(
            _sellHop(SIZE, OloOps.poolList(OloOps.poolEntry(7033, PB))),
            _one(Flip(address(strategy), moved, 0, 0, 3, uint56(MarketWord.unwrap(old) >> 174)))
        );
        vm.prank(alice);
        _send(router, _routeCall(SIZE, 0, move), 0);
        _logGas("route_flip_older_version_pair_then_sell");
    }
}
