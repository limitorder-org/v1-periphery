// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Limitorder Technology Pte. Ltd.
pragma solidity 0.8.38;

import {BrokerFixture} from "./BrokerFixture.sol";
import {OloOps} from "olobook/test/OloOps.sol";
import {DelegateInit, IBroker, OpKind, Settlement} from "../../src/broker/IBroker.sol";
import {IOloBook, IOloBookCore} from "olobook/src/interfaces/IOloBook.sol";
import {IOloBookBase} from "olobook/src/interfaces/IOloBookBase.sol";
import {IOwned2Step} from "olobook/src/interfaces/IOwned2Step.sol";
import {SettleFlags} from "olobook/src/libraries/Flags.sol";
import {SafeTransfer} from "olobook/src/libraries/SafeTransfer.sol";
import {MarketWord} from "olobook/src/interfaces/MarketWord.sol";
import {IClone} from "../../src/interfaces/IClone.sol";
import {Broker} from "../../src/broker/Broker.sol";
import {Acts, Op, Ops} from "./BrokerTestLib.sol";

contract BrokerOwnerTest is BrokerFixture {
    function test_createHasNoDelegateAndOwnerCanPlace() public {
        assertEq(broker.owner(), account);
        assertEq(broker.activeDelegates().length, 0);
        assertEq(broker.book(), address(book));
        uint256 params = OloOps.placeW(true, T, LOT, 50, SettleFlags.AUTO);
        uint256 need = _escrow(params);
        assertEq(need, _qu(LOT, T));
        uint256 wallet = quote.balanceOf(account);
        vm.prank(account);
        (uint256 orderId, uint256 stored) = broker.place(OloOps.key(c), params);
        assertEq(stored, LOT);
        assertEq(uint32(orderId), 50);
        assertEq(wallet - quote.balanceOf(account), need);
        assertEq(book.balanceOf(quoteId, address(broker)), 0);
        _noResidue();
        (,,, bool isBid, address maker) = book.orderOf(c, 50);
        assertTrue(isBid);
        assertEq(maker, address(broker));
    }

    function test_zeroShortfallPullsNothing() public {
        vm.startPrank(account);
        broker.depositToBook(address(quote), _qu(LOT, T));
        uint256 wallet = quote.balanceOf(account);
        uint256 allowance = quote.allowance(account, address(broker));
        broker.place(OloOps.key(c), OloOps.placeW(true, T, LOT, 51, SettleFlags.AUTO));
        vm.stopPrank();
        assertEq(quote.balanceOf(account), wallet);
        assertEq(quote.allowance(account, address(broker)), allowance);
        assertEq(book.balanceOf(quoteId, address(broker)), 0);
        _noResidue();
    }

    function test_shortfallRevertsRestoreTheWallet() public {
        uint256 wallet = quote.balanceOf(account);
        vm.prank(account);
        vm.expectRevert();
        broker.place(OloOps.key(c), OloOps.placeW(true, 1, LOT, 52, SettleFlags.AUTO));
        assertEq(quote.balanceOf(account), wallet);
        _noResidue();
        assertEq(book.balanceOf(quoteId, address(broker)), 0);
    }

    function test_allowanceAndWalletAreLive() public {
        uint256 params = OloOps.placeW(true, T, LOT, 53, SettleFlags.AUTO);
        uint256 need = _escrow(params);
        vm.prank(account);
        quote.approve(address(broker), need - 1);
        vm.prank(account);
        vm.expectRevert(IBroker.AllowanceShort.selector);
        broker.place(OloOps.key(c), params);
        vm.prank(account);
        quote.approve(address(broker), type(uint256).max);
        uint256 bal = quote.balanceOf(account);
        vm.prank(account);
        quote.transfer(address(0xB0B), bal - (need - 1));
        vm.prank(account);
        vm.expectRevert(IBroker.WalletShort.selector);
        broker.place(OloOps.key(c), params);
        _noResidue();
    }

    function test_coreSettleFlagsAreRejected() public {
        uint256 wallet = quote.balanceOf(account);
        vm.prank(account);
        vm.expectRevert(IBroker.SettleFlagRejected.selector);
        broker.place(OloOps.key(c), OloOps.placeW(true, T, LOT, 54, SettleFlags.WALLET | SettleFlags.AUTO));
        // AUTO is the caller's to set; CALLBACK the clone adds to it, never the caller
        vm.prank(account);
        vm.expectRevert(IBroker.SettleFlagRejected.selector);
        broker.place(OloOps.key(c), OloOps.placeW(true, T, LOT, 54, SettleFlags.CALLBACK));
        vm.prank(account);
        vm.expectRevert(IBroker.SettleFlagRejected.selector);
        broker.cancel(OloOps.key(c), OloOps.tagW(c, OloOps.posW(54, SettleFlags.WALLET)), Settlement.Internal);
        assertEq(quote.balanceOf(account), wallet);
        (bool ok,) = address(broker).call(abi.encodeWithSelector(IOloBookCore.multicall.selector, uint8(2), bytes("")));
        assertFalse(ok);
        _noResidue();
    }

    function test_placeFlagBitsThatMeanNothingAreRefusedNotCleared() public {
        uint256 wallet = quote.balanceOf(account);
        vm.prank(account);
        vm.expectRevert(IBroker.BadFlags.selector);
        broker.place(OloOps.key(c), OloOps.placeW(true, T, LOT, 73, 0x01 | SettleFlags.AUTO));
        // bit 3 is the core's CALLBACK settle flag: refused as every settle flag is
        vm.prank(account);
        vm.expectRevert(IBroker.SettleFlagRejected.selector);
        broker.place(OloOps.key(c), OloOps.placeW(true, T, LOT, 73, 0x08 | SettleFlags.AUTO));
        assertEq(quote.balanceOf(account), wallet, "nothing pulled");
        // the probes (bits 4-7) still pass
        vm.prank(account);
        broker.place(OloOps.key(c), OloOps.placeW(true, T, LOT, 73, 0x30 | SettleFlags.AUTO));
        _noResidue();
    }

    function test_ownerBulkIsAtomic() public {
        Op[] memory ops = new Op[](2);
        ops[0] = Op(
            OpKind.Place, MarketWord.unwrap(OloOps.key(c)), OloOps.placeW(true, T, LOT, 60, SettleFlags.AUTO), 0, 0, ""
        );
        ops[1] = Op(
            OpKind.Place, MarketWord.unwrap(OloOps.key(c)), OloOps.placeW(true, 1, LOT, 61, SettleFlags.AUTO), 0, 0, ""
        );
        uint256 wallet = quote.balanceOf(account);
        vm.prank(account);
        vm.expectRevert();
        broker.runBulk(Settlement.Internal, Ops.pack(ops));
        assertEq(quote.balanceOf(account), wallet);
        (,,,, address maker) = book.orderOf(c, 60);
        assertEq(maker, address(0));
        _noResidue();
    }

    function test_ownerWithdrawsFreeBalanceOnlyToSelf() public {
        vm.prank(account);
        broker.depositToBook(address(quote), 1_000);
        vm.prank(account);
        broker.place(OloOps.key(c), OloOps.placeW(true, T, LOT, 70, SettleFlags.AUTO));
        uint256 free = book.balanceOf(quoteId, address(broker));
        uint256 wallet = quote.balanceOf(account);
        vm.prank(account);
        broker.withdraw(address(quote), free);
        assertEq(book.balanceOf(quoteId, address(broker)), 0);
        assertEq(quote.balanceOf(account), wallet + free);
        _noResidue();
    }

    function test_delegateCannotAdmin() public {
        address bob = address(0xB0B);
        vm.prank(account);
        broker.addDelegate(bob, true, Acts.ALL, uint64(block.timestamp + 24 hours));
        vm.prank(bob);
        vm.expectRevert(IOwned2Step.NotOwner.selector);
        broker.withdraw(address(quote), 1);
        vm.prank(bob);
        vm.expectRevert(IOwned2Step.NotOwner.selector);
        broker.setPaused(true);
        vm.prank(bob);
        vm.expectRevert(IOwned2Step.NotOwner.selector);
        broker.rescueToken(address(quote), 1);
    }

    /// The owner is fixed in the clone's code: its 45 EIP-1167 bytes, the implementation in them, then the owner's 20
    /// bytes. No transfer: the clone has no function for one.
    function test_ownerIsFixedInTheClonesCode() public {
        assertEq(broker.owner(), account);
        assertEq(
            address(broker).code,
            abi.encodePacked(
                hex"363d3d373d3d3d363d73", factory.implementation(), hex"5af43d82803e903d91602b57fd5bf3", account
            ),
            "EIP-1167, then the owner"
        );
        vm.prank(account);
        (bool ok,) = address(broker).call(abi.encodeWithSignature("transferOwnership(address)", address(0xB0B)));
        assertFalse(ok, "no transfer function");
        assertEq(broker.owner(), account);
    }

    /// The implementation is no account: its owner is address(1), and the bytes of its code where a clone keeps its
    /// owner are no caller's, so no caller passes `onlyOwner` or trades on it.
    function test_theImplementationIsNoAccount() public {
        Broker impl = Broker(factory.implementation());
        assertEq(impl.owner(), address(1));
        vm.prank(account);
        vm.expectRevert(IOwned2Step.NotOwner.selector);
        impl.withdraw(address(quote), 1);
        vm.prank(account);
        vm.expectRevert(IBroker.NotAuthorized.selector);
        impl.place(OloOps.key(c), OloOps.placeW(true, T, LOT, 71, 0));
    }

    /// A clone initializes once, while its factory makes it: the factory again (AlreadyInitialized) or anyone else
    /// (NotFactory) is refused.
    function test_initializeOnlyWhileTheFactoryMakesTheClone() public {
        vm.prank(address(factory));
        vm.expectRevert(IClone.AlreadyInitialized.selector);
        broker.initialize(account, new DelegateInit[](0));
        vm.prank(account);
        vm.expectRevert(IClone.NotFactory.selector);
        broker.initialize(account, new DelegateInit[](0));
    }

    function test_rescueIsOwnerOnlyAndNotTheBookBalance() public {
        quote.mint(address(broker), 25);
        vm.prank(account);
        broker.depositToBook(address(base), 40);
        uint256 bookBase = book.balanceOf(baseId, address(broker));
        vm.prank(account);
        broker.rescueToken(address(quote), 25);
        assertEq(quote.balanceOf(account), 1e30 + 25);
        assertEq(quote.balanceOf(address(broker)), 0);
        assertEq(book.balanceOf(baseId, address(broker)), bookBase);
    }

    /// The clone takes no native currency: the book never sends it any, so a plain transfer reverts.
    function test_aPlainNativeTransferReverts() public {
        vm.deal(account, 1 ether);
        vm.prank(account);
        (bool ok,) = address(broker).call{value: 1}("");
        assertFalse(ok);
        assertEq(address(broker).balance, 0);
    }

    function test_rescueNamesAZeroAmountAndAZeroToken() public {
        vm.startPrank(account);
        vm.expectRevert(IBroker.ZeroAmount.selector);
        broker.rescueToken(address(quote), 0);
        vm.expectRevert(IClone.BadAddress.selector);
        broker.rescueToken(address(0), 1);
        vm.stopPrank();
    }

    function test_takeRunsOnTheCallersExactPull() public {
        address maker = _plain(T, false, 5 * LOT);
        bytes memory list = OloOps.poolList(OloOps.poolEntry(posOf[maker], T));
        uint256 params = OloOps.tagW(c, OloOps.takeW(true, LOT, SettleFlags.AUTO));
        uint256 pull = _walletPull(abi.encodeCall(broker.take, (OloOps.key(c), list, params)));
        assertEq(uint128(pull), 0);
        uint256 payQuote = pull >> 128;
        uint256 wallet = quote.balanceOf(account);
        vm.prank(account);
        (uint256 baseOut, uint256 quoteIn) = broker.take(OloOps.key(c), list, params);
        assertEq(baseOut, LOT);
        assertEq(quoteIn, payQuote);
        assertEq(wallet - quote.balanceOf(account), payQuote);
        assertEq(book.balanceOf(quoteId, address(broker)), 0);
        assertEq(book.balanceOf(baseId, address(broker)), LOT);
        _noResidue();
    }

    /// The owner's transfer, straight into the book by its callback, delivers less than the book asked: the book's
    /// exact-amount check refuses it (FeeOnTransfer), nothing moved.
    function test_feeOnTransferIsRejected() public {
        FeeOnTransferToken fee = new FeeOnTransferToken();
        fee.mint(account, 1e24);
        vm.prank(account);
        fee.approve(address(broker), type(uint256).max);
        uint32 id = book.listMarketQuote(address(fee), address(quote), 50, 6, 1, 0);
        MarketWord mc = book.configOf(id);
        vm.prank(account);
        vm.expectRevert(IOloBookBase.FeeOnTransfer.selector);
        broker.place(OloOps.key(mc), OloOps.placeW(false, T, LOT, 80, SettleFlags.AUTO));
        assertEq(fee.balanceOf(address(broker)), 0);
        assertEq(fee.balanceOf(account), 1e24);
    }

    function test_modifyPullsOnlyTheIncrease() public {
        vm.prank(account);
        broker.place(OloOps.key(c), OloOps.placeW(true, T, LOT, 130, SettleFlags.AUTO));
        uint256 wallet = quote.balanceOf(account);
        uint256 params = OloOps.tagW(c, OloOps.modifyW(130, T, 2 * LOT, SettleFlags.AUTO));
        uint256 pull = _walletPull(abi.encodeCall(broker.amend, (OloOps.key(c), params)));
        assertEq(uint128(pull), 0);
        uint256 quoteNeed = pull >> 128;
        assertEq(quoteNeed, _qu(2 * LOT, T) - _qu(LOT, T));
        vm.prank(account);
        broker.amend(OloOps.key(c), params);
        assertEq(book.balanceOf(quoteId, address(broker)), 0);
        assertEq(wallet - quote.balanceOf(account), quoteNeed);
        assertGt(quoteNeed, 0);
        _noResidue();
    }

    function test_batchPostUsesBookBalanceFirst() public {
        vm.prank(account);
        broker.depositToBook(address(base), 2 * LOT);
        uint256 wallet = base.balanceOf(account);
        uint256[4] memory orders;
        orders[0] = OloOps.sub(T, LOT);
        orders[1] = OloOps.sub(T + 1, LOT);
        uint256[3] memory w = OloOps.batchW(OloOps.POST, false, 1, SettleFlags.AUTO, 0, orders);
        vm.prank(account);
        broker.manageBatch(OloOps.key(c), OloOps.tagW(c, w[0]), [w[1], w[2]], Settlement.Internal);
        assertEq(base.balanceOf(account), wallet);
        assertEq(book.balanceOf(baseId, address(broker)), 0);
        _noResidue();
    }
}

contract FeeOnTransferToken {
    mapping(address => uint256) public balanceOf;
    mapping(address => mapping(address => uint256)) public allowance;
    uint8 public constant decimals = 6;

    function mint(address to, uint256 amount) external {
        balanceOf[to] += amount;
    }

    function approve(address spender, uint256 amount) external returns (bool) {
        allowance[msg.sender][spender] = amount;
        return true;
    }

    function transfer(address to, uint256 amount) external returns (bool) {
        balanceOf[msg.sender] -= amount;
        balanceOf[to] += amount;
        return true;
    }

    function transferFrom(address from, address to, uint256 amount) external returns (bool) {
        uint256 al = allowance[from][msg.sender];
        if (al != type(uint256).max) allowance[from][msg.sender] = al - amount;
        balanceOf[from] -= amount;
        balanceOf[to] += amount - amount / 100;
        return true;
    }
}
