// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Limitorder Technology Pte. Ltd.
pragma solidity 0.8.38;

import {Vm} from "forge-std/Vm.sol";
import {OloBase} from "./OloBase.sol";
import {UncrossBase} from "./UncrossBase.sol";
import {OloBook} from "olobook/src/OloBook.sol";
import {IOloBook} from "olobook/src/interfaces/IOloBook.sol";
import {IOloBookExt} from "olobook/src/interfaces/IOloBookExt.sol";
import {IOloBookBase} from "olobook/src/interfaces/IOloBookBase.sol";
import {IOloFlashCallback} from "olobook/src/interfaces/IOloFlashCallback.sol";
import {OloOps} from "olobook/test/OloOps.sol";
import {C_PROPRIETARY_FLAG, C_KEY_MASK, MarketLib, MarketWord, TAG_CARRIED} from "olobook/src/types/Market.sol";
import {PriceGrid} from "olobook/src/libraries/PriceGrid.sol";
import {MockERC20} from "olobook/test/utils/MockERC20.sol";
import {ReentrantToken} from "olobook/test/utils/HostileTokens.sol";
import {OloFlashUncross} from "../src/uncross/OloFlashUncross.sol";
import {IOloFlashUncross} from "../src/uncross/IOloFlashUncross.sol";
import {Artifacts} from "../script/olo/Artifacts.sol";

using MarketLib for MarketWord;

/// Another borrower, inside its own flash, tries the adapter's callback and then runs a real uncross.
contract ForeignFlash is IOloFlashCallback {
    IOloBook internal immutable book_;
    OloFlashUncross internal immutable exec;
    IOloFlashUncross.UncrossParams internal p;
    bytes public forged;
    bytes public nested;

    constructor(IOloBook bookIn, OloFlashUncross execIn, IOloFlashUncross.UncrossParams memory params) {
        book_ = bookIn;
        exec = execIn;
        p = params;
    }

    function go(address token) external {
        book_.flash(token, 1, hex"01");
    }

    function oloFlashCallback(address, uint256, bytes calldata) external {
        (bool ok, bytes memory ret) =
            address(exec).call(abi.encodeCall(exec.oloFlashCallback, (address(0), 0, hex"dead")));
        require(!ok, "a foreign flash is not the book");
        forged = ret;
        // the core opens one flash at a time (FlashLocked): an uncross inside another flash's callback is refused
        (ok, ret) = address(exec).call(abi.encodeCall(exec.uncross, (p)));
        require(!ok, "no flash inside a flash");
        nested = ret;
    }
}

