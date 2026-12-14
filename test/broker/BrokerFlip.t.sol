// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Limitorder Technology Pte. Ltd.
pragma solidity 0.8.38;

import {RouterFlipsBase, RogueStrategy} from "../OloRouterFlips.t.sol";
import {Acts, BrokerSig, Flips, Op, Ops, Streams} from "./BrokerTestLib.sol";
import {Broker} from "../../src/broker/Broker.sol";
import {IBroker, OpKind, Settlement} from "../../src/broker/IBroker.sol";
import {FlipPair} from "../../src/hosting/IFlipStrategy.sol";
import {OloOps} from "olobook/test/OloOps.sol";
import {SettleFlags} from "olobook/src/libraries/Flags.sol";
import {MarketWord} from "olobook/src/types/Market.sol";

/// A bulk's `Flip` operation (IBroker `runBulk`): another clone's Flip to Make pair flipped just in time by this clone,
/// its rest written into the next take's list, as OloRouter's FLIPS hop does for a swap. The owner, a delegate and a
/// relayed bulk; a typed take and a Stream; and what is skipped and what is BadFlip.
contract BrokerFlipTest is RouterFlipsBase {
    /// The taking clone, its owner and a delegate seated to take and to take and rest.
    Broker internal mine;
    address internal me = address(0xB0B5);
    uint256 internal constant DEL_PK = 0xD1E1;
    address internal del;

    function setUp() public override {
        super.setUp();
        del = vm.addr(DEL_PK);
        mine = Broker(brokers.create(me));
        _give(me, address(base), 1e24);
        _give(me, address(quote), 1e24);
        vm.startPrank(me);
        base.approve(address(mine), type(uint256).max);
        quote.approve(address(mine), type(uint256).max);
        mine.addDelegate(del, true, Acts.TAKE | Acts.TAKE_REST, uint64(block.timestamp + 1 days));
        vm.stopPrank();
    }

    // ------------------------------------------------------------- helpers

    function _k() internal view returns (uint256) {
        return MarketWord.unwrap(OloOps.key(c));
    }

    /// A typed take selling `amount` base into `list`, the base from the owner's wallet (AUTO).
    function _sell(uint256 amount, bytes memory list) internal view returns (Op memory) {
        return Op(OpKind.Take, _k(), OloOps.tagW(c, OloOps.takeW(false, amount, SettleFlags.AUTO)), 0, 0, list);
    }

    /// A Flip of the FTM clone's pair `id` (the market's current version), feeding take `take` at `entry`.
    function _flip(uint32 id, uint8 probes, uint8 take, uint16 entry) internal view returns (Op memory) {
        return Flips.op(address(strategy), MarketWord.unwrap(c), id, 0, probes, take, entry);
    }

    function _two(Op memory a, Op memory b) internal pure returns (Op[] memory ops) {
        ops = new Op[](2);
        ops[0] = a;
        ops[1] = b;
    }

    function _run(address who, Op[] memory ops) internal {
        vm.prank(who);
        mine.runBulk(Settlement.Internal, Ops.pack(ops));
    }

    function _runExpect(address who, Op[] memory ops, bytes4 selector) internal {
        vm.prank(who);
        vm.expectRevert(selector);
        mine.runBulk(Settlement.Internal, Ops.pack(ops));
    }

    /// The filled base of the order at `pos` and its maker.
    function _filled(uint32 pos) internal view returns (uint256 filled, address maker) {
        (,, filled,, maker) = book.orderOf(c, pos);
    }

    // ------------------------------------------------------------- flip, then take

    /// A one-sided pair whose ask filled, its bid position busy: the owner's bulk flips the pair (the bid leg probed
    /// one position on) and sells into the position the flip names, to the wei of the same flip by hand and the same
    /// take.
    function test_theOwnerFlipsAProbedLegAndSellsIntoIt() public {
        uint32 id = _pair(7200, 0, 7300, SIZE);
        _fill(7300, SIZE);
        vm.prank(taker);
        book.place(OloOps.key(c), OloOps.placeW(true, TA - 5000, SIZE, 7200, SettleFlags.WALLET));

        uint256 snap = vm.snapshotState();
        (uint256 rest,) = strategy.flip(c, id, 0, 3);
        assertEq(rest, REST_KNOWN | REST_BID | 7201, "probed past the busy position");
        Op[] memory alone = new Op[](1);
        alone[0] = _sell(SIZE, OloOps.poolList(OloOps.poolEntry(7201, PB)));
        _run(me, alone);
        uint256 expected = book.balanceOf(quoteId, address(mine));
        assertGt(expected, 0);
        vm.revertToState(snap);

        _run(me, _two(_flip(id, 3, 0, 3), _sell(SIZE, OloOps.poolList(OloOps.poolEntry(7200, PB)))));
        assertEq(book.balanceOf(quoteId, address(mine)), expected, "to the wei of the flip by hand");
        (uint256 filled, address maker) = _filled(7201);
        assertEq(maker, address(clone), "the bid leg");
        assertEq(filled, SIZE, "taken where the flip rested it");
        (filled,) = _filled(7200);
        assertEq(filled, 0, "the order at the named position untouched");
        assertEq(base.balanceOf(address(mine)), 0);
        assertEq(quote.balanceOf(address(mine)), 0);
    }

    /// A delegate seated to take and rest: a pair whose bid filled, its flip growing the ask leg (a rest on the side a
    /// buy takes), the entry patched from a stale position to the leg's; what the buy leaves rests as the clone's bid.
    function test_aDelegateFlipsThenTakesAndRests() public {
        uint32 id = _pair(7210, SIZE, 7310, 0);
        vm.prank(taker);
        book.take(
            OloOps.key(c),
            OloOps.poolList(OloOps.poolEntry(7210, PB)),
            OloOps.tagW(c, OloOps.takeW(false, SIZE, OloOps.WALLET))
        );
        Op memory buy = Op(
            OpKind.TakeAndRest,
            _k(),
            OloOps.tagW(c, OloOps.restW(true, 2 * SIZE, TA, SettleFlags.AUTO, 7260)),
            0,
            0,
            OloOps.poolList(OloOps.poolEntry(7399, TA))
        );
        _run(del, _two(_flip(id, 0, 0, 3), buy));
        (uint256 filled, address maker) = _filled(7310);
        assertEq(maker, address(clone), "the ask leg the flip rested");
        assertGt(filled, 0, "bought from it");
        (uint256 tick, uint256 open,, bool isBid, address restMaker) = book.orderOf(c, 7260);
        assertEq(restMaker, address(mine), "the rest is the taking clone's");
        assertTrue(isBid);
        assertEq(tick, TA);
        assertGt(open, 0, "what the leg did not fill rests");
        assertLe(open + filled, 2 * SIZE);
    }

    /// A Stream's second TAKE op is the one the flip names: a buy from the fixture's ask first, then a sell into the
    /// bid leg, its entry patched; one net settlement a token.
    function test_aStreamsSecondTakeIsPatched() public {
        uint32 id = _pair(7220, 0, 7320, SIZE);
        _fill(7320, SIZE);
        bytes memory data = bytes.concat(
            OloOps.header(c),
            OloOps.takeOp(0, true, 0, SIZE, 0, _l(oAsk)),
            OloOps.takeOp(0, false, 0, SIZE, 0, OloOps.poolList(OloOps.poolEntry(7299, PB)))
        );
        _run(me, _two(_flip(id, 0, 1, 3), Streams.op(true, data)));
        (uint256 filled, address maker) = _filled(7220);
        assertEq(maker, address(clone));
        assertEq(filled, SIZE, "the second TAKE op sold into the leg");
        (filled,) = _filled(oAsk.pos);
        assertEq(filled, SIZE, "the first bought from the fixture's ask");
        assertEq(book.balanceOf(baseId, address(mine)), 0, "base bought and sold");
    }

    /// A flip with no entry feeds no list: the Stream after it may hold no TAKE op at all.
    function test_aFlipWithNoEntryNeedsNoTakeOp() public {
        uint32 id = _pair(7230, 0, 7330, SIZE);
        _fill(7330, SIZE);
        bytes memory data = bytes.concat(OloOps.header(c), OloOps.place(0, TB - 10, true, SIZE, 7280));
        _run(me, _two(_flip(id, 0, 0, Flips.NO_ENTRY), Streams.op(true, data)));
        (, address maker) = _filled(7230);
        assertEq(maker, address(clone), "flipped");
        (, maker) = _filled(7280);
        assertEq(maker, address(mine), "and placed");
    }

    /// A relayed bulk of the delegate's, sent by anyone: the flip and the take as the owner's own bulk runs them.
    function test_aRelayedBulkFlips() public {
        uint32 id = _pair(7240, 0, 7340, SIZE);
        _fill(7340, SIZE);
        Op[] memory ops = _two(_flip(id, 0, 0, 3), _sell(SIZE, OloOps.poolList(OloOps.poolEntry(7240, PB))));
        (, uint64 generation,,,,) = mine.delegateOf(del);
        uint256 nonce = mine.signedNonce(del);
        bytes32 digest = BrokerSig.digest(mine, Settlement.Internal, ops, generation, nonce, type(uint64).max);
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(DEL_PK, digest);
        vm.prank(address(0xCAFE));
        mine.relayBulk(
            Settlement.Internal, Ops.pack(ops), generation, type(uint64).max, nonce, abi.encodePacked(r, s, v)
        );
        (uint256 filled, address maker) = _filled(7240);
        assertEq(maker, address(clone));
        assertEq(filled, SIZE);
    }

    // ------------------------------------------------------------- skipped

    /// The flip reverts (the FTM clone paused): the take runs with its list as given, past the empty leg to the next
    /// entry.
    function test_aFailedFlipIsSkipped() public {
        uint32 id = _pair(7250, 0, 7350, SIZE);
        _fill(7350, SIZE);
        vm.prank(ftm);
        clone.setPaused(true);
        bytes memory list = OloOps.poolList(bytes.concat(OloOps.poolEntry(7250, PB), _e(oBid)));
        _run(me, _two(_flip(id, 0, 0, 3), _sell(SIZE, list)));
        (uint256 filled,) = _filled(7350);
        assertEq(filled, SIZE, "the ask unflipped");
        (filled,) = _filled(oBid.pos);
        assertEq(filled, SIZE, "the fixture's bid took the sale");
    }

    /// The FTM clone's owner flipping its own pair from its own clone: the strategy's call back into the clone is
    /// Locked, so the flip is skipped and the take goes on.
    function test_aFlipOfTheClonesOwnPairIsSkipped() public {
        uint32 id = _pair(7255, 0, 7355, SIZE);
        _fill(7355, SIZE);
        bytes memory list = OloOps.poolList(bytes.concat(OloOps.poolEntry(7255, PB), _e(oBid)));
        vm.prank(ftm);
        clone.runBulk(Settlement.Internal, Ops.pack(_two(_flip(id, 0, 0, 3), _sell(SIZE, list))));
        (uint256 filled,) = _filled(7355);
        assertEq(filled, SIZE, "the ask unflipped");
        (filled,) = _filled(oBid.pos);
        assertEq(filled, SIZE, "the fixture's bid took the sale");
        (FlipPair memory p, bool live) = strategy.pairOf(c, id);
        assertTrue(live);
        assertEq(p.bidPos, 7255);
    }

    /// A strategy's rest is written only when it names the side the take takes: a bid for a sell. A bid's position
    /// replaces a stale entry; an ask's, or a short answer, leaves the entry as named.
    function test_aRestIsWrittenOnlyOnItsSide() public {
        RogueStrategy rogue = new RogueStrategy(router);
        Op memory flip = Flips.op(address(rogue), MarketWord.unwrap(c), 1, 0, 0, 0, 3);

        uint256 snap = vm.snapshotState();
        rogue.set(2, REST_KNOWN | REST_BID | oBid.pos);
        _run(me, _two(flip, _sell(SIZE, OloOps.poolList(OloOps.poolEntry(9999, TB)))));
        (uint256 filled,) = _filled(oBid.pos);
        assertEq(filled, SIZE, "the stale entry patched to the bid");
        vm.revertToState(snap);

        snap = vm.snapshotState();
        rogue.set(2, REST_KNOWN | oBid.pos);
        _run(me, _two(flip, _sell(SIZE, _l(oBid))));
        (filled,) = _filled(oBid.pos);
        assertEq(filled, SIZE, "an ask's position: the entry as named");
        vm.revertToState(snap);

        rogue.set(3, 0);
        _run(me, _two(flip, _sell(SIZE, _l(oBid))));
        (filled,) = _filled(oBid.pos);
        assertEq(filled, SIZE, "a short answer: the entry as named");
    }

    // ------------------------------------------------------------- refused

    /// A Flip no take follows: alone, or after the bulk's last take.
    function test_aFlipNoTakeFollowsIsBadFlip() public {
        uint32 id = _pair(7260, 0, 7360, SIZE);
        Op[] memory alone = new Op[](1);
        alone[0] = _flip(id, 0, 0, 3);
        _runExpect(me, alone, IBroker.BadFlip.selector);
        _runExpect(me, _two(_sell(SIZE, _l(oBid)), _flip(id, 0, 0, 3)), IBroker.BadFlip.selector);
    }

    /// An entry whose 8 bytes do not lie in its take's list is BadFlip, whatever the flip did (here it reverts).
    function test_anEntryOutsideItsListIsBadFlip() public {
        RogueStrategy rogue = new RogueStrategy(router);
        // the list is 11 bytes: its segment's 3, then one entry of 8
        Op memory outside = Flips.op(address(rogue), MarketWord.unwrap(c), 1, 0, 0, 0, 4);
        _runExpect(me, _two(outside, _sell(SIZE, _l(oBid))), IBroker.BadFlip.selector);
        Op memory inside = Flips.op(address(rogue), MarketWord.unwrap(c), 1, 0, 0, 0, 3);
        _run(me, _two(inside, _sell(SIZE, _l(oBid))));
    }

    /// A take index past the take: 1 for a typed take, or past a stream's TAKE ops.
    function test_aTakePastTheTakesIsBadFlip() public {
        RogueStrategy rogue = new RogueStrategy(router);
        Op memory second = Flips.op(address(rogue), MarketWord.unwrap(c), 1, 0, 0, 1, 3);
        _runExpect(me, _two(second, _sell(SIZE, _l(oBid))), IBroker.BadFlip.selector);
        bytes memory data = bytes.concat(OloOps.header(c), OloOps.takeOp(0, false, 0, SIZE, 0, _l(oBid)));
        _runExpect(me, _two(second, Streams.op(true, data)), IBroker.BadFlip.selector);
    }

    /// The book is never a strategy: a call of the book from the clone would act on its account.
    function test_theBookIsNoStrategy() public {
        Op memory flip = Flips.op(address(book), MarketWord.unwrap(c), 1, 0, 0, 0, 3);
        _runExpect(me, _two(flip, _sell(SIZE, _l(oBid))), IBroker.BadFlip.selector);
    }

    /// A Flip's header with bit 7 set is no operation, and one cut short is refused before its strategy is called.
    function test_aBadFlipHeaderOrLengthIsBadOps() public {
        bytes memory take = Ops.pack(_one(_sell(SIZE, _l(oBid))));
        Op memory flip = _flip(1, 0, 0, 3);
        vm.prank(me);
        vm.expectRevert(IBroker.BadOps.selector);
        mine.runBulk(Settlement.Internal, bytes.concat(bytes1(0x88), flip.list, take));
        vm.prank(me);
        vm.expectRevert(IBroker.BadOps.selector);
        mine.runBulk(Settlement.Internal, bytes.concat(bytes1(uint8(OpKind.Flip)), new bytes(60)));
    }

    /// A Flip makes the take after it no wider: a delegate whose seat has no take still cannot take.
    function test_aFlipGrantsNoAction() public {
        address claimer = address(0xC1A1);
        vm.prank(me);
        mine.addDelegate(claimer, true, Acts.CLAIM, uint64(block.timestamp + 1 days));
        uint32 id = _pair(7270, 0, 7370, SIZE);
        _fill(7370, SIZE);
        _runExpect(
            claimer,
            _two(_flip(id, 0, 0, 3), _sell(SIZE, OloOps.poolList(OloOps.poolEntry(7270, PB)))),
            IBroker.ActionDenied.selector
        );
        (uint256 filled,) = _filled(7370);
        assertEq(filled, SIZE, "the flip reverted with the bulk");
    }

    function _one(Op memory a) internal pure returns (Op[] memory ops) {
        ops = new Op[](1);
        ops[0] = a;
    }
}
