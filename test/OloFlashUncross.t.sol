// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Limitorder Technology Pte. Ltd.
pragma solidity 0.8.38;

import {IOloBook, IOloBookCore} from "olobook/src/interfaces/IOloBook.sol";
import {console2} from "forge-std/console2.sol";
import {OloBase, NopPolicy} from "./OloBase.sol";
import {UncrossBase} from "./UncrossBase.sol";
import {OloBook} from "olobook/src/OloBook.sol";
import {IOloBookBase} from "olobook/src/interfaces/IOloBookBase.sol";
import {IOloFlashCallback} from "olobook/src/interfaces/IOloFlashCallback.sol";
import {OloOps} from "olobook/test/OloOps.sol";
import {OloListings} from "olobook/src/interfaces/OloListings.sol";
import {MarketWord} from "olobook/src/types/Market.sol";
import {PriceGrid} from "olobook/src/libraries/PriceGrid.sol";
import {MockERC20} from "olobook/test/utils/MockERC20.sol";
import {OloFlashUncross} from "../src/uncross/OloFlashUncross.sol";
import {IOloFlashUncross} from "../src/uncross/IOloFlashUncross.sol";

/// Calls `flash` and transfers the token to the book. That transfer does not repay: the book's debit still reverts.
contract TransferIsNotRepayment is IOloFlashCallback {
    function go(IOloBook book_, MockERC20 token, uint256 amount) external {
        book_.flash(address(token), amount, "");
    }

    function oloFlashCallback(address token, uint256 amount, bytes calldata) external {
        // spend the credit, then hand the tokens to the book. The core keeps a flash's token in while the callback
        // runs (FlashLocked), so the withdrawal itself is refused; a transfer would not repay the debit.
        IOloBook(msg.sender).withdraw(token, amount);
        MockERC20(token).transfer(msg.sender, amount);
    }
}

