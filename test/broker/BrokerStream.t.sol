// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Limitorder Technology Pte. Ltd.
pragma solidity 0.8.38;

import {Vm} from "forge-std/Vm.sol";
import {BrokerFixture} from "./BrokerFixture.sol";
import {Acts, BrokerSig, Op, Ops, Streams} from "./BrokerTestLib.sol";
import {OloOps} from "olobook/test/OloOps.sol";
import {Broker} from "../../src/broker/Broker.sol";
import {IBroker, OpKind, Settlement} from "../../src/broker/IBroker.sol";
import {IClone} from "../../src/interfaces/IClone.sol";
import {MockERC20} from "olobook/test/utils/MockERC20.sol";
import {IOloBookBase} from "olobook/src/interfaces/IOloBookBase.sol";
import {IOloPayCallback} from "olobook/src/interfaces/IOloPayCallback.sol";
import {C_KEY_MASK} from "olobook/src/types/Market.sol";
import {MarketWord} from "olobook/src/interfaces/MarketWord.sol";
import {PriceGrid} from "olobook/src/libraries/PriceGrid.sol";

/// A bulk's `Stream` operation (IBroker `runBulk`): the book's multicall data run as one book call, its takes, claims,
/// places, modifies and cancels settled as one net amount a token; and `ownerSeries`, the owner's calls on the clone in
/// one transaction.
contract BrokerStreamTest is BrokerFixture {
    address internal delegate = address(0xD00D);

    function setUp() public override {
        super.setUp();
        vm.startPrank(taker);
        book.deposit(address(base), 1e24);
        book.deposit(address(quote), 1e24);
        vm.stopPrank();
    }

    // ----------------------------------------------------------- the stream

    /// The clone's bid filled, then one stream sells the base it bought into another maker's bid and claims the fill:
    /// the TAKE runs first (the book's order) and the CLAIM after it pays for it, with no pull and no AUTO.
    function test_aClaimPaysForATakeInOneStream() public {
        uint256 escrow = PriceGrid.quoteUp(LOT, T);
        vm.startPrank(account);
        broker.depositToBook(address(quote), escrow);
        broker.place(OloOps.key(c), OloOps.placeW(true, T, LOT, 900, 0));
        vm.stopPrank();
        _sellInto(900);
        assertEq(book.balanceOf(baseId, address(broker)), 0, "the fill is not claimed yet");
        address bidder = _plain(T - 1, true, LOT);

        uint256 baseWallet = base.balanceOf(account);
        uint256 quoteWallet = quote.balanceOf(account);
        bytes memory data = bytes.concat(
            OloOps.header(c),
            OloOps.takeOp(0, false, 0, LOT, 0, OloOps.poolList(_poolEntry(bidder))),
            OloOps.claim(0, 900)
        );
        _runStream(false, data);
        (, uint256 open,,,) = book.orderOf(c, posOf[bidder]);
        assertEq(open, 0, "the bid was sold into");
        (, open,,,) = book.orderOf(c, 900);
        assertEq(open, 0);
        assertEq(book.balanceOf(baseId, address(broker)), 0, "the claim's base paid the take");
        assertGt(book.balanceOf(quoteId, address(broker)), 0, "the take's quote stays in the account");
        assertEq(base.balanceOf(account), baseWallet, "no pull");
        assertEq(quote.balanceOf(account), quoteWallet, "no pull");
        _noResidue();
    }

    /// The same stream with the CLAIM left out reverts in the book: the account holds no base to sell.
    function test_aTakeTheAccountCannotPayRevertsWithoutAuto() public {
        address bidder = _plain(T - 1, true, LOT);
        bytes memory data =
            bytes.concat(OloOps.header(c), OloOps.takeOp(0, false, 0, LOT, 0, OloOps.poolList(_poolEntry(bidder))));
        vm.prank(account);
        vm.expectRevert(IOloBookBase.InsufficientBalance.selector);
        broker.runBulk(Settlement.Internal, _bulk(false, data));
    }

    /// With AUTO the book asks the clone once a token for what the account lacks: two places on one side pull their
    /// escrow in one transfer, from the owner's wallet straight into the book.
    function test_autoPullsTheNetOnceAToken() public {
        bytes memory data =
            bytes.concat(OloOps.header(c), OloOps.place(0, T, true, LOT, 901), OloOps.place(0, T - 1, true, LOT, 902));
        uint256 want = PriceGrid.quoteUp(LOT, T) + PriceGrid.quoteUp(LOT, T - 1);
        uint256 before = quote.balanceOf(account);
        // the book's one callback for the token, for the whole escrow
        vm.expectCall(address(broker), abi.encodeCall(IOloPayCallback.oloPayCallback, (address(quote), want)), 1);
        _runStream(true, data);
        assertEq(before - quote.balanceOf(account), want, "the escrow, exactly");
        assertEq(book.balanceOf(quoteId, address(broker)), 0);
        (,,,, address maker) = book.orderOf(c, 902);
        assertEq(maker, address(broker));
        _noResidue();
    }

    /// A TAKE with REST is `takeThenRest`: what the fills leave rests at the limit in the clone's position.
    function test_aTakeWithRestRestsTheRemainder() public {
        address seller = _plain(T, false, LOT);
        bytes memory data = bytes.concat(
            OloOps.header(c), OloOps.takeRestOp(0, true, 0, 2 * LOT, T, 903, OloOps.poolList(_poolEntry(seller)))
        );
        _runStream(true, data);
        (uint256 tick, uint256 open,, bool isBid, address maker) = book.orderOf(c, 903);
        assertEq(maker, address(broker));
        assertTrue(isBid);
        assertEq(tick, T);
        assertEq(open, LOT, "the unfilled half rests");
        assertEq(book.balanceOf(baseId, address(broker)), LOT, "the filled half, bought");
        _noResidue();
    }

    /// A stream modifies and cancels the clone's orders; a cancel's release stays in the account.
    function test_modifyAndCancelInAStream() public {
        _runStream(
            true,
            bytes.concat(OloOps.header(c), OloOps.place(0, T, false, LOT, 904), OloOps.place(0, T, false, LOT, 905))
        );
        _runStream(false, bytes.concat(OloOps.header(c), OloOps.modify(0, 904, T + 5, 2 * LOT), OloOps.cancel(0, 905)));
        (uint256 tick, uint256 open,,,) = book.orderOf(c, 904);
        assertEq(tick, T + 5);
        assertEq(open, 2 * LOT, "the increase paid by the cancel's release");
        (, open,,,) = book.orderOf(c, 905);
        assertEq(open, 0);
        assertEq(book.balanceOf(baseId, address(broker)), 0, "the release went into the increase");
    }

    // ------------------------------------------------------- in the bulk

    /// A Stream names no key: the operation after it with SAME_KEY takes the key of the one before the stream, and a
    /// header word of 0 is that key too.
    function test_aStreamKeepsTheBulksKey() public {
        uint256 k = MarketWord.unwrap(OloOps.key(c));
        Op[] memory ops = new Op[](3);
        ops[0] = Op(OpKind.Place, k, OloOps.placeW(true, T, LOT, 906, 0x04), 0, 0, "");
        ops[1] =
            Streams.op(true, bytes.concat(abi.encodePacked(uint8(1), uint256(0)), OloOps.place(0, T, true, LOT, 907)));
        ops[2] = Op(OpKind.Place, k, OloOps.placeW(true, T, LOT, 908, 0x04), 0, 0, "");
        bytes memory packed = Ops.pack(ops);
        // the third operation carries SAME_KEY: no key after the stream
        assertEq(packed.length, 65 + 4 + ops[1].list.length + 33);
        vm.prank(account);
        broker.runBulk(Settlement.Internal, packed);
        for (uint32 pos = 906; pos <= 908; ++pos) {
            (,,,, address maker) = book.orderOf(c, pos);
            assertEq(maker, address(broker));
        }
    }

    /// The header as the book reads it (its Ops event logs it): a zero word is the bulk's current key, a word that is not
    /// 0 goes as given (here the market's C, under which a CANCEL settles): `_stream`'s two header blocks.
    function test_theBookReadsTheHeaderItsZeroWordsTheBulksKey() public {
        uint256 k = MarketWord.unwrap(OloOps.key(c));
        Op[] memory ops = new Op[](2);
        ops[0] = Op(OpKind.Place, k, OloOps.placeW(true, T, LOT, 920, 0x04), 0, 0, "");
        ops[1] = Streams.op(
            true,
            bytes.concat(
                abi.encodePacked(uint8(2), uint256(0), MarketWord.unwrap(c)),
                OloOps.place(0, T, true, LOT, 921),
                abi.encodePacked(uint8(0x02), uint8(1), uint32(920))
            )
        );
        vm.recordLogs();
        vm.prank(account);
        broker.runBulk(Settlement.Internal, Ops.pack(ops));
        bytes memory logged = _opsLogged();
        assertEq(uint8(logged[0]), 2, "two header words");
        assertEq(_wordAt(logged, 1), k, "the zero word: the bulk's key");
        assertEq(_wordAt(logged, 33), MarketWord.unwrap(c), "the C as given");
        (, uint256 open920,,,) = book.orderOf(c, 920);
        (,,,, address maker921) = book.orderOf(c, 921);
        assertEq(open920, 0, "cancelled under the C");
        assertEq(maker921, address(broker), "placed under the key");
    }

    /// A Stream the bulk's last operation, the call data run on past the bulk's bytes with junk: the same book call, the
    /// same orders (`_walkStream` reads only within the stream; the data's offset is its own).
    function test_junkAfterAStreamChangesNothing() public {
        bytes memory data = bytes.concat(
            abi.encodePacked(uint8(1), MarketWord.unwrap(OloOps.key(c))),
            OloOps.place(0, T, true, LOT, 930),
            OloOps.place(0, T - 1, true, LOT, 931)
        );
        bytes memory call_ = abi.encodeCall(broker.runBulk, (Settlement.Internal, _bulk(true, data)));
        uint256 snap = vm.snapshotState();
        vm.recordLogs();
        vm.prank(account);
        (bool ok,) = address(broker).call(call_);
        assertTrue(ok);
        bytes memory plain = _opsLogged();
        vm.revertToState(snap);
        vm.recordLogs();
        vm.prank(account);
        (ok,) = address(broker).call(bytes.concat(call_, bytes32(type(uint256).max), bytes32(uint256(0xbeef))));
        assertTrue(ok, "junk after the call data");
        assertEq(_opsLogged(), plain, "the same stream to the book");
        (,,,, address maker) = book.orderOf(c, 931);
        assertEq(maker, address(broker));
    }

    /// The `ops` of the last Ops event recorded.
    function _opsLogged() internal returns (bytes memory ops) {
        Vm.Log[] memory logs = vm.getRecordedLogs();
        bytes32 topic = keccak256("Ops(address,bytes)");
        for (uint256 i = logs.length; i > 0; --i) {
            if (logs[i - 1].topics[0] == topic) return abi.decode(logs[i - 1].data, (bytes));
        }
        revert("no Ops event");
    }

    function _wordAt(bytes memory b, uint256 at) internal pure returns (uint256 w) {
        assembly ("memory-safe") {
            w := mload(add(add(b, 0x20), at))
        }
    }

    /// A stream first, its header word 0 with no key before it: the book finds no market.
    function test_aZeroHeaderWordWithNoKeyFindsNoMarket() public {
        bytes memory data = bytes.concat(abi.encodePacked(uint8(1), uint256(0)), OloOps.place(0, T, true, LOT, 909));
        vm.prank(account);
        vm.expectRevert();
        broker.runBulk(Settlement.Internal, _bulk(true, data));
    }

    /// Every op of a stream counts toward the bulk's 64, the stream among them.
    function test_aStreamsOpsCountTowardTheLimit() public {
        vm.prank(account);
        broker.depositToBook(address(quote), 1e18);
        bytes memory ops64;
        for (uint32 i; i < 64; ++i) {
            ops64 = bytes.concat(ops64, OloOps.place(0, T - i, true, LOT, 1_100 + i));
        }
        _runStream(false, bytes.concat(OloOps.header(c), ops64));
        (,,,, address maker) = book.orderOf(c, 1_163);
        assertEq(maker, address(broker));

        bytes memory ops65 = bytes.concat(ops64, OloOps.place(0, T - 64, true, LOT, 1_164));
        vm.prank(account);
        vm.expectRevert(IBroker.BulkTooLarge.selector);
        broker.runBulk(Settlement.Internal, _bulk(false, bytes.concat(OloOps.header(c), ops65)));

        Op[] memory mixed = new Op[](2);
        mixed[0] = Op(OpKind.Place, MarketWord.unwrap(OloOps.key(c)), OloOps.placeW(true, T, LOT, 1_165, 0), 0, 0, "");
        mixed[1] = Streams.op(false, bytes.concat(OloOps.header(c), ops64));
        vm.prank(account);
        vm.expectRevert(IBroker.BulkTooLarge.selector);
        broker.runBulk(Settlement.Internal, Ops.pack(mixed));
    }

    /// A stream whose length runs past the bulk is cut short: BadOps, as any operation.
    function test_aStreamPastTheBulkIsBadOps() public {
        bytes memory data = bytes.concat(OloOps.header(c), OloOps.place(0, T, true, LOT, 910));
        bytes memory packed = _bulk(true, data);
        bytes memory cut = new bytes(packed.length - 1);
        for (uint256 i; i < cut.length; ++i) {
            cut[i] = packed[i];
        }
        vm.prank(account);
        vm.expectRevert(IBroker.BadOps.selector);
        broker.runBulk(Settlement.Internal, cut);
    }

    // ------------------------------------------------------- refusals

    function test_whatAStreamRefuses() public {
        bytes memory h = OloOps.header(c);
        bytes[9] memory bad = [
            bytes(""), // no header
            h, // a header and no op
            bytes.concat(h, OloOps.deposit(quoteId, 1)), // the deposit is depositToBook's
            bytes.concat(h, OloOps.withdraw(quoteId, 1)), // it would pay the clone
            bytes.concat(h, hex"00000000000000"), // no code
            bytes.concat(h, hex"08000000000000"), // past TAKE
            bytes.concat(h, OloOps.place(1, T, true, LOT, 911)), // a market past the header
            bytes.concat(h, hex"0100000000"), // a place cut short
            bytes.concat(h, OloOps.place(0, T, true, LOT, 912), OloOps.withdraw(quoteId, 1)) // a refusal after an op
        ];
        for (uint256 i; i < bad.length; ++i) {
            vm.prank(account);
            vm.expectRevert(IBroker.BadStreamOp.selector);
            broker.runBulk(Settlement.Internal, _bulk(true, bad[i]));
        }
    }

    /// Under OwnerWallet a stream's CANCEL and CLAIM are refused: the book's multicall releases into the account
    /// alone, not where the bulk's settlement says. Its places and takes run.
    function test_ownerWalletRefusesAStreamsReleases() public {
        bytes memory h = OloOps.header(c);
        vm.startPrank(account);
        vm.expectRevert(IBroker.BadStreamOp.selector);
        broker.runBulk(Settlement.OwnerWallet, _bulk(true, bytes.concat(h, OloOps.claim(0, 913))));
        vm.expectRevert(IBroker.BadStreamOp.selector);
        broker.runBulk(Settlement.OwnerWallet, _bulk(true, bytes.concat(h, OloOps.cancel(0, 913))));
        broker.runBulk(Settlement.OwnerWallet, _bulk(true, bytes.concat(h, OloOps.place(0, T, true, LOT, 913))));
        vm.stopPrank();
        (,,,, address maker) = book.orderOf(c, 913);
        assertEq(maker, address(broker));
    }

    // ------------------------------------------------------- delegates

    /// A delegate needs each op's own action: TAKE needs take, a TAKE with REST take-and-rest, as their entries do.
    function test_aDelegateNeedsEachOpsAction() public {
        address seller = _plain(T, false, 4 * LOT);
        bytes memory takeOnly =
            bytes.concat(OloOps.header(c), OloOps.takeOp(0, true, 0, LOT, 0, OloOps.poolList(_poolEntry(seller))));
        bytes memory rest = bytes.concat(
            OloOps.header(c), OloOps.takeRestOp(0, true, 0, LOT, T, 914, OloOps.poolList(_poolEntry(seller)))
        );
        vm.prank(account);
        broker.addDelegate(delegate, true, Acts.PLACE | Acts.TAKE, uint64(block.timestamp + 1 days));
        vm.startPrank(delegate);
        broker.runBulk(Settlement.Internal, _bulk(true, takeOnly));
        vm.expectRevert(IBroker.ActionDenied.selector);
        broker.runBulk(Settlement.Internal, _bulk(true, rest));
        vm.expectRevert(IBroker.ActionDenied.selector);
        broker.runBulk(Settlement.Internal, _bulk(true, bytes.concat(OloOps.header(c), OloOps.cancel(0, 914))));
        vm.stopPrank();
        vm.prank(account);
        broker.updateDelegate(delegate, true, Acts.PLACE | Acts.TAKE | Acts.TAKE_REST, uint64(block.timestamp + 1 days));
        vm.prank(delegate);
        broker.runBulk(Settlement.Internal, _bulk(true, rest));
    }

    /// A scoped delegate runs a stream only on markets it is allowed: every market the header names.
    function test_aDelegateNeedsEveryHeaderMarket() public {
        vm.startPrank(account);
        broker.addDelegate(delegate, false, Acts.ALL, uint64(block.timestamp + 1 days));
        vm.stopPrank();
        bytes memory data = bytes.concat(OloOps.header(c), OloOps.place(0, T, true, LOT, 915));
        vm.prank(delegate);
        vm.expectRevert(IBroker.MarketDenied.selector);
        broker.runBulk(Settlement.Internal, _bulk(true, data));
        vm.prank(account);
        broker.allowMarket(delegate, m, true);
        vm.prank(delegate);
        broker.runBulk(Settlement.Internal, _bulk(true, data));
        // a second header market it is not allowed, even with no op on it
        MarketWord other = book.configOf(book.listMarketQuote(address(base), address(quote), 100, 6, 1, 0));
        bytes memory two = bytes.concat(
            abi.encodePacked(uint8(2), MarketWord.unwrap(c), MarketWord.unwrap(other)),
            OloOps.place(0, T, true, LOT, 916)
        );
        vm.prank(delegate);
        vm.expectRevert(IBroker.MarketDenied.selector);
        broker.runBulk(Settlement.Internal, _bulk(true, two));
    }

    /// A paused or expired delegate runs no stream; its pull draws on the owner's allowance, as the owner's own.
    function test_aDelegatesStreamIsPausedExpiredAndWithinTheAllowance() public {
        bytes memory data = bytes.concat(OloOps.header(c), OloOps.place(0, T, true, LOT, 917));
        vm.startPrank(account);
        broker.addDelegate(delegate, true, Acts.ALL, uint64(block.timestamp + 1 days));
        quote.approve(address(broker), PriceGrid.quoteUp(LOT, T) - 1);
        vm.stopPrank();
        vm.prank(delegate);
        vm.expectRevert(IBroker.AllowanceShort.selector);
        broker.runBulk(Settlement.Internal, _bulk(true, data));
        vm.prank(account);
        quote.approve(address(broker), PriceGrid.quoteUp(LOT, T));
        vm.prank(delegate);
        broker.runBulk(Settlement.Internal, _bulk(true, data));
        assertEq(quote.allowance(account, address(broker)), 0, "the pull spent the allowance");

        vm.prank(account);
        broker.setPaused(true);
        vm.prank(delegate);
        vm.expectRevert(IBroker.Paused.selector);
        broker.runBulk(Settlement.Internal, _bulk(false, bytes.concat(OloOps.header(c), OloOps.cancel(0, 917))));
        vm.prank(account);
        broker.setPaused(false);
        vm.warp(block.timestamp + 1 days);
        vm.prank(delegate);
        vm.expectRevert(IBroker.DelegateExpired.selector);
        broker.runBulk(Settlement.Internal, _bulk(false, bytes.concat(OloOps.header(c), OloOps.cancel(0, 917))));
    }

    /// A delegate's signed bulk carries its stream: the signature covers the stream's bytes.
    function test_aRelayedBulkRunsAStream() public {
        uint256 pk = 0xD11;
        address signer = vm.addr(pk);
        vm.prank(account);
        broker.addDelegate(signer, true, Acts.ALL, uint64(block.timestamp + 1 days));
        Op[] memory ops = new Op[](1);
        ops[0] = Streams.op(true, bytes.concat(OloOps.header(c), OloOps.place(0, T, true, LOT, 918)));
        (, uint64 gen,,,,) = broker.delegateOf(signer);
        (uint8 v, bytes32 r, bytes32 s) =
            vm.sign(pk, BrokerSig.digest(broker, Settlement.Internal, ops, gen, 0, type(uint64).max));
        broker.relayBulk(Settlement.Internal, Ops.pack(ops), gen, type(uint64).max, 0, abi.encodePacked(r, s, v));
        (,,,, address maker) = book.orderOf(c, 918);
        assertEq(maker, address(broker));
        assertEq(broker.signedNonce(signer), 1);
    }

    // ------------------------------------------------------- a listing

    /// Under `listOpenAndRun` a header word of 0 is the market just listed.
    function test_listOpenAndRunsStreamNamesTheNewMarket() public {
        MockERC20 base2 = new MockERC20("Base 4", "B4", 6);
        MockERC20 quote2 = new MockERC20("Quote 4", "Q4", 6);
        base2.mint(account, 10 * LOT);
        vm.prank(account);
        base2.approve(address(broker), type(uint256).max);
        Op[] memory ops = new Op[](1);
        ops[0] = Streams.op(
            true,
            bytes.concat(
                abi.encodePacked(uint8(1), uint256(0)),
                OloOps.place(0, T, false, LOT, 7),
                OloOps.place(0, T + 1, false, LOT, 8)
            )
        );
        vm.prank(account);
        (uint32 id, MarketWord k) =
            broker.listOpenAndRun(address(base2), address(quote2), 50, 6, 1, 0, Ops.pack(ops), Settlement.Internal);
        MarketWord cur = book.configOf(id);
        assertEq(MarketWord.unwrap(cur) & C_KEY_MASK, MarketWord.unwrap(k));
        (,,,, address maker) = book.orderOf(cur, 8);
        assertEq(maker, address(broker));
        assertEq(base2.balanceOf(account), 8 * LOT);
    }

    // ------------------------------------------------------- ownerSeries

    /// A delegate seated, scoped and allowed a market in one transaction, with a deposit and a stream.
    function test_ownerSeriesSetsUpADelegateInOneTransaction() public {
        bytes[] memory calls = new bytes[](4);
        calls[0] = abi.encodeCall(IBroker.addDelegate, (delegate, false, Acts.PLACE, uint64(block.timestamp + 1 days)));
        calls[1] = abi.encodeCall(IBroker.allowMarket, (delegate, m, true));
        calls[2] = abi.encodeCall(IBroker.depositToBook, (address(quote), 3 * LOT));
        calls[3] = abi.encodeCall(
            IBroker.runBulk,
            (Settlement.Internal, _bulk(false, bytes.concat(OloOps.header(c), OloOps.place(0, T, true, LOT, 919))))
        );
        vm.prank(account);
        broker.ownerSeries(calls);
        (,, uint16 actions,, bool active, bool all) = broker.delegateOf(delegate);
        assertTrue(active);
        assertFalse(all);
        assertEq(actions, Acts.PLACE);
        (, uint64 gen,,,,) = broker.delegateOf(delegate);
        assertTrue(broker.marketAllowed(delegate, gen, m));
        (,,,, address maker) = book.orderOf(c, 919);
        assertEq(maker, address(broker));
        assertEq(book.balanceOf(quoteId, address(broker)), 3 * LOT - PriceGrid.quoteUp(LOT, T));
        _noResidue();
    }

    /// Two withdrawals in one transaction, each the owner's own.
    function test_ownerSeriesWithdrawsTwoTokens() public {
        vm.startPrank(account);
        broker.depositToBook(address(base), LOT);
        broker.depositToBook(address(quote), 2 * LOT);
        bytes[] memory calls = new bytes[](2);
        calls[0] = abi.encodeCall(IBroker.withdraw, (address(base), LOT));
        calls[1] = abi.encodeCall(IBroker.withdraw, (address(quote), 2 * LOT));
        uint256 b0 = base.balanceOf(account);
        uint256 q0 = quote.balanceOf(account);
        broker.ownerSeries(calls);
        vm.stopPrank();
        assertEq(base.balanceOf(account) - b0, LOT);
        assertEq(quote.balanceOf(account) - q0, 2 * LOT);
    }

    /// Only the owner; the first call that reverts reverts the whole with its reason.
    function test_ownerSeriesIsTheOwnersAndAllOrNothing() public {
        bytes[] memory calls = new bytes[](2);
        calls[0] = abi.encodeCall(IBroker.addDelegate, (delegate, true, Acts.ALL, uint64(block.timestamp + 1 days)));
        calls[1] = abi.encodeCall(IBroker.addDelegate, (address(0), true, Acts.ALL, uint64(block.timestamp + 1 days)));
        vm.prank(delegate);
        vm.expectRevert(IClone.NotOwner.selector);
        broker.ownerSeries(calls);
        vm.prank(account);
        vm.expectRevert(IBroker.BadDelegate.selector);
        broker.ownerSeries(calls);
        (,,,, bool active,) = broker.delegateOf(delegate);
        assertFalse(active, "the first call reverted with the second");
    }

    // ------------------------------------------------------- helpers

    function _bulk(bool auto_, bytes memory data) internal pure returns (bytes memory) {
        Op[] memory ops = new Op[](1);
        ops[0] = Streams.op(auto_, data);
        return Ops.pack(ops);
    }

    function _runStream(bool auto_, bytes memory data) internal {
        vm.prank(account);
        broker.runBulk(Settlement.Internal, _bulk(auto_, data));
    }

    /// The taker sells LOT into the bid at `pos` (tick T), from its account.
    function _sellInto(uint32 pos) internal {
        vm.prank(taker);
        book.take(OloOps.key(c), OloOps.poolList(OloOps.poolEntry(pos, T)), OloOps.tagW(c, OloOps.takeW(false, LOT, 0)));
    }
}
