// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Limitorder Technology Pte. Ltd.
pragma solidity 0.8.38;

import {Vm} from "forge-std/Vm.sol";
import {NopPolicy} from "./OloBase.sol";
import {UncrossBase} from "./UncrossBase.sol";
import {OloOps} from "olobook/test/OloOps.sol";
import {C_KEY_MASK, C_PROPRIETARY_FLAG, MarketLib, MarketWord} from "olobook/src/types/Market.sol";
import {PriceGrid} from "olobook/src/libraries/PriceGrid.sol";
import {MockERC20} from "olobook/test/utils/MockERC20.sol";
import {IOloFlashUncross} from "../src/uncross/IOloFlashUncross.sol";
import {IOloBookBase} from "olobook/src/interfaces/IOloBookBase.sol";
import {IOloMarketPolicy} from "olobook/src/interfaces/IOloMarketPolicy.sol";

using MarketLib for MarketWord;

/// A proprietary market's policy that admits everyone.
contract AdmitAll is IOloMarketPolicy {
    function admitted(uint32, address, bool) external pure returns (bool) {
        return true;
    }
}

/// The legs: which amounts name the input (and only those are checked against the balance before the take), what one
/// market is (one key, any of its versions), that the two legs may be two listings of one pair, and that a balance
/// already held is never spent.
contract OloFlashUncrossLegsTest is UncrossBase {
    /// A base-mode buy of 1,000,000 at T-1000 pays 999,050 quote, so a flash of 999,999 quote covers it: the 1,000,000
    /// names base, not the input, and is not checked against the flash.
    function test_base_buy_below_par_is_not_overspent() public {
        uint256 size = 1_000_000;
        uint256 tick = T - 1000;
        uint32 ap = _pos();
        uint32 bp = _pos();
        address asker = _maker();
        address bidder = _maker();
        vm.prank(asker);
        book.place(OloOps.key(c), OloOps.placeW(false, tick, size, ap, 0));
        vm.prank(bidder);
        book.place(OloOps.key(c), OloOps.placeW(true, T, size, bp, 0));
        vm.recordLogs();
        uint256 profit = exec.uncross(
            _params(
                address(quote),
                999_999,
                address(quote),
                1,
                _leg(true, size, 0, OloOps.poolList(OloOps.poolEntry(ap, tick))),
                _leg(false, size, 0, OloOps.poolList(OloOps.poolEntry(bp, T)))
            )
        );
        (uint256 baseFilled, uint256 quotePaid) = _buyTake();
        assertEq(baseFilled, size);
        assertEq(quotePaid, 999_050, "the buy pays 999,050 quote");
        assertGt(profit, 0);
        assertEq(quote.balanceOf(recipient), profit);
        _executorEmpty();
    }

    /// A quote-mode sell budget of 1,009,949 is quote received, not the input, so it is not checked against the
    /// 1,000,000 base flashed. The bid is a decade above T, so the budget spends less base than was flashed; the second
    /// leg buys that base back.
    function test_quote_sell_above_par_is_not_overspent() public {
        uint32 bidPos = _pos();
        uint32 askPos = _pos();
        address bidder = _maker();
        address asker = _maker();
        vm.prank(bidder);
        book.place(OloOps.key(c), OloOps.placeW(true, RICH, LOT, bidPos, 0));
        vm.prank(asker);
        book.place(OloOps.key(c), OloOps.placeW(false, T, 2 * LOT, askPos, 0));
        IOloFlashUncross.Leg memory sell = IOloFlashUncross.Leg(
            MarketWord.unwrap(c), OloOps.quoteW(false, 1_009_949, 0), OloOps.poolList(OloOps.poolEntry(bidPos, RICH))
        );
        IOloFlashUncross.Leg memory buyBack = IOloFlashUncross.Leg(
            MarketWord.unwrap(c), OloOps.takeW(true, 0, OloOps.QUOTE), OloOps.poolList(OloOps.poolEntry(askPos, T))
        );
        vm.recordLogs();
        uint256 profit = exec.uncross(_params(address(base), 1_000_000, address(base), 1, sell, buyBack));
        (uint256 baseSold,) = _sellTake();
        assertGt(baseSold, 0);
        assertLt(baseSold, 1_000_000, "1,009,949 quote does not spend 1,009,949 base");
        assertGt(profit, 0);
        _executorEmpty();
    }

    /// Two listings of one pair (another fee, so another id and key): an ask on the fixture market below a bid on the
    /// other is uncrossed by one flash, each leg under its own market's key, and nobody brings any tokens.
    function test_two_markets_of_one_pair_uncross() public {
        uint32 other = book.listMarketQuote(address(base), address(quote), 300, 5, 1, 0);
        MarketWord cB = book.configOf(other);
        assertTrue((MarketWord.unwrap(c) ^ MarketWord.unwrap(cB)) & C_KEY_MASK != 0, "another key");
        uint256 size = 10 * LOT;
        bytes memory ask = _place(false, T, size); // 1.00 on the fixture market (50 ppm)
        bytes memory bid = _placeOn(cB, true, T + 1000, size); // 1.01 on the other (300 ppm)
        uint256 bookBase = base.balanceOf(address(book));
        uint256 bookQuote = quote.balanceOf(address(book));
        vm.recordLogs();
        uint256 profit = exec.uncross(
            _params(
                address(quote),
                10_000_500,
                address(quote),
                1,
                _leg(true, size, OloOps.FOK, ask),
                _legOn(cB, false, size, OloOps.FOK, bid)
            )
        );
        // buy 10,000,000 + 500 fee on the fixture market, sell 10,100,000 - 3,030 fee on the other
        assertEq(profit, 10_096_970 - 10_000_500);
        assertEq(quote.balanceOf(recipient), profit);
        assertEq(base.balanceOf(recipient), 0);
        assertEq(quote.balanceOf(address(book)), bookQuote - profit, "only the profit left the book");
        assertEq(base.balanceOf(address(book)), bookBase);
        _executorEmpty();
        uint256 buyMarket;
        uint256 sellMarket;
        Vm.Log[] memory logs = vm.getRecordedLogs();
        bytes32 takeTopic = keccak256("Take(uint48,address,uint256,uint256,uint256,uint256,bytes)");
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].topics[0] != takeTopic) continue;
            (uint256 packed,,,,) = abi.decode(logs[i].data, (uint256, uint256, uint256, uint256, bytes));
            uint256 id = uint48(uint256(logs[i].topics[1])) >> 16;
            if (packed & 1 == 1) buyMarket = id;
            else sellMarket = id;
        }
        assertEq(buyMarket, m, "bought on the fixture market");
        assertEq(sellMarket, other, "sold on the other listing");
    }

    /// The same, the other way round: base flashed, sold into the rich bid on the other market first, bought back
    /// on the fixture market; the profit is base.
    function test_two_markets_of_one_pair_base_flash() public {
        MarketWord cB = book.configOf(book.listMarketQuote(address(base), address(quote), 50, 6, 2, 0));
        bytes memory bid = _placeOn(cB, true, RICH, LOT); // 10.0 on the other (minQuote 2)
        bytes memory ask = _place(false, T, 2 * LOT); // 1.00 on the fixture market
        uint256 profit = exec.uncross(
            _params(
                address(base), LOT, address(base), 1, _legOn(cB, false, LOT, 0, bid), _leg(true, 0, OloOps.QUOTE, ask)
            )
        );
        assertGt(profit, 0);
        assertEq(base.balanceOf(recipient), profit);
        _executorEmpty();
    }

    /// Every listing of the pair is a market a leg may name (another spacing, minQuote, or a proprietary one, whose
    /// policy is still asked by the take). A word no listing has is not looked up: the book derives every order's slot
    /// from the full C, so its take fills nothing, and the uncross reverts with nothing moved. A leg on another pair is
    /// refused before the flash.
    function test_other_listings_of_the_pair_and_forged_words() public {
        (bytes memory ask,) = _cross(T, RICH, LOT);

        book.setProprietaryListingAllowed(address(this), true);
        MarketWord refusing = book.configOf(
            book.listMarketQuoteProprietary(address(base), address(quote), 50, 6, 1, 0, address(new NopPolicy()))
        );
        assertTrue(refusing.isProprietary());
        vm.expectRevert(IOloBookBase.NotAdmitted.selector);
        exec.uncross(
            _params(
                address(quote), 2 * LOT, address(quote), 0, _leg(true, LOT, 0, ask), _legOn(refusing, false, LOT, 0, "")
            )
        );

        MarketWord admitting = book.configOf(
            book.listMarketQuoteProprietary(address(base), address(quote), 60, 6, 1, 0, address(new AdmitAll()))
        );
        bytes memory propBid = _placeOn(admitting, true, RICH, LOT);
        assertGt(
            exec.uncross(
                _params(
                    address(quote),
                    2 * LOT,
                    address(quote),
                    1,
                    _leg(true, LOT, 0, ask),
                    _legOn(admitting, false, LOT, 0, propBid)
                )
            ),
            0,
            "an admitting proprietary listing of the pair"
        );
        _executorEmpty();

        (, bytes memory bid) = _cross(T, RICH, LOT);
        MarketWord wide = book.configOf(book.listMarketQuote(address(base), address(quote), 50, 5, 1, 0));
        bytes memory wideAsk = _placeOn(wide, false, T, LOT);
        assertGt(
            exec.uncross(
                _params(
                    address(quote),
                    2 * LOT,
                    address(quote),
                    1,
                    _legOn(wide, true, LOT, 0, wideAsk),
                    _leg(false, LOT, 0, bid)
                )
            ),
            0,
            "a 5-figure listing of the pair"
        );
        _executorEmpty();

        (ask, bid) = _cross(T, RICH, LOT);
        uint256 bookQuote = quote.balanceOf(address(book));
        uint256 flash = PriceGrid.quoteUp(LOT, T) * 2;
        // the fixture's id under a proprietary bit it was not listed with: the book refuses the take
        IOloFlashUncross.Leg memory forged = _leg(false, LOT, 0, bid);
        forged.c = MarketWord.unwrap(c) ^ C_PROPRIETARY_FLAG;
        vm.expectRevert(IOloBookBase.NotAdmitted.selector);
        exec.uncross(_params(address(quote), flash, address(quote), 0, _leg(true, LOT, 0, ask), forged));

        // the pair's ids under an id no market has: the buy fills, the sell finds no order, the flash is not repaid
        IOloFlashUncross.Leg memory unlisted = _leg(false, LOT, 0, bid);
        unlisted.c = (MarketWord.unwrap(c) & ~uint256(0xffffffff << 224)) | (uint256(999) << 224); // no market 999
        vm.expectRevert(IOloFlashUncross.Unpaid.selector);
        exec.uncross(_params(address(quote), flash, address(quote), 0, _leg(true, LOT, 0, ask), unlisted));

        MockERC20 third = new MockERC20("Third", "T3", 6);
        MarketWord otherPair = book.configOf(book.listMarketQuote(address(base), address(third), 50, 6, 1, 0));
        vm.expectRevert(IOloFlashUncross.BadLeg.selector);
        exec.uncross(
            _params(
                address(quote), 1, address(quote), 0, _leg(true, LOT, 0, ask), _legOn(otherPair, false, LOT, 0, bid)
            )
        );
        assertEq(quote.balanceOf(address(book)), bookQuote, "nothing moved");
        _executorEmpty();
        // the orders the forged words named are still there for the market's own key
        assertGt(
            exec.uncross(
                _params(address(quote), flash, address(quote), 1, _leg(true, LOT, 0, ask), _leg(false, LOT, 0, bid))
            ),
            0
        );
        _executorEmpty();
    }

    function test_two_versions_of_one_market_are_one_market() public {
        uint32 ap = _pos();
        address asker = _maker();
        vm.prank(asker);
        book.place(OloOps.key(c), OloOps.placeW(false, T, LOT, ap, 0));
        MarketWord v1 = c;
        _setMarketFee(100);
        assertEq(c.version(), 2);
        assertEq(MarketWord.unwrap(OloOps.key(v1)), MarketWord.unwrap(OloOps.key(c)));
        uint32 bp = _pos();
        address bidder = _maker();
        vm.prank(bidder);
        book.place(OloOps.key(c), OloOps.placeW(true, RICH, LOT, bp, 0));
        vm.recordLogs();
        uint256 profit = exec.uncross(
            _params(
                address(quote),
                PriceGrid.quoteUp(LOT, T) * 2,
                address(quote),
                1,
                _legOn(v1, true, LOT, 0, OloOps.poolList(OloOps.poolEntry(ap, T))),
                _leg(false, LOT, 0, OloOps.poolList(OloOps.poolEntry(bp, RICH)))
            )
        );
        assertGt(profit, 0);
        _executorEmpty();
        uint256 buyVersion;
        uint256 sellVersion;
        Vm.Log[] memory logs = vm.getRecordedLogs();
        bytes32 takeTopic = keccak256("Take(uint48,address,uint256,uint256,uint256,uint256,bytes)");
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].topics[0] != takeTopic) continue;
            (uint256 packed,,,,) = abi.decode(logs[i].data, (uint256, uint256, uint256, uint256, bytes));
            uint16 version = uint16(uint256(logs[i].topics[1]));
            if (packed & 1 == 1) buyVersion = version;
            else sellVersion = version;
        }
        assertEq(buyVersion, 1, "the ask filled in the historical version");
        assertEq(sellVersion, 2, "the bid filled in the current version");
    }

    function test_input_sized_amounts_still_refuse_an_overspend() public {
        (bytes memory ask, bytes memory bid) = _cross(T, RICH, LOT);
        // quote-mode buy: the amount is quote, and 5,000,000 is more quote than the flash
        vm.expectRevert(IOloFlashUncross.Overspent.selector);
        exec.uncross(
            _params(
                address(quote),
                1_000,
                address(quote),
                0,
                _leg(true, 5_000_000, OloOps.QUOTE, ask),
                _leg(false, 1, 0, bid)
            )
        );
        // base-mode sell: the amount is base, and LOT is more base than the flash of 1
        vm.expectRevert(IOloFlashUncross.Overspent.selector);
        exec.uncross(_params(address(base), 1, address(base), 0, _leg(false, LOT, 0, bid), _leg(true, 1, 0, ask)));
        _executorEmpty();
    }

    function test_auto_amount_is_the_input_and_ignores_a_parked_balance() public {
        _park(address(quote), 9e6);
        (bytes memory ask, bytes memory bid) = _cross(T, RICH, LOT);
        uint256 profit = exec.uncross(
            _params(
                address(quote),
                PriceGrid.quoteUp(LOT, T) * 2,
                address(quote),
                1,
                _leg(true, 0, OloOps.QUOTE, ask),
                _leg(false, 0, 0, bid)
            )
        );
        assertGt(profit, 0);
        assertEq(book.balanceOf(quoteId, address(exec)), 9e6);
        _walletEmpty();
    }

    function test_output_sized_take_cannot_spend_a_parked_balance() public {
        _park(address(quote), 5e6);
        (bytes memory ask, bytes memory bid) = _cross(T, RICH, LOT);
        // base-mode buy of LOT costs about 1e6 quote. The flash is 1,000. The parked quote would pay it, and must not.
        vm.expectRevert(IOloFlashUncross.Overspent.selector);
        exec.uncross(
            _params(address(quote), 1_000, address(quote), 0, _leg(true, LOT, 0, ask), _leg(false, LOT, 0, bid))
        );
        assertEq(book.balanceOf(quoteId, address(exec)), 5e6);

        _park(address(base), 5e6);
        // quote-mode sell whose budget needs more base than the flash. The parked base would fill it, and must not.
        vm.expectRevert(IOloFlashUncross.Overspent.selector);
        exec.uncross(
            _params(
                address(base), 1, address(base), 0, _leg(false, 1_009_949, OloOps.QUOTE, bid), _leg(true, 1, 0, ask)
            )
        );
        assertEq(book.balanceOf(baseId, address(exec)), 5e6);
    }

    function test_zero_amount_rejects_an_output_sized_mode() public {
        (bytes memory ask, bytes memory bid) = _cross(T, RICH, LOT);
        vm.expectRevert(IOloFlashUncross.BadLeg.selector);
        exec.uncross(_params(address(quote), 1e6, address(quote), 0, _leg(true, 0, 0, ask), _leg(false, LOT, 0, bid)));
        vm.expectRevert(IOloFlashUncross.BadLeg.selector);
        exec.uncross(
            _params(address(base), 1e6, address(base), 0, _leg(false, 0, OloOps.QUOTE, bid), _leg(true, LOT, 0, ask))
        );
    }

    function test_partial_fok_base_buy_below_par() public {
        // The ask is below par and smaller than the base the take names. maxLeft covers that shortfall. A flash of
        // 500,000 quote pays for the half; the 1,000,000 named is base, not checked against it.
        uint32 ap = _pos();
        uint32 bp = _pos();
        address asker = _maker();
        address bidder = _maker();
        vm.prank(asker);
        book.place(OloOps.key(c), OloOps.placeW(false, T - 1000, LOT / 2, ap, 0));
        vm.prank(bidder);
        book.place(OloOps.key(c), OloOps.placeW(true, T, LOT / 2, bp, 0));
        IOloFlashUncross.Leg memory buy = _leg(true, LOT, 0, OloOps.poolList(OloOps.poolEntry(ap, T - 1000)));
        buy.params = OloOps.fokW(true, LOT, 0, LOT / 2);
        IOloFlashUncross.Leg memory sell = _leg(false, LOT / 2, 0, OloOps.poolList(OloOps.poolEntry(bp, T)));
        vm.recordLogs();
        uint256 profit = exec.uncross(_params(address(quote), 500_000, address(quote), 1, buy, sell));
        (uint256 baseFilled, uint256 quotePaid) = _buyTake();
        assertEq(baseFilled, LOT / 2);
        assertLt(quotePaid, 500_000);
        assertGt(profit, 0);
        _executorEmpty();
    }

    function test_fee_changes_the_quote_a_base_buy_pays() public {
        _setMarketFee(150);
        uint32 ap = _pos();
        uint32 bp = _pos();
        address asker = _maker();
        address bidder = _maker();
        vm.prank(asker);
        book.place(OloOps.key(c), OloOps.placeW(false, T - 1000, 1_000_000, ap, 0));
        vm.prank(bidder);
        book.place(OloOps.key(c), OloOps.placeW(true, T, 1_000_000, bp, 0));
        vm.recordLogs();
        exec.uncross(
            _params(
                address(quote),
                999_999,
                address(quote),
                0,
                _leg(true, 1_000_000, 0, OloOps.poolList(OloOps.poolEntry(ap, T - 1000))),
                _leg(false, 1_000_000, 0, OloOps.poolList(OloOps.poolEntry(bp, T)))
            )
        );
        // 150 ppm of 999,000 quote, rounded up, on top of the 999,000. More than the 50 ppm probe's 999,050.
        (, uint256 quotePaid) = _buyTake();
        // 999,000 quote plus 150 ppm rounded up: 150. The 50 ppm probe pays 999,050.
        assertEq(quotePaid, 999_150);
        _executorEmpty();
    }

    /// Quote-mode buy and base-mode sell, nonzero and zero, and a fill-or-kill quote buy that is only partly filled.
    function test_quote_buy_and_base_sell_zero_nonzero_and_partial_fok() public {
        uint32 ap = _pos();
        uint32 bp = _pos();
        address asker = _maker();
        address bidder = _maker();
        vm.prank(asker);
        book.place(OloOps.key(c), OloOps.placeW(false, T, LOT, ap, 0));
        vm.prank(bidder);
        book.place(OloOps.key(c), OloOps.placeW(true, RICH, LOT, bp, 0));
        vm.recordLogs();
        uint256 profit = exec.uncross(
            _params(
                address(quote),
                2_000_000,
                address(quote),
                1,
                _leg(true, 1_100_000, OloOps.QUOTE, OloOps.poolList(OloOps.poolEntry(ap, T))),
                _leg(false, LOT, 0, OloOps.poolList(OloOps.poolEntry(bp, RICH)))
            )
        );
        (uint256 bought, uint256 paid) = _buyTake();
        assertEq(bought, LOT);
        assertGt(paid, 0);
        assertLt(paid, 1_100_000, "the quote budget was not all spent");
        assertGt(profit, 0);
        _executorEmpty();

        ap = _pos();
        bp = _pos();
        asker = _maker();
        bidder = _maker();
        vm.prank(asker);
        book.place(OloOps.key(c), OloOps.placeW(false, T, LOT / 2, ap, 0));
        vm.prank(bidder);
        book.place(OloOps.key(c), OloOps.placeW(true, RICH, LOT / 2, bp, 0));
        IOloFlashUncross.Leg memory partialBuy =
            _leg(true, 1_100_000, OloOps.QUOTE, OloOps.poolList(OloOps.poolEntry(ap, T)));
        partialBuy.params = OloOps.fokW(true, 1_100_000, OloOps.QUOTE, 1_100_000);
        vm.recordLogs();
        profit = exec.uncross(
            _params(
                address(quote),
                1_100_000,
                address(quote),
                1,
                partialBuy,
                _leg(false, LOT / 2, 0, OloOps.poolList(OloOps.poolEntry(bp, RICH)))
            )
        );
        (bought, paid) = _buyTake();
        assertEq(bought, LOT / 2);
        assertLt(paid, 1_100_000);
        assertGt(profit, 0);
        _executorEmpty();

        _park(address(base), 5e6);
        ap = _pos();
        bp = _pos();
        bidder = _maker();
        asker = _maker();
        vm.prank(bidder);
        book.place(OloOps.key(c), OloOps.placeW(true, RICH, LOT, bp, 0));
        vm.prank(asker);
        book.place(OloOps.key(c), OloOps.placeW(false, T, 2 * LOT, ap, 0));
        profit = exec.uncross(
            _params(
                address(base),
                LOT,
                address(base),
                1,
                _leg(false, 0, 0, OloOps.poolList(OloOps.poolEntry(bp, RICH))),
                _leg(true, 0, OloOps.QUOTE, OloOps.poolList(OloOps.poolEntry(ap, T)))
            )
        );
        assertGt(profit, 0);
        assertEq(book.balanceOf(baseId, address(exec)), 5e6, "a zero base sell does not spend the parked base");
    }

    function test_input_sized_overspend_leaves_the_parked_balance() public {
        _park(address(quote), 5e6);
        (bytes memory ask, bytes memory bid) = _cross(T, RICH, LOT);
        vm.expectRevert(IOloFlashUncross.Overspent.selector);
        exec.uncross(
            _params(
                address(quote), 1_000, address(quote), 0, _leg(true, 2_000, OloOps.QUOTE, ask), _leg(false, 1, 0, bid)
            )
        );
        assertEq(book.balanceOf(quoteId, address(exec)), 5e6);
        _park(address(base), 5e6);
        vm.expectRevert(IOloFlashUncross.Overspent.selector);
        exec.uncross(_params(address(base), 1, address(base), 0, _leg(false, 100, 0, bid), _leg(true, 1, 0, ask)));
        assertEq(book.balanceOf(baseId, address(exec)), 5e6);
        assertEq(book.balanceOf(quoteId, address(exec)), 5e6);
    }

    function _buyTake() internal view returns (uint256 baseFilled, uint256 quotePaid) {
        return _firstTake(true);
    }

    function _sellTake() internal view returns (uint256 baseFilled, uint256 quoteReceived) {
        return _firstTake(false);
    }

    /// The first Take of the side `buy` in the recorded logs. A buy's payment is quote + fee.
    function _firstTake(bool buy) internal view returns (uint256 baseAmount, uint256 quoteSide) {
        Vm.Log[] memory logs = vm.getRecordedLogs();
        bytes32 topic = keccak256("Take(uint48,address,uint256,uint256,uint256,uint256,bytes)");
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].topics[0] != topic) continue;
            (uint256 packed, uint256 baseFilled, uint256 quote, uint256 fee,) =
                abi.decode(logs[i].data, (uint256, uint256, uint256, uint256, bytes));
            if ((packed & 1 == 1) != buy) continue;
            return (baseFilled, buy ? quote + fee : quote - fee);
        }
        revert("no take");
    }

    function _park(address token, uint256 amount) internal {
        MockERC20(token).mint(address(exec), amount);
        vm.startPrank(address(exec));
        MockERC20(token).approve(address(book), amount);
        book.deposit(token, amount);
        vm.stopPrank();
    }
}
