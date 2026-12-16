// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Limitorder Technology Pte. Ltd.
pragma solidity 0.8.38;

import {BrokerFixture} from "./BrokerFixture.sol";
import {Vm} from "forge-std/Vm.sol";
import {SettleFlags} from "olobook/src/libraries/Flags.sol";
import {OloOps} from "olobook/test/OloOps.sol";
import {IBroker, OpKind, Settlement} from "../../src/broker/IBroker.sol";
import {IOloBookBase} from "olobook/src/interfaces/IOloBookBase.sol";
import {MarketWord} from "olobook/src/interfaces/MarketWord.sol";
import {Acts, Op, Ops} from "./BrokerTestLib.sol";

/// The caller's AUTO, the book's own settle flag: an operation sent with it takes what the clone's book account lacks
/// from the owner's wallet, straight into the book by the book's callback, within the owner's allowance, a delegate's
/// pull as the owner's own; one sent without it uses the account alone, and the book reverts it when the account is
/// short, nothing moved. Its own words bound what it pays: there is no amount to size. Cancel and claim pull nothing.
contract BrokerPullTest is BrokerFixture {
    address internal trader = address(0xD7);
    bytes internal list;
    uint256 internal params;
    uint256 internal accountOnly;

    function setUp() public override {
        super.setUp();
        address maker = _plain(T, false, 5 * LOT);
        list = OloOps.poolList(OloOps.poolEntry(posOf[maker], T));
        params = OloOps.tagW(c, OloOps.takeW(true, LOT, SettleFlags.AUTO));
        accountOnly = OloOps.tagW(c, OloOps.takeW(true, LOT, 0));
        vm.startPrank(account);
        broker.addDelegate(trader, true, Acts.ALL, uint64(block.timestamp + 7 days));
        vm.stopPrank();
    }

    /// The quote a take of `params` needs from the wallet with the account empty.
    function _need() internal returns (uint256) {
        return _walletPull(abi.encodeCall(broker.take, (OloOps.key(c), list, params))) >> 128;
    }

    /// Without AUTO the account alone pays: short, the book reverts and nothing moves. With AUTO the wallet pays the
    /// shortfall.
    function test_withoutAutoTheAccountAloneAndShortReverts() public {
        uint256 need = _need();
        uint256 wallet = quote.balanceOf(account);
        vm.prank(trader);
        vm.expectRevert(IOloBookBase.InsufficientBalance.selector);
        broker.take(OloOps.key(c), list, accountOnly);
        assertEq(quote.balanceOf(account), wallet);

        vm.prank(trader);
        broker.take(OloOps.key(c), list, params);
        assertEq(wallet - quote.balanceOf(account), need);
        assertEq(book.balanceOf(quoteId, address(broker)), 0);
        assertEq(quote.allowance(address(broker), address(book)), 0, "the clone approves the book nothing");
        _noResidue();
    }

    /// The book account pays first: with part of the cost there, the wallet pays the rest; with all of it there, the
    /// take runs on the account alone, with AUTO or without, and draws nothing on the allowance.
    function test_theAccountPaysFirst() public {
        uint256 need = _need();
        vm.prank(account);
        broker.depositToBook(address(quote), need / 2);
        uint256 wallet = quote.balanceOf(account);
        vm.prank(trader);
        broker.take(OloOps.key(c), list, params);
        assertEq(wallet - quote.balanceOf(account), need - need / 2);
        assertEq(book.balanceOf(quoteId, address(broker)), 0);
        vm.startPrank(account);
        broker.depositToBook(address(quote), 2 * need);
        // a finite allowance from here: a pull would spend it
        quote.approve(address(broker), need);
        vm.stopPrank();
        wallet = quote.balanceOf(account);
        vm.prank(trader);
        broker.take(OloOps.key(c), list, params);
        vm.prank(trader);
        broker.take(OloOps.key(c), list, accountOnly);
        assertEq(quote.balanceOf(account), wallet);
        assertEq(
            quote.allowance(account, address(broker)), need, "the account's balance draws nothing on the allowance"
        );
        _noResidue();
    }

    /// The owner's allowance is the one bound on what comes from the wallet, a delegate's pull as the owner's own: a
    /// shortfall above it is refused and nothing moves, and each pull within it spends it.
    function test_theAllowanceIsTheOneBoundForADelegateAndTheOwner() public {
        uint256 need = _need();
        vm.prank(account);
        quote.approve(address(broker), 2 * need);
        uint256 wallet = quote.balanceOf(account);
        uint256 big = OloOps.tagW(c, OloOps.takeW(true, 4 * LOT, SettleFlags.AUTO));
        vm.prank(trader);
        vm.expectRevert(IBroker.AllowanceShort.selector);
        broker.take(OloOps.key(c), list, big);
        assertEq(quote.balanceOf(account), wallet);
        assertEq(quote.allowance(account, address(broker)), 2 * need);
        // the delegate's pull, then the owner's: both spend the one allowance
        vm.prank(trader);
        broker.take(OloOps.key(c), list, params);
        assertEq(quote.allowance(account, address(broker)), need);
        vm.prank(account);
        broker.take(OloOps.key(c), list, params);
        assertEq(quote.allowance(account, address(broker)), 0);
        assertEq(wallet - quote.balanceOf(account), 2 * need);
        vm.prank(trader);
        vm.expectRevert(IBroker.AllowanceShort.selector);
        broker.take(OloOps.key(c), list, params);
        _noResidue();
    }

    /// An allowance of 0 keeps every operation to the account: the owner's ERC-20 allowance is the aggregate bound.
    function test_aZeroAllowanceKeepsEveryOneToTheAccount() public {
        vm.prank(account);
        quote.approve(address(broker), 0);
        vm.prank(trader);
        vm.expectRevert(IBroker.AllowanceShort.selector);
        broker.take(OloOps.key(c), list, params);
        vm.prank(account);
        vm.expectRevert(IBroker.AllowanceShort.selector);
        broker.take(OloOps.key(c), list, params);
    }

    function test_aPullReportsTheOwnersShortAllowanceAndWallet() public {
        uint256 need = _need();
        vm.prank(account);
        quote.approve(address(broker), need - 1);
        vm.prank(account);
        vm.expectRevert(IBroker.AllowanceShort.selector);
        broker.take(OloOps.key(c), list, params);
        vm.prank(account);
        quote.approve(address(broker), type(uint256).max);
        uint256 bal = quote.balanceOf(account);
        vm.prank(account);
        quote.transfer(address(0xB0B), bal - (need - 1));
        vm.prank(account);
        vm.expectRevert(IBroker.WalletShort.selector);
        broker.take(OloOps.key(c), list, params);
    }

    /// A place with AUTO pulls what its escrow lacks, once. A delegate's pull is logged (Deposited); the owner's is the
    /// token's Transfer alone.
    function test_aPlacePullsItsEscrowShortfall() public {
        uint256 word = OloOps.placeW(true, T, LOT, 600, SettleFlags.AUTO);
        uint256 escrow = _escrow(word);
        vm.prank(account);
        broker.depositToBook(address(quote), escrow / 2);
        Op[] memory ops = new Op[](1);
        ops[0] = Op(OpKind.Place, MarketWord.unwrap(OloOps.key(c)), word, 0, 0, "");
        uint256 wallet = quote.balanceOf(account);
        vm.expectEmit(true, true, false, true, address(broker));
        emit IBroker.Deposited(trader, address(quote), escrow - escrow / 2);
        vm.prank(trader);
        broker.runBulk(Settlement.Internal, Ops.pack(ops));
        assertEq(wallet - quote.balanceOf(account), escrow - escrow / 2);
        assertEq(book.balanceOf(quoteId, address(broker)), 0);
        vm.recordLogs();
        ops[0].params = OloOps.placeW(true, T, LOT, 601, SettleFlags.AUTO);
        vm.prank(account);
        broker.runBulk(Settlement.Internal, Ops.pack(ops));
        Vm.Log[] memory logs = vm.getRecordedLogs();
        for (uint256 i; i < logs.length; ++i) {
            assertTrue(logs[i].topics[0] != IBroker.Deposited.selector, "the owner's pull logs no Deposited");
        }
        assertEq(wallet - quote.balanceOf(account), escrow - escrow / 2 + escrow, "the owner's pull still moved");
        _noResidue();
    }

    /// A cancel pulls nothing: an OwnerWallet release pays the cancel's refund alone.
    function test_aCancelMovesNothingIn() public {
        vm.prank(account);
        broker.place(OloOps.key(c), OloOps.placeW(false, T, LOT, 601, SettleFlags.AUTO));
        Op[] memory ops = new Op[](1);
        ops[0] = Op(OpKind.Cancel, MarketWord.unwrap(OloOps.key(c)), OloOps.tagW(c, OloOps.posW(601, 0)), 0, 0, "");
        uint256 wallet = base.balanceOf(account);
        vm.prank(account);
        broker.runBulk(Settlement.OwnerWallet, Ops.pack(ops));
        assertEq(base.balanceOf(account), wallet + LOT);
        assertEq(book.balanceOf(baseId, address(broker)), 0);
        _noResidue();
    }

    /// The settle flags a caller may not set: WALLET (payouts go where `Settlement` says) and CALLBACK (the clone adds
    /// it to AUTO), on every kind; and any flag at all on a cancel or a claim.
    function test_onlyAutoIsTheCallers() public {
        bytes4 rejected = IBroker.SettleFlagRejected.selector;
        vm.startPrank(account);
        vm.expectRevert(rejected);
        broker.place(OloOps.key(c), OloOps.placeW(true, T, LOT, 610, SettleFlags.WALLET));
        vm.expectRevert(rejected);
        broker.place(OloOps.key(c), OloOps.placeW(true, T, LOT, 610, SettleFlags.AUTO | SettleFlags.CALLBACK));
        vm.expectRevert(rejected);
        broker.amend(OloOps.key(c), OloOps.tagW(c, OloOps.modifyW(610, T, LOT, SettleFlags.CALLBACK)));
        vm.expectRevert(rejected);
        broker.take(OloOps.key(c), list, OloOps.tagW(c, OloOps.takeW(true, LOT, OloOps.WALLET)));
        vm.expectRevert(rejected);
        broker.take(OloOps.key(c), list, OloOps.tagW(c, OloOps.takeW(true, LOT, SettleFlags.AUTO | 0x08)));
        vm.expectRevert(rejected);
        broker.cancel(OloOps.key(c), OloOps.tagW(c, OloOps.posW(610, SettleFlags.AUTO)), Settlement.Internal);
        vm.stopPrank();
    }
}