/// Edge cases: both tokens paid, a partial fill that still repays, a wrong side, mixed batch slots, a 100% fee,
/// reserved bits, a balance already held left untouched, an older version, a nested foreign flash, re-entry from a
/// token transfer, and the sweep (no owner).
contract OloFlashUncrossEdgeCasesTest is UncrossBase {
    receive() external payable {}

    function test_selectors_match_the_pinned_abi() public pure {
        assertEq(IOloFlashUncross.uncross.selector, bytes4(hex"03ca9cb2"));
        assertEq(IOloFlashCallback.oloFlashCallback.selector, bytes4(hex"45ece9da"));
        assertEq(IOloFlashUncross.book.selector, bytes4(hex"05a8da72"));
        assertEq(IOloFlashUncross.sweepToFees.selector, bytes4(hex"d66951fd"));
        assertEq(IOloBookExt.flash.selector, bytes4(hex"f740f328"));
        assertEq(TAG_CARRIED, 206);
        assertEq(MarketLib.MAX_FEE_PPM, 1_000_000);
        assertEq(C_KEY_MASK, 0xffffffff0000000000003fffffffffffffffffffffffffffffffffffffffffff);
    }

    function test_book_runtime_is_the_core_hirun_build() public view {
        (string memory bookArt, string memory extArt) = Artifacts.requireBook(Artifacts.CORE_OUT);
        // The book's runtime carries its immutable extension address, so it is not byte-identical to the artifact.
        // The length is, and the extension address is in the code. The sources still match the artifact's metadata.
        bytes memory bookCode = vm.parseJsonBytes(vm.readFile(bookArt), ".deployedBytecode.object");
        bytes memory bookInit = vm.parseJsonBytes(vm.readFile(bookArt), ".bytecode.object");
        bytes memory extCode = vm.parseJsonBytes(vm.readFile(extArt), ".deployedBytecode.object");
        bytes memory extInit = vm.parseJsonBytes(vm.readFile(extArt), ".bytecode.object");
        // Init code is the creation bytecode. Runtime is what the address holds. They are not the same blob.
        assertGt(bookInit.length, bookCode.length);
        assertGt(extInit.length, extCode.length);
        // The book's runtime carries its immutable extension address, so its bytes are not the artifact's template.
        // The length is. The extension has no immutable, so its runtime is the artifact's.
        assertEq(address(book).code.length, bookCode.length);
        assertEq(book.ext().code, extCode);
        assertTrue(_has(address(book).code, abi.encodePacked(book.ext())));
    }

    function _has(bytes memory hay, bytes memory needle) internal pure returns (bool) {
        if (needle.length == 0 || hay.length < needle.length) return false;
        for (uint256 i; i <= hay.length - needle.length; ++i) {
            bool match_ = true;
            for (uint256 j; j < needle.length; ++j) {
                if (hay[i + j] != needle[j]) {
                    match_ = false;
                    break;
                }
            }
            if (match_) return true;
        }
        return false;
    }

    function test_both_tokens_are_paid_and_min_profit_is_exact() public {
        _boundProfit(address(quote));
        _boundProfit(address(base));
    }

    /// One crossed book. `profitToken` gains, the other token gains too, and one more than that gain reverts.
    function _boundProfit(address profitToken) internal {
        bytes memory ask = _place(false, T, 2 * LOT);
        bytes memory bid = _place(true, RICH, LOT);
        IOloFlashUncross.Leg memory buy = _leg(true, 2 * LOT, 0, ask);
        IOloFlashUncross.Leg memory sell = _leg(false, LOT, 0, bid);
        uint256 flashQuote = PriceGrid.quoteUp(2 * LOT, T) * 2;
        uint256 snap = vm.snapshotState();
        uint256 profit = exec.uncross(_params(address(quote), flashQuote, profitToken, 0, buy, sell));
        assertGt(profit, 0);
        assertGt(base.balanceOf(recipient), 0);
        assertGt(quote.balanceOf(recipient), 0);
        if (profitToken == address(quote)) assertEq(quote.balanceOf(recipient), profit);
        else assertEq(base.balanceOf(recipient), profit);
        _executorEmpty();
        vm.revertToState(snap);
        vm.expectRevert(IOloFlashUncross.NotProfit.selector);
        exec.uncross(_params(address(quote), flashQuote, profitToken, profit + 1, buy, sell));
        vm.revertToState(snap);
        assertEq(exec.uncross(_params(address(quote), flashQuote, profitToken, profit, buy, sell)), profit);
        vm.revertToState(snap);
    }

    function test_partial_fill_within_max_left_repays() public {
        uint256 half = LOT / 2;
        bytes memory ask = _place(false, T, half);
        bytes memory bid = _place(true, T + 500, half);
        IOloFlashUncross.Leg memory buy = _leg(true, LOT, 0, ask);
        buy.params = OloOps.fokW(true, LOT, 0, half);
        IOloFlashUncross.Leg memory sell = _leg(false, half, 0, bid);
        uint256 flashQuote = PriceGrid.quoteUp(LOT, T) * 2;
        uint256 profit = exec.uncross(_params(address(quote), flashQuote, address(quote), 1, buy, sell));
        assertGt(profit, 0);
        assertEq(quote.balanceOf(recipient), profit);
        assertEq(base.balanceOf(recipient), 0, "the half that filled was sold");
        _executorEmpty();
    }

    function test_wrong_side_and_same_price_do_not_pay() public {
        bytes memory ask = _place(false, T, LOT);
        bytes memory bid = _place(true, T + 100, LOT);
        // the buy names the bid and fills nothing, so the sell names more base than this operation holds
        vm.expectRevert(IOloFlashUncross.Overspent.selector);
        exec.uncross(
            _params(
                address(quote),
                PriceGrid.quoteUp(LOT, T) * 2,
                address(quote),
                0,
                _leg(true, LOT, 0, bid),
                _leg(false, LOT, 0, ask)
            )
        );

        ask = _place(false, T, LOT);
        bid = _place(true, T, LOT);
        vm.expectRevert(IOloFlashUncross.Unpaid.selector);
        exec.uncross(
            _params(
                address(quote),
                PriceGrid.quoteUp(LOT, T) * 2,
                address(quote),
                0,
                _leg(true, LOT, 0, ask),
                _leg(false, LOT, 0, bid)
            )
        );
        _executorEmpty();
    }

    function test_mixed_batch_slots_uncross() public {
        address maker = _maker();
        uint256[4] memory orders = [OloOps.sub(T, LOT), OloOps.sub(RICH, LOT), uint256(0), 0];
        // order 0 ask, order 1 bid
        uint256[3] memory mixed = OloOps.withSides(OloOps.batchW(OloOps.POST, false, 11, 0, 0, orders), 0x2);
        vm.prank(maker);
        book.manageBatchSubs(OloOps.key(c), OloOps.tagW(c, mixed[0]), OloOps.wordsOf(mixed));
        bytes memory ask = OloOps.batchList(OloOps.slotGroup(maker, 11, 0x1, [T, uint256(0), 0, 0]));
        bytes memory bid = OloOps.batchList(OloOps.slotGroup(maker, 11, 0x2, [uint256(0), RICH, 0, 0]));
        uint256 profit = exec.uncross(
            _params(
                address(quote),
                PriceGrid.quoteUp(LOT, T) * 2,
                address(quote),
                1,
                _leg(true, LOT, 0, ask),
                _leg(false, LOT, 0, bid)
            )
        );
        assertGt(profit, 0, "the bid is a decade above the ask");
        assertEq(base.balanceOf(recipient), 0);
        _executorEmpty();
    }

    function test_fee_of_one_million_ppm_reverts_the_sell() public {
        MockERC20 hi = new MockERC20("Hi", "HI", 6);
        uint32 id = book.listMarketQuote(address(hi), address(quote), 1_000_000, 6, 1, 0);
        MarketWord hc = book.configOf(id);
        address seller = _maker();
        address buyer = _maker();
        hi.mint(seller, 1e24);
        vm.startPrank(seller);
        hi.approve(address(book), type(uint256).max);
        book.deposit(address(hi), 1e18);
        book.place(OloOps.key(hc), OloOps.placeW(false, T, LOT, 1, 0));
        vm.stopPrank();
        vm.prank(buyer);
        book.place(OloOps.key(hc), OloOps.placeW(true, RICH, LOT, 2, 0));
        IOloFlashUncross.Leg memory buy = IOloFlashUncross.Leg(
            MarketWord.unwrap(hc), OloOps.takeW(true, LOT, 0), OloOps.poolList(OloOps.poolEntry(1, T))
        );
        IOloFlashUncross.Leg memory sell = IOloFlashUncross.Leg(
            MarketWord.unwrap(hc), OloOps.takeW(false, LOT, 0), OloOps.poolList(OloOps.poolEntry(2, RICH))
        );
        vm.expectRevert(IOloBookBase.SellBelowFee.selector);
        exec.uncross(_params(address(quote), PriceGrid.quoteUp(LOT, T) * 4, address(quote), 0, buy, sell));
        _executorEmpty();
    }

    function test_reserved_bits_tag_bits_and_stray_modes_revert() public {
        (bytes memory ask, bytes memory bid) = _cross(T, RICH, LOT);
        IOloFlashUncross.Leg memory buy = _leg(true, LOT, 0, ask);
        IOloFlashUncross.Leg memory sell = _leg(false, LOT, 0, bid);
        buy.params |= uint256(1) << 198;
        vm.expectRevert(IOloFlashUncross.BadLeg.selector);
        exec.uncross(_params(address(quote), 1, address(quote), 0, buy, sell));
        buy.params = OloOps.takeW(true, LOT, 0) | (uint256(1) << TAG_CARRIED);
        vm.expectRevert(IOloFlashUncross.BadLeg.selector);
        exec.uncross(_params(address(quote), 1, address(quote), 0, buy, sell));
        buy.params = OloOps.takeW(true, LOT, 0x01); // WALLET
        vm.expectRevert(IOloFlashUncross.BadLeg.selector);
        exec.uncross(_params(address(quote), 1, address(quote), 0, buy, sell));
        buy.params = OloOps.takeW(true, LOT, 0x10); // a takeThenRest probe bit
        vm.expectRevert(IOloFlashUncross.BadLeg.selector);
        exec.uncross(_params(address(quote), 1, address(quote), 0, buy, sell));
        _executorEmpty();
    }

    function testFuzz_bits_above_max_left_revert(uint8 bit) public {
        bit = uint8(bound(bit, 198, 255));
        IOloFlashUncross.Leg memory buy = _leg(true, 1, 0, "");
        IOloFlashUncross.Leg memory sell = _leg(false, 1, 0, "");
        buy.params |= uint256(1) << bit;
        vm.expectRevert(IOloFlashUncross.BadLeg.selector);
        exec.uncross(_params(address(quote), 1, address(quote), 0, buy, sell));
    }

    /// The book's accounts hold up to 2^255 - 1: a flash past that is the book's AmountOverflow, before any credit.
    function test_amount_past_the_account_bound_reverts_before_a_credit() public {
        (bytes memory ask, bytes memory bid) = _cross(T, RICH, LOT);
        uint256 held = quote.balanceOf(address(book));
        vm.expectRevert(IOloBookBase.AmountOverflow.selector);
        exec.uncross(
            _params(address(quote), (1 << 255), address(quote), 0, _leg(true, LOT, 0, ask), _leg(false, LOT, 0, bid))
        );
        assertEq(quote.balanceOf(address(book)), held);
        _executorEmpty();
    }

    /// A flash of 2^128 is a credit the book's accounts hold: the uncross runs, its nets small, and pays them whole.
    function test_a_flash_of_2_128_runs() public {
        (bytes memory ask, bytes memory bid) = _cross(T, RICH, LOT);
        uint256 profit = exec.uncross(
            _params(address(quote), (1 << 128), address(quote), 1, _leg(true, LOT, 0, ask), _leg(false, LOT, 0, bid))
        );
        assertGt(profit, 0);
        assertEq(quote.balanceOf(recipient), profit);
        _executorEmpty();
    }

    /// A base amount below 2^112 (an order's), worth 1e38 quote wei at DEC43 and 1e39 at DEC44.
    uint256 internal constant BIG = 1e33;
    uint256 internal constant DEC43 = 38_700_000; // P = 1e5 quote wei per base wei
    uint256 internal constant DEC44 = 39_600_000; // P = 1e6

    /// A fresh maker's order of `size` at `tick`, its escrow pulled from its wallet (WALLET), so that it may pass what
    /// the fixture's makers deposit. Returns its one-entry list.
    function _bigOrder(bool isBid, uint256 tick, uint256 size) internal returns (bytes memory) {
        address maker = _maker();
        base.mint(maker, size);
        quote.mint(maker, 1e40);
        uint32 pos = _pos();
        vm.prank(maker);
        book.place(OloOps.key(c), OloOps.placeW(isBid, tick, size, pos, 0x02));
        return OloOps.poolList(OloOps.poolEntry(pos, tick));
    }

    /// `amount` of `token` in the executor's book account.
    function _park(MockERC20 token, uint256 amount) internal {
        token.mint(address(exec), amount);
        vm.startPrank(address(exec));
        token.approve(address(book), amount);
        book.deposit(address(token), amount);
        vm.stopPrank();
    }

    /// A net of the flashed token of 2^128 or more: 1e33 base bought at 1e5 and sold at 1e6 leave 8.99945e38 quote
    /// (2^128 is 3.4e38). The executor keeps the two nets in one word, 128 bits each, so the uncross refuses it
    /// (AmountOverflow: the book's accounts hold this much, so the revert is the executor's). Unchecked, the bits past
    /// 128 would be read as the other token's net, 2 base wei, which the test parks here.
    function test_a_flashed_net_of_2_128_reverts() public {
        bytes memory ask = _bigOrder(false, DEC43, BIG);
        bytes memory bid = _bigOrder(true, DEC44, BIG);
        _park(base, 2);
        vm.expectRevert(IOloFlashUncross.AmountOverflow.selector);
        exec.uncross(
            _params(address(quote), 2e38, address(quote), 1, _leg(true, BIG, 0, ask), _leg(false, BIG, 0, bid))
        );
    }

    /// The other token's net of 2^128 or more: 1e33 base flashed, sold at 1e6 and bought back at 1e5, leave the
    /// flashed token nothing and 8.99945e38 quote.
    function test_the_other_net_of_2_128_reverts() public {
        bytes memory ask = _bigOrder(false, DEC43, BIG);
        bytes memory bid = _bigOrder(true, DEC44, BIG);
        vm.expectRevert(IOloFlashUncross.AmountOverflow.selector);
        exec.uncross(_params(address(base), BIG, address(quote), 1, _leg(false, BIG, 0, bid), _leg(true, BIG, 0, ask)));
    }

    /// A net just below 2^128 is paid whole: 3.3e32 base bought at 1e5 and sold at 1e6 leave about 2.97e38 quote.
    function test_a_net_below_2_128_is_paid_whole() public {
        uint256 size = 33e31;
        bytes memory ask = _bigOrder(false, DEC43, size);
        bytes memory bid = _bigOrder(true, DEC44, size);
        uint256 profit = exec.uncross(
            _params(address(quote), 1e38, address(quote), 1, _leg(true, size, 0, ask), _leg(false, size, 0, bid))
        );
        assertGt(profit, 1 << 127);
        assertLt(profit, 1 << 128);
        assertEq(quote.balanceOf(recipient), profit);
        _executorEmpty();
    }

    function test_auto_amount_does_not_spend_a_balance_already_held() public {
        uint256 parked = 9e6;
        quote.mint(address(exec), parked);
        vm.startPrank(address(exec));
        quote.approve(address(book), parked);
        book.deposit(address(quote), parked);
        vm.stopPrank();
        (bytes memory ask, bytes memory bid) = _cross(T, RICH, LOT);
        IOloFlashUncross.Leg memory buy = _leg(true, 0, OloOps.QUOTE, ask);
        IOloFlashUncross.Leg memory sell = _leg(false, 0, 0, bid);
        uint256 profit =
            exec.uncross(_params(address(quote), PriceGrid.quoteUp(LOT, T) * 2, address(quote), 1, buy, sell));
        assertGt(profit, 0);
        assertEq(book.balanceOf(quoteId, address(exec)), parked, "the parked account is not the flash");
        assertEq(quote.balanceOf(recipient), profit);
        _walletEmpty();
    }

    function test_overspend_reverts_and_leaves_the_parked_account() public {
        uint256 parked = 5e6;
        quote.mint(address(exec), parked);
        vm.startPrank(address(exec));
        quote.approve(address(book), parked);
        book.deposit(address(quote), parked);
        vm.stopPrank();
        (bytes memory ask, bytes memory bid) = _cross(T, RICH, LOT);
        vm.expectRevert(IOloFlashUncross.Overspent.selector);
        exec.uncross(
            _params(address(quote), 1000, address(quote), 0, _leg(true, LOT, 0, ask), _leg(false, LOT, 0, bid))
        );
        assertEq(book.balanceOf(quoteId, address(exec)), parked);
        assertEq(base.balanceOf(address(exec)), 0);
        assertEq(quote.balanceOf(address(exec)), 0);
    }

    function test_older_version_fills_and_a_foreign_key_does_not() public {
        (bytes memory ask, bytes memory bid) = _cross(T, RICH, LOT);
        MarketWord v1 = c;
        _setMarketFee(100);
        assertEq(c.version(), 2);
        uint256 profit = exec.uncross(
            _params(
                address(quote),
                PriceGrid.quoteUp(LOT, T) * 2,
                address(quote),
                1,
                _legOn(v1, true, LOT, 0, ask),
                _legOn(v1, false, LOT, 0, bid)
            )
        );
        assertGt(profit, 0);
        _executorEmpty();

        (ask, bid) = _cross(T, RICH, LOT);
        IOloFlashUncross.Leg memory buy = _leg(true, LOT, 0, ask);
        buy.c = MarketWord.unwrap(c) ^ C_PROPRIETARY_FLAG;
        IOloFlashUncross.Leg memory sell = _leg(false, LOT, 0, bid);
        sell.c = buy.c;
        // a key the market was not listed with reaches none of its orders: the book refuses its proprietary bit
        vm.expectRevert(IOloBookBase.NotAdmitted.selector);
        exec.uncross(_params(address(quote), PriceGrid.quoteUp(LOT, T) * 2, address(quote), 0, buy, sell));
        _executorEmpty();
        // the market's own key still fills them
        profit = exec.uncross(
            _params(
                address(quote),
                PriceGrid.quoteUp(LOT, T) * 2,
                address(quote),
                1,
                _leg(true, LOT, 0, ask),
                _leg(false, LOT, 0, bid)
            )
        );
        assertGt(profit, 0);
        _executorEmpty();
    }

    function test_deadline_at_the_current_timestamp_is_accepted() public {
        (bytes memory ask, bytes memory bid) = _cross(T, RICH, LOT);
        IOloFlashUncross.UncrossParams memory p = _params(
            address(quote),
            PriceGrid.quoteUp(LOT, T) * 2,
            address(quote),
            1,
            _leg(true, LOT, 0, ask),
            _leg(false, LOT, 0, bid)
        );
        p.deadline = block.timestamp;
        assertGt(exec.uncross(p), 0);
        _executorEmpty();
    }

    function test_a_second_market_or_a_profit_token_outside_it_is_a_bad_leg() public {
        MockERC20 other = new MockERC20("Other", "OTH", 6);
        uint32 id = book.listMarketQuote(address(other), address(quote), 50, 6, 1, 0);
        (bytes memory ask, bytes memory bid) = _cross(T, RICH, LOT);
        IOloFlashUncross.Leg memory buy = _leg(true, LOT, 0, ask);
        IOloFlashUncross.Leg memory sell = _leg(false, LOT, 0, bid);
        sell.c = MarketWord.unwrap(book.configOf(id));
        vm.expectRevert(IOloFlashUncross.BadLeg.selector);
        exec.uncross(_params(address(quote), 1, address(quote), 0, buy, sell));
        sell.c = buy.c;
        vm.expectRevert(IOloFlashUncross.BadLeg.selector);
        exec.uncross(_params(address(quote), 1, address(other), 0, buy, sell));
    }

    function test_foreign_flash_cannot_forge_the_callback_or_nest_an_uncross() public {
        (bytes memory ask, bytes memory bid) = _cross(T, RICH, LOT);
        IOloFlashUncross.UncrossParams memory p = _params(
            address(quote),
            PriceGrid.quoteUp(LOT, T) * 2,
            address(quote),
            1,
            _leg(true, LOT, 0, ask),
            _leg(false, LOT, 0, bid)
        );
        ForeignFlash foreign = new ForeignFlash(book, exec, p);
        vm.recordLogs();
        foreign.go(address(quote));
        assertEq(foreign.forged(), abi.encodeWithSelector(IOloFlashUncross.NotBook.selector));
        assertEq(foreign.nested(), abi.encodeWithSelector(IOloBookBase.FlashLocked.selector));
        assertEq(book.balanceOf(quoteId, address(foreign)), 0, "the outer flash of 1 was debited");

        uint256 flashes;
        Vm.Log[] memory logs = vm.getRecordedLogs();
        bytes32 flashTopic = keccak256("Flash(address,address,uint256)");
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].topics[0] == flashTopic) flashes++;
        }
        assertEq(flashes, 1, "the borrower's flash alone");

        // outside another flash the same uncross runs
        uint256 profit = exec.uncross(p);
        assertGt(profit, 0);
        assertEq(quote.balanceOf(recipient), profit);
        _executorEmpty();
    }

    function test_withdraw_reentry_cannot_uncross_sweep_or_fake_the_callback() public {
        ReentrantToken rt = new ReentrantToken();
        uint32 id = book.listMarketQuote(address(rt), address(quote), 50, 6, 1, 0);
        MarketWord hc = book.configOf(id);
        _restHostile(rt, hc, false, T, 2 * LOT, 3);
        _restHostile(rt, hc, true, RICH, LOT, 4);
        rt.mint(address(exec), 7);
        IOloFlashUncross.UncrossParams memory p = _hostile(rt, hc, 3, 4);

        rt.arm(address(exec), abi.encodeCall(exec.uncross, (p)));
        uint256 profit = exec.uncross(p);
        assertGt(profit, 0);
        assertEq(rt.attempts(), 1);
        // the hook runs in the withdrawal to the recipient, inside `uncross`'s lock
        assertEq(rt.lastRevert(), abi.encodeWithSelector(IOloFlashUncross.Locked.selector));
        assertEq(rt.balanceOf(address(exec)), 7, "the re-entered uncross did not spend the wallet");
        _executorAccountEmpty(address(rt));

        _restHostile(rt, hc, false, T, 2 * LOT, 5);
        _restHostile(rt, hc, true, RICH, LOT, 6);
        p = _hostile(rt, hc, 5, 6);
        rt.arm(address(exec), abi.encodeCall(exec.sweepToFees, (address(rt))));
        exec.uncross(p);
        assertEq(rt.attempts(), 2);
        assertEq(rt.lastRevert(), abi.encodeWithSelector(IOloFlashUncross.Locked.selector), "no sweep mid-uncross");
        assertEq(rt.balanceOf(address(exec)), 7);

        _restHostile(rt, hc, false, T, 2 * LOT, 7);
        _restHostile(rt, hc, true, RICH, LOT, 8);
        p = _hostile(rt, hc, 7, 8);
        rt.arm(address(exec), abi.encodeCall(exec.oloFlashCallback, (address(rt), 1, "")));
        exec.uncross(p);
        assertEq(rt.attempts(), 3);
        assertEq(rt.lastRevert(), abi.encodeWithSelector(IOloFlashUncross.NotBook.selector));
        assertEq(rt.balanceOf(address(exec)), 7);
    }

    /// No owner: the constructor's book check, and a sweep anyone may call, always to the book's fee recipient.
    function test_permissions_constructor_sweep_and_no_owner() public {
        vm.expectRevert(IOloFlashUncross.BadAddress.selector);
        new OloFlashUncross(address(0xDEAD));

        quote.mint(address(exec), 4);
        address fees = address(0xFEE5);
        book.setFeeRecipient(fees);
        vm.prank(recipient);
        (uint256 account, uint256 wallet) = exec.sweepToFees(address(quote));
        assertEq(account, 0);
        assertEq(wallet, 4);
        assertEq(quote.balanceOf(fees), 4);

        vm.deal(address(exec), 1 ether);
        vm.prank(recipient);
        (, wallet) = exec.sweepToFees(address(0));
        assertEq(wallet, 1 ether);
        assertEq(fees.balance, 1 ether);

        (bool ok,) = address(exec).call(abi.encodeWithSignature("owner()"));
        assertFalse(ok, "no owner()");
        (ok,) = address(exec).call(abi.encodeWithSignature("transferOwnership(address)", recipient));
        assertFalse(ok, "no transferOwnership");
    }

    function _restHostile(ReentrantToken rt, MarketWord hc, bool isBid, uint256 tick, uint256 size, uint32 pos)
        internal
    {
        address maker = _maker();
        rt.mint(maker, 1e24);
        vm.startPrank(maker);
        rt.approve(address(book), type(uint256).max);
        book.deposit(address(rt), 1e18);
        book.place(OloOps.key(hc), OloOps.placeW(isBid, tick, size, pos, 0));
        vm.stopPrank();
    }

    function _hostile(ReentrantToken rt, MarketWord hc, uint32 askPos, uint32 bidPos)
        internal
        view
        returns (IOloFlashUncross.UncrossParams memory)
    {
        IOloFlashUncross.Leg memory buy = IOloFlashUncross.Leg(
            MarketWord.unwrap(hc), OloOps.takeW(true, 2 * LOT, 0), OloOps.poolList(OloOps.poolEntry(askPos, T))
        );
        IOloFlashUncross.Leg memory sell = IOloFlashUncross.Leg(
            MarketWord.unwrap(hc), OloOps.takeW(false, LOT, 0), OloOps.poolList(OloOps.poolEntry(bidPos, RICH))
        );
        return _params(address(quote), PriceGrid.quoteUp(2 * LOT, T) * 2, address(rt), 1, buy, sell);
    }

    function _executorAccountEmpty(address token) internal view {
        uint256 id = book.tokenId(token);
        if (id != 0) assertEq(book.balanceOf(id, address(exec)), 0);
    }
}