contract OloFlashUncrossTest is UncrossBase {
    function test_uncross_flash_quote_then_base() public {
        uint256 size = LOT;
        (bytes memory ask, bytes memory bid) = _cross(T, T + 100, size);
        uint256 flashQuote = PriceGrid.quoteUp(size, T) * 2;

        uint256 profit = _run(address(quote), flashQuote, address(quote), 1, true, size, ask, false, size, bid);
        assertGt(profit, 1, "the bid pays more than the ask costs");
        assertEq(quote.balanceOf(recipient), profit);
        assertEq(base.balanceOf(recipient), 0);
        _executorEmpty();

        (ask, bid) = _cross(T, T + 100, size);
        uint256 quoteBefore = quote.balanceOf(recipient);
        profit = _run(address(base), size, address(quote), 1, false, size, bid, true, size, ask);
        assertGt(profit, 1, "selling the bid then buying the ask leaves quote");
        assertEq(quote.balanceOf(recipient) - quoteBefore, profit);
        _executorEmpty();
    }

    function test_uncross_partial_fill_does_not_repay() public {
        uint256 size = LOT;
        // sell the whole flashed base into a full bid, then buy it back from an ask a tenth that size
        bytes memory ask = _place(false, T, size / 10);
        bytes memory bid = _place(true, T + 100, size);
        IOloFlashUncross.Leg memory first = _leg(false, size, 0, bid);
        IOloFlashUncross.Leg memory second = _leg(true, 0, OloOps.QUOTE, ask);
        vm.expectRevert(IOloFlashUncross.Unpaid.selector);
        exec.uncross(_params(address(base), size, address(base), 0, first, second));
        _executorEmpty();
    }

    function test_uncross_slippage_fok_reverts_whole() public {
        (bytes memory ask, bytes memory bid) = _cross(T, T + 100, LOT);
        IOloFlashUncross.Leg memory first = _leg(true, LOT, 0, ask);
        first.params = OloOps.fokW(true, LOT * 2, 0, 0); // more than the ask, nothing may be left
        IOloFlashUncross.Leg memory second = _leg(false, LOT, 0, bid);
        vm.expectRevert(IOloBookBase.FokNotFilled.selector);
        exec.uncross(_params(address(quote), PriceGrid.quoteUp(LOT, T) * 3, address(quote), 1, first, second));
        _executorEmpty();
    }

    function test_uncross_min_profit_and_deadline_and_noop() public {
        (bytes memory ask, bytes memory bid) = _cross(T, T + 100, LOT);
        IOloFlashUncross.Leg memory first = _leg(true, LOT, 0, ask);
        IOloFlashUncross.Leg memory second = _leg(false, LOT, 0, bid);
        vm.expectRevert(IOloFlashUncross.NotProfit.selector);
        exec.uncross(
            _params(address(quote), PriceGrid.quoteUp(LOT, T) * 2, address(quote), type(uint256).max, first, second)
        );
        vm.warp(block.timestamp + 10);
        IOloFlashUncross.UncrossParams memory p =
            _params(address(quote), PriceGrid.quoteUp(LOT, T) * 2, address(quote), 1, first, second);
        p.deadline = block.timestamp - 1;
        vm.expectRevert(IOloFlashUncross.Expired.selector);
        exec.uncross(p);
        // two empty lists earn nothing
        p.deadline = block.timestamp + 1;
        p.first.list = "";
        p.second.list = "";
        p.first.params = OloOps.takeW(true, 0, OloOps.QUOTE);
        p.second.params = OloOps.takeW(false, 0, 0);
        vm.expectRevert();
        exec.uncross(p);
        _executorEmpty();
    }

    function test_callback_auth_and_transfer_is_not_repayment() public {
        vm.expectRevert(IOloFlashUncross.NotBook.selector);
        exec.oloFlashCallback(address(base), 1, "");
        vm.prank(address(book));
        vm.expectRevert(IOloFlashUncross.BadCallback.selector);
        exec.oloFlashCallback(address(base), 1, "");

        base.mint(address(this), 10);
        base.approve(address(book), 10);
        book.deposit(address(base), 10);
        TransferIsNotRepayment attacker = new TransferIsNotRepayment();
        uint256 held = base.balanceOf(address(book));
        vm.expectRevert(IOloBookBase.FlashLocked.selector);
        attacker.go(book, base, 1);
        assertEq(base.balanceOf(address(book)), held, "the transfer is reverted with the unpaid debit");
    }

    function test_standing_balance_is_not_spent_or_paid() public {
        quote.mint(address(exec), 7e6);
        (bytes memory ask, bytes memory bid) = _cross(T, T + 100, LOT);
        uint256 profit =
            _run(address(quote), PriceGrid.quoteUp(LOT, T) * 2, address(quote), 1, true, LOT, ask, false, LOT, bid);
        assertEq(quote.balanceOf(address(exec)), 7e6, "a wallet balance is not the profit");
        assertEq(quote.balanceOf(recipient), profit);
        address fees = book.feeRecipient();
        uint256 feesQuote = quote.balanceOf(fees);
        exec.sweepToFees(address(quote));
        assertEq(quote.balanceOf(fees) - feesQuote, 7e6);
        assertEq(quote.balanceOf(address(exec)), 0);
    }

    function test_bad_legs_revert_before_a_flash() public {
        (bytes memory ask, bytes memory bid) = _cross(T, T + 100, LOT);
        IOloFlashUncross.Leg memory buy = _leg(true, LOT, 0, ask);
        IOloFlashUncross.Leg memory sell = _leg(false, LOT, 0, bid);
        vm.expectRevert(IOloFlashUncross.BadLeg.selector);
        exec.uncross(_params(address(quote), 1e6, address(quote), 1, buy, buy)); // same side
        vm.expectRevert(IOloFlashUncross.BadLeg.selector);
        exec.uncross(_params(address(base), 1e6, address(quote), 1, buy, sell)); // first leg spends quote, not base
        // the tokens are checked by their registry ids: one no listing registered, or another pair's, is neither
        MockERC20 stray = new MockERC20("Stray", "STR", 6);
        MockERC20 third = new MockERC20("Third", "T3", 6);
        book.listMarketQuote(address(base), address(third), 50, 6, 1, 0);
        address[2] memory foreign = [address(stray), address(third)];
        for (uint256 i; i < 2; ++i) {
            vm.expectRevert(IOloFlashUncross.BadLeg.selector);
            exec.uncross(_params(foreign[i], 1e6, address(quote), 1, buy, sell)); // flashed
            vm.expectRevert(IOloFlashUncross.BadLeg.selector);
            exec.uncross(_params(address(quote), 1e6, foreign[i], 1, buy, sell)); // the profit token
        }
        vm.expectRevert(IOloFlashUncross.BadRecipient.selector);
        IOloFlashUncross.UncrossParams memory p = _params(address(quote), 1e6, address(quote), 1, buy, sell);
        p.recipient = address(exec);
        exec.uncross(p);
        vm.expectRevert(IOloFlashUncross.ZeroAmount.selector);
        p.recipient = recipient;
        p.amount = 0;
        exec.uncross(p);
    }

    function test_core_sides_bit3_fee_cap_and_listing_word() public {
        address maker = _maker();
        uint256[4] memory orders = [OloOps.sub(T - 10, LOT), OloOps.sub(T + 10, LOT), uint256(0), 0];
        uint256[3] memory mixed = OloOps.withSides(OloOps.batchW(OloOps.POST, false, 7, 0, 0, orders), 0x1);
        vm.prank(maker);
        book.manageBatchSubs(OloOps.key(c), OloOps.tagW(c, mixed[0]), OloOps.wordsOf(mixed));
        (uint256 word,) = book.batchOf(c, maker, 7);
        assertEq(word & 1, 0, "bit 0 is not the side");
        assertEq((word >> 246) & 0xf, 0x1, "params 136 is stored at 246");

        uint256[3] memory bit3 = OloOps.batchW(OloOps.POST, true, 8, 0, 0, [OloOps.sub(T, LOT), 0, 0, 0]);
        bit3[0] |= 1 << 3;
        vm.prank(maker);
        vm.expectRevert(IOloBookBase.BadBatch.selector);
        book.manageBatchSubs(OloOps.key(c), OloOps.tagW(c, bit3[0]), OloOps.wordsOf(bit3));

        assertEq(OloListings.marketIdOf(book, address(base), address(quote), 50, 6, 1, false), m);

        MockERC20 extra = new MockERC20("Extra", "EXT", 6);
        uint32 id = book.listMarketQuote(address(extra), address(quote), 1_000_000, 6, 1, 0);
        assertEq(OloListings.marketIdOf(book, address(extra), address(quote), 1_000_000, 6, 1, false), id);
        extra.mint(taker, 1e24);
        vm.startPrank(taker);
        extra.approve(address(book), type(uint256).max);
        book.deposit(address(extra), 1e18);
        vm.stopPrank();
        MarketWord hi = book.configOf(id);
        vm.prank(maker);
        book.place(OloOps.key(hi), OloOps.placeW(true, T, LOT, 50, 0));
        vm.prank(taker);
        vm.expectRevert(IOloBookBase.SellBelowFee.selector);
        book.take(
            OloOps.key(hi), OloOps.poolList(OloOps.poolEntry(50, T)), OloOps.tagW(hi, OloOps.quoteW(false, 1e12, 0))
        );

        MockERC20 propBase = new MockERC20("Prop", "PROP", 6);
        NopPolicy policy = new NopPolicy();
        book.setProprietaryListingAllowed(address(this), true);
        uint32 pid = book.listMarketQuoteProprietary(address(propBase), address(quote), 300, 6, 1, 0, address(policy));
        assertEq(OloListings.marketIdOf(book, address(propBase), address(quote), 300, 6, 1, true), pid);
        assertEq(book.proprietaryMarketPolicy(pid), address(policy));
        assertEq(OloListings.marketIdOf(book, address(propBase), address(quote), 300, 6, 1, false), 0);
    }

    function testFuzz_uncross_profit_or_full_revert(uint256 size, uint256 gap) public {
        size = bound(size, 1e4, LOT);
        gap = bound(gap, 30, 400);
        (bytes memory ask, bytes memory bid) = _cross(T, T + gap, size);
        uint256 bookBase = base.balanceOf(address(book));
        uint256[4] memory held = [
            base.balanceOf(recipient), quote.balanceOf(recipient), base.balanceOf(makers[0]), quote.balanceOf(makers[1])
        ];
        try exec.uncross(
            _params(
                address(quote),
                PriceGrid.quoteUp(size, T) * 3,
                address(quote),
                1,
                _leg(true, size, 0, ask),
                _leg(false, size, 0, bid)
            )
        ) returns (
            uint256 profit
        ) {
            assertGt(profit, 0);
            assertEq(quote.balanceOf(recipient), held[1] + profit);
            _executorEmpty();
        } catch {
            assertEq(base.balanceOf(address(book)), bookBase, "a revert restores the book");
            assertEq(base.balanceOf(recipient), held[0]);
            assertEq(quote.balanceOf(recipient), held[1]);
            _executorEmpty();
        }
    }

    function test_gas_against_two_takes() public {
        uint256 size = LOT;
        (bytes memory ask, bytes memory bid) = _cross(T, T + 100, size);
        uint256 flashQuote = PriceGrid.quoteUp(size, T) * 2;
        // the params are built before the window: it measures the executor's call alone, not the test's encoding
        IOloFlashUncross.UncrossParams memory p =
            _params(address(quote), flashQuote, address(quote), 1, _leg(true, size, 0, ask), _leg(false, size, 0, bid));
        uint256 g = gasleft();
        exec.uncross(p);
        uint256 uncrossGas = g - gasleft();

        (ask, bid) = _cross(T, T + 100, size);
        vm.prank(taker);
        book.deposit(address(quote), flashQuote);
        g = gasleft();
        vm.prank(taker);
        book.take(OloOps.key(c), ask, OloOps.tagW(c, OloOps.takeW(true, size, 0)));
        vm.prank(taker);
        book.take(OloOps.key(c), bid, OloOps.tagW(c, OloOps.takeW(false, size, 0)));
        uint256 directGas = g - gasleft();
        console2.log("uncross gas", uncrossGas);
        console2.log("two takes gas", directGas);
        assertGt(uncrossGas, directGas, "the flash is the two takes plus the credit and the debit");
    }

    function _run(
        address token,
        uint256 amount,
        address profitToken,
        uint256 minProfit,
        bool buyFirst,
        uint256 firstAmount,
        bytes memory firstList,
        bool buySecond,
        uint256 secondAmount,
        bytes memory secondList
    ) internal returns (uint256) {
        return exec.uncross(
            _params(
                token,
                amount,
                profitToken,
                minProfit,
                _leg(buyFirst, firstAmount, 0, firstList),
                _leg(buySecond, secondAmount, 0, secondList)
            )
        );
    }
}

