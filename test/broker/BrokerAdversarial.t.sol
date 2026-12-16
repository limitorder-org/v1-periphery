// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Limitorder Technology Pte. Ltd.
pragma solidity 0.8.38;

import {BrokerFixture} from "./BrokerFixture.sol";
import {SettleFlags} from "olobook/src/libraries/Flags.sol";
import {Acts, BrokerSig, Op, Ops} from "./BrokerTestLib.sol";
import {OloOps} from "olobook/test/OloOps.sol";
import {Broker} from "../../src/broker/Broker.sol";
import {IBroker, OpKind, Settlement} from "../../src/broker/IBroker.sol";
import {MarketLib} from "olobook/src/types/Market.sol";
import {MarketWord} from "olobook/src/interfaces/MarketWord.sol";

using MarketLib for MarketWord;

/// Auth, allowance conservation, settlement, and revert atomicity.
/// The seeded loop uses SEED and STEPS below. It is one transaction, so the count is exact.
contract BrokerAdversarialTest is BrokerFixture {
    uint256 internal constant SEED = 0xAD7E25A1;
    uint256 internal constant STEPS = 40;
    address internal session = address(0xB0B);

    function test_regrantDropsAllowlistAndOldSignatures() public {
        uint256 pk = 0xA11CE;
        address signer = vm.addr(pk);
        uint64 life = uint64(block.timestamp + 3 days);
        vm.startPrank(account);
        broker.addDelegate(signer, false, actDefault, life);
        broker.allowMarket(signer, c.marketId(), true);
        vm.stopPrank();
        assertTrue(broker.marketAllowed(signer, 1, c.marketId()));

        Op[] memory ops = new Op[](1);
        ops[0] = Op(
            OpKind.Place, MarketWord.unwrap(OloOps.key(c)), OloOps.placeW(true, T, LOT, 400, SettleFlags.AUTO), 0, 0, ""
        );
        _relay(pk, ops, 1, 0);
        assertEq(quote.balanceOf(address(broker)), 0);

        vm.prank(account);
        broker.revokeDelegate(signer);
        ops[0] = Op(
            OpKind.Place, MarketWord.unwrap(OloOps.key(c)), OloOps.placeW(true, T, LOT, 401, SettleFlags.AUTO), 0, 0, ""
        );
        _relayExpect(pk, ops, 1, 1, IBroker.BadGeneration.selector);

        vm.startPrank(account);
        broker.addDelegate(signer, false, actDefault, life);
        vm.stopPrank();
        (uint64 expiry, uint64 gen,,,,) = broker.delegateOf(signer);
        assertEq(gen, 2);
        assertGt(expiry, block.timestamp);
        assertTrue(broker.marketAllowed(signer, 1, c.marketId()));
        assertFalse(broker.marketAllowed(signer, 2, c.marketId()));
        vm.prank(signer);
        vm.expectRevert(IBroker.MarketDenied.selector);
        broker.place(OloOps.key(c), OloOps.placeW(true, T, LOT, 402, SettleFlags.AUTO));
        _relayExpect(pk, ops, 1, 1, IBroker.BadGeneration.selector);
        vm.prank(account);
        broker.allowMarket(signer, c.marketId(), true);
        _relay(pk, ops, 2, 1);
        _noResidue();
    }

    /// The owner's allowance is the one bound: each pull takes exactly its shortfall from it, and one past it, a
    /// delegate's or the owner's own, reverts (AllowanceShort) with nothing moved.
    function test_allowanceConservationAcrossPullsAndReverts() public {
        vm.startPrank(account);
        broker.addDelegate(session, true, Acts.ALL, uint64(block.timestamp + 24 hours));
        quote.approve(address(broker), _qu(2 * LOT, T));
        vm.stopPrank();
        uint256 allowed0 = quote.allowance(account, address(broker));
        uint256 wallet0 = quote.balanceOf(account);
        uint256 spent;

        for (uint256 i; i < 2; ++i) {
            uint256 beforeAllowed = quote.allowance(account, address(broker));
            uint256 beforeWallet = quote.balanceOf(account);
            vm.prank(session);
            broker.place(OloOps.key(c), OloOps.placeW(true, T, LOT, uint32(410 + i), SettleFlags.AUTO));
            uint256 pull = beforeWallet - quote.balanceOf(account);
            spent += pull;
            assertEq(quote.allowance(account, address(broker)), beforeAllowed - pull);
            assertEq(book.balanceOf(quoteId, address(broker)), 0);
        }
        assertEq(spent, _qu(2 * LOT, T));
        assertEq(quote.balanceOf(account), wallet0 - spent);
        assertEq(quote.allowance(account, address(broker)), allowed0 - spent);

        // spent: the delegate's next pull is refused, and the owner's own, which draws on the same allowance
        uint256 walletStuck = quote.balanceOf(account);
        vm.prank(session);
        vm.expectRevert(IBroker.AllowanceShort.selector);
        broker.place(OloOps.key(c), OloOps.placeW(true, T, LOT, 420, SettleFlags.AUTO));
        vm.prank(account);
        vm.expectRevert(IBroker.AllowanceShort.selector);
        broker.place(OloOps.key(c), OloOps.placeW(true, T, LOT, 421, SettleFlags.AUTO));
        assertEq(quote.balanceOf(account), walletStuck);
        assertEq(quote.allowance(account, address(broker)), 0);
        _noResidue();
    }

    /// Seed SEED, STEPS iterations, the allowance finite. A pull, the owner's own (one roll in five) or a delegate's,
    /// takes its shortfall from the allowance or is refused past it, and a bad tick reverts without moving the wallet
    /// or the allowance.
    function test_seededPullsConserveTheAllowance() public {
        vm.startPrank(account);
        broker.addDelegate(session, true, Acts.ALL, uint64(block.timestamp + 24 hours));
        quote.approve(address(broker), _qu(8 * LOT, T));
        vm.stopPrank();
        uint256 spent;
        for (uint256 i; i < STEPS; ++i) {
            uint256 roll = uint256(keccak256(abi.encode(SEED, i)));
            uint256 allowed = quote.allowance(account, address(broker));
            uint256 wallet = quote.balanceOf(account);
            if (roll % 5 == 0) {
                vm.prank(account);
                vm.expectRevert();
                broker.place(OloOps.key(c), OloOps.placeW(true, 1, LOT, uint32(5000 + i), SettleFlags.AUTO));
                assertEq(quote.allowance(account, address(broker)), allowed);
                assertEq(quote.balanceOf(account), wallet);
            } else {
                address who = roll % 5 == 1 ? account : session;
                uint256 need = _qu(LOT, T);
                uint256 free = book.balanceOf(quoteId, address(broker));
                uint256 shortfall = free >= need ? 0 : need - free;
                if (shortfall > allowed) {
                    vm.prank(who);
                    vm.expectRevert(IBroker.AllowanceShort.selector);
                    broker.place(OloOps.key(c), OloOps.placeW(true, T, LOT, uint32(5000 + i), SettleFlags.AUTO));
                    assertEq(quote.allowance(account, address(broker)), allowed);
                    assertEq(quote.balanceOf(account), wallet);
                } else {
                    vm.prank(who);
                    broker.place(OloOps.key(c), OloOps.placeW(true, T, LOT, uint32(5000 + i), SettleFlags.AUTO));
                    assertEq(quote.balanceOf(account), wallet - shortfall);
                    assertEq(quote.allowance(account, address(broker)), allowed - shortfall);
                    spent += shortfall;
                }
            }
            assertEq(base.balanceOf(address(broker)), 0);
            assertEq(quote.balanceOf(address(broker)), 0);
            assertLe(broker.activeDelegates().length, 10);
        }
        assertEq(spent, _qu(8 * LOT, T));
    }

    function test_batchCancelOwnerWalletLeavesPreexisting() public {
        vm.prank(account);
        broker.depositToBook(address(base), LOT + 500);
        uint256[4] memory orders;
        orders[0] = OloOps.sub(T, LOT);
        uint256[3] memory posted = OloOps.batchW(OloOps.POST, false, 4, SettleFlags.AUTO, 0, orders);
        vm.prank(account);
        broker.manageBatch(OloOps.key(c), OloOps.tagW(c, posted[0]), [posted[1], posted[2]], Settlement.Internal);
        assertEq(book.balanceOf(baseId, address(broker)), 500);
        uint256 wallet = base.balanceOf(account);
        uint256[3] memory cancelled = OloOps.batchW(OloOps.CANCEL, false, 4, 0, 1, orders);
        vm.prank(account);
        broker.manageBatch(
            OloOps.key(c), OloOps.tagW(c, cancelled[0]), [cancelled[1], cancelled[2]], Settlement.OwnerWallet
        );
        assertEq(book.balanceOf(baseId, address(broker)), 500);
        assertEq(base.balanceOf(account), wallet + LOT);
        _noResidue();
    }

    function test_bulkClaimThenPlaceDoesNotSweepOrDoubleSpend() public {
        vm.prank(account);
        broker.depositToBook(address(quote), 1_000);
        vm.prank(account);
        broker.place(OloOps.key(c), OloOps.placeW(false, T, 2 * LOT, 430, SettleFlags.AUTO));
        vm.prank(taker);
        book.take(
            OloOps.key(c),
            OloOps.poolList(OloOps.poolEntry(430, T)),
            OloOps.tagW(c, OloOps.takeW(true, LOT, OloOps.WALLET))
        );
        uint256 free = book.balanceOf(quoteId, address(broker));
        assertEq(free, 1_000);
        uint256 placeWord = OloOps.placeW(true, T, LOT, 431, SettleFlags.AUTO);
        uint256 escrow = _escrow(placeWord);
        Op[] memory ops = new Op[](2);
        ops[0] = Op(OpKind.Claim, MarketWord.unwrap(OloOps.key(c)), OloOps.tagW(c, OloOps.posW(430, 0)), 0, 0, "");
        ops[1] = Op(OpKind.Place, MarketWord.unwrap(OloOps.key(c)), placeWord, 0, 0, "");
        uint256 wallet = quote.balanceOf(account);
        vm.prank(account);
        broker.runBulk(Settlement.OwnerWallet, Ops.pack(ops));
        assertEq(book.balanceOf(quoteId, address(broker)), 0);
        assertEq(quote.balanceOf(account), wallet + _qu(LOT, T) + 50 - (escrow - free));
        _noResidue();
    }

    /// A quote-mode buy sent with AUTO pulls its whole budget; the take pays at most that, and what it does not pay
    /// stays in the book account.
    function test_quoteModeBuyOnItsBudgetLeavesTheRestInTheBook() public {
        address maker = _plain(T, false, 5 * LOT);
        bytes memory list = OloOps.poolList(OloOps.poolEntry(posOf[maker], T));
        uint256 budget = _qu(LOT, T) + 40;
        uint256 params = OloOps.quoteW(true, budget, SettleFlags.AUTO);
        uint256 wallet = quote.balanceOf(account);
        vm.prank(account);
        (uint256 baseOut, uint256 quoteIn) = broker.take(OloOps.key(c), list, OloOps.tagW(c, params));
        assertGt(baseOut, 0);
        assertLe(quoteIn, budget);
        assertEq(wallet - quote.balanceOf(account), budget, "the pull is exactly the budget");
        assertEq(book.balanceOf(quoteId, address(broker)), budget - quoteIn, "the unspent part stays in the book");
        assertEq(book.balanceOf(baseId, address(broker)), baseOut);
        _noResidue();
    }

    /// The broker walks no list, so no walk bounds a take: 193 fills run, paid from the wallet.
    function test_aTakeOf193FillsRunsOnTheCallersPull() public {
        vm.prank(account);
        broker.depositToBook(address(base), 193 * LOT);
        bytes memory entries;
        for (uint256 i; i < 193; ++i) {
            uint32 pos = uint32(2000 + i);
            vm.prank(account);
            broker.place(OloOps.key(c), OloOps.placeW(false, T, LOT, pos, SettleFlags.AUTO));
            entries = bytes.concat(entries, OloOps.poolEntry(pos, T));
        }
        bytes memory list = OloOps.poolList(entries);
        uint256 params = OloOps.tagW(c, OloOps.takeW(true, 193 * LOT, SettleFlags.AUTO));
        address buyer = address(0xB1E);
        Broker other = Broker(factory.create(buyer));
        quote.mint(buyer, 1e30);
        vm.prank(buyer);
        quote.approve(address(other), type(uint256).max);
        uint256 pull = _walletPull(other, abi.encodeCall(other.take, (OloOps.key(c), list, params)));
        assertEq(uint128(pull), 0, "a buy pulls no base");
        uint256 wallet = quote.balanceOf(buyer);
        vm.prank(buyer);
        (uint256 baseOut, uint256 quoteIn) = other.take(OloOps.key(c), list, params);
        assertEq(baseOut, 193 * LOT);
        assertEq(quoteIn, pull >> 128);
        assertEq(wallet - quote.balanceOf(buyer), quoteIn);
        assertEq(book.balanceOf(quoteId, address(other)), 0);
        assertEq(quote.balanceOf(address(other)), 0);
    }

    function _relay(uint256 pk, Op[] memory ops, uint64 generation, uint256 nonce) internal {
        bytes32 digest = BrokerSig.digest(broker, Settlement.Internal, ops, generation, nonce, type(uint64).max);
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(pk, digest);
        vm.prank(address(0xCAFE));
        broker.relayBulk(
            Settlement.Internal, Ops.pack(ops), generation, type(uint64).max, nonce, abi.encodePacked(r, s, v)
        );
    }

    function _relayExpect(uint256 pk, Op[] memory ops, uint64 generation, uint256 nonce, bytes4 selector) internal {
        bytes32 digest = BrokerSig.digest(broker, Settlement.Internal, ops, generation, nonce, type(uint64).max);
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(pk, digest);
        vm.prank(address(0xCAFE));
        vm.expectRevert(selector);
        broker.relayBulk(
            Settlement.Internal, Ops.pack(ops), generation, type(uint64).max, nonce, abi.encodePacked(r, s, v)
        );
    }
}