/// Random uncrosses: the executor never ends holding anything, every success pays the recipient the profit it
/// reports, and a leg with a reserved bit set never runs.
contract OloFlashUncrossAccountingInvariantTest is OloBase {
    OloFlashUncross internal exec;
    address internal recipient = address(0xB0B);

    function setUp() public {
        _deploy();
        exec = _newExec();
        address seller = _maker();
        address buyer = _maker();
        vm.prank(seller);
        book.place(OloOps.key(c), OloOps.placeW(false, T, 50 * LOT, 1, 0));
        vm.prank(buyer);
        book.place(OloOps.key(c), OloOps.placeW(true, T + 80, 50 * LOT, 2, 0));
        bytes4[] memory selectors = new bytes4[](2);
        selectors[0] = this.tryUncross.selector;
        selectors[1] = this.tryRefuse.selector;
        targetContract(address(this));
        targetSelector(FuzzSelector({addr: address(this), selectors: selectors}));
    }

    function invariant_executor_and_recipient_accounting() public view {
        assertEq(base.balanceOf(address(exec)), 0);
        assertEq(quote.balanceOf(address(exec)), 0);
        assertEq(book.balanceOf(baseId, address(exec)), 0);
        assertEq(book.balanceOf(quoteId, address(exec)), 0);
    }

    function tryUncross(uint96 amount, uint256 minProfit, bool baseProfit) external {
        amount = uint96(bound(amount, 1, LOT));
        minProfit = bound(minProfit, 0, 1e15);
        bytes memory ask = OloOps.poolList(OloOps.poolEntry(1, T));
        bytes memory bid = OloOps.poolList(OloOps.poolEntry(2, T + 80));
        uint256 baseBefore = base.balanceOf(recipient);
        uint256 quoteBefore = quote.balanceOf(recipient);
        try exec.uncross(
            IOloFlashUncross.UncrossParams({
                token: address(quote),
                amount: PriceGrid.quoteUp(amount, T) * 3,
                profitToken: baseProfit ? address(base) : address(quote),
                minProfit: minProfit,
                recipient: recipient,
                deadline: block.timestamp + 1,
                first: IOloFlashUncross.Leg(MarketWord.unwrap(c), OloOps.takeW(true, amount, 0), ask),
                second: IOloFlashUncross.Leg(MarketWord.unwrap(c), OloOps.takeW(false, amount, 0), bid)
            })
        ) returns (
            uint256 profit
        ) {
            uint256 baseGain = base.balanceOf(recipient) - baseBefore;
            uint256 quoteGain = quote.balanceOf(recipient) - quoteBefore;
            assertGe(profit, minProfit);
            assertTrue(baseGain > 0 || quoteGain > 0, "a success paid a token");
            if (baseProfit) assertEq(baseGain, profit);
            else assertEq(quoteGain, profit);
        } catch {}
    }

    function tryRefuse(uint8 bit, uint8 mode, uint256 amount) external {
        bit = uint8(bound(bit, 198, 255));
        amount = bound(amount, 0, LOT);
        IOloFlashUncross.Leg memory buy =
            IOloFlashUncross.Leg(MarketWord.unwrap(c), OloOps.takeW(true, amount, mode) | (uint256(1) << bit), "");
        IOloFlashUncross.Leg memory sell = IOloFlashUncross.Leg(MarketWord.unwrap(c), OloOps.takeW(false, 1, 0), "");
        try exec.uncross(
            IOloFlashUncross.UncrossParams({
                token: address(quote),
                amount: amount,
                profitToken: address(quote),
                minProfit: 0,
                recipient: recipient,
                deadline: block.timestamp + 1,
                first: buy,
                second: sell
            })
        ) {
            assertTrue(false, "a reserved bit is not a take");
        } catch {}
    }
}