contract OloFlashUncrossInvariantTest is OloBase {
    OloFlashUncross internal exec;

    function setUp() public {
        _deploy();
        exec = _newExec();
        _rest(T, T + 80, LOT);
        bytes4[] memory selectors = new bytes4[](1);
        selectors[0] = this.handler.selector;
        targetContract(address(this));
        targetSelector(FuzzSelector({addr: address(this), selectors: selectors}));
    }

    function invariant_executor_holds_nothing() public view {
        assertEq(base.balanceOf(address(exec)), 0);
        assertEq(quote.balanceOf(address(exec)), 0);
        assertEq(book.balanceOf(baseId, address(exec)), 0);
        assertEq(book.balanceOf(quoteId, address(exec)), 0);
    }

    function handler(uint96 amount, uint16 gap, bool flipped, uint256 minProfit) external {
        amount = uint96(bound(amount, 1, LOT));
        gap = uint16(bound(gap, 1, 200));
        minProfit = bound(minProfit, 0, 1e12);
        bytes memory ask = OloOps.poolList(OloOps.poolEntry(1, T));
        bytes memory bid = OloOps.poolList(OloOps.poolEntry(2, T + gap));
        IOloFlashUncross.Leg memory buy = IOloFlashUncross.Leg(MarketWord.unwrap(c), OloOps.takeW(true, amount, 0), ask);
        IOloFlashUncross.Leg memory sell =
            IOloFlashUncross.Leg(MarketWord.unwrap(c), OloOps.takeW(false, amount, 0), bid);
        try exec.uncross(
            IOloFlashUncross.UncrossParams({
                token: flipped ? address(base) : address(quote),
                amount: flipped ? amount : PriceGrid.quoteUp(amount, T) * 3,
                profitToken: address(quote),
                minProfit: minProfit,
                recipient: address(0xB0B),
                deadline: block.timestamp + 1,
                first: flipped ? sell : buy,
                second: flipped ? buy : sell
            })
        ) {}
            catch {}
    }

    function _rest(uint256 askTick, uint256 bidTick, uint256 size) internal {
        address seller = _maker();
        address buyer = _maker();
        vm.prank(seller);
        book.place(OloOps.key(c), OloOps.placeW(false, askTick, size, 1, 0));
        vm.prank(buyer);
        book.place(OloOps.key(c), OloOps.placeW(true, bidTick, size, 2, 0));
    }
}
