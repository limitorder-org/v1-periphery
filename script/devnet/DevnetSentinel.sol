// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Limitorder Technology Pte. Ltd.
pragma solidity 0.8.38;

import {DevnetBase} from "./DevnetBase.sol";
import {IOloBookBase} from "olobook/src/interfaces/IOloBookBase.sol";
import {IOloBookExt} from "olobook/src/interfaces/IOloBookExt.sol";
import {IOwned2Step} from "olobook/src/interfaces/IOwned2Step.sol";
import {Artifacts} from "../olo/Artifacts.sol";
import {IOloSentinel} from "olobook/sentinel/IOloSentinel.sol";
import {MarketLib, MarketWord} from "olobook/src/types/Market.sol";

using MarketLib for MarketWord;

/// @notice The devnet's OloSentinel round trip: the book handed to a sentinel and its first ops scheduled, the ops
/// run a day later (one cancelled after its target's revert), and past their grace an op expired and the way back to
/// the owner.
abstract contract DevnetSentinel is DevnetBase {
    // `_opsA`'s ops, by index
    uint256 internal constant OP_SHARE = 0; // setMarketMakerShare(WBTC/USDC, 3,000)
    uint256 internal constant OP_FEE = 1; // setMarketFee(WBTC/USDC, 510, warming 4)
    uint256 internal constant OP_PAIR_FLOOR = 2; // setPairFeeFloor(WBTC, USDC, 40)
    uint256 internal constant OP_FLOOR = 3; // setGlobalFeeFloor(20)
    uint256 internal constant OP_DELAY = 4; // setDelay(2 days)
    uint256 internal constant OP_GUARDIAN = 5; // setGuardian(T3)
    uint256 internal constant OP_ADMIN = 6; // transferAdmin(ADMIN)
    uint256 internal constant OP_LISTING = 7; // setCurrentListingFee(0.02 ether): the guardian cancels it
    uint256 internal constant OP_BAD = 8; // setMarketFee(WETH/USDT, 10,001): the book refuses it; the admin cancels it
    uint256 internal constant OP_EXPIRE = 9; // setGlobalMakerShare(7,000): left to expire

    /// The first ops, scheduled together by the first admin (OWNER), each under its own key (OLO_INDEXING 4.6): see
    /// the OP_ constants. WBTC/USDC's share and fee are two keys of one market, run in one execute, share first (the
    /// core's advice).
    function _opsA() internal view returns (bytes[] memory ops) {
        ops = new bytes[](10);
        ops[OP_SHARE] = abi.encodeCall(IOloBookExt.setMarketMakerShare, (WBTC_USDC, 3_000));
        ops[OP_FEE] = abi.encodeCall(IOloBookExt.setMarketFee, (WBTC_USDC, 510, 4));
        ops[OP_PAIR_FLOOR] = abi.encodeCall(IOloBookExt.setPairFeeFloor, (address(wbtc), address(usdc), 40, true));
        ops[OP_FLOOR] = abi.encodeCall(IOloBookExt.setGlobalFeeFloor, (20));
        ops[OP_DELAY] = abi.encodeCall(IOloSentinel.setDelay, (DELAY_2));
        ops[OP_GUARDIAN] = abi.encodeCall(IOloSentinel.setGuardian, (a[T3]));
        ops[OP_ADMIN] = abi.encodeCall(IOloSentinel.transferAdmin, (a[ADMIN]));
        ops[OP_LISTING] = abi.encodeCall(IOloBookExt.setCurrentListingFee, (0.02 ether));
        ops[OP_BAD] = abi.encodeCall(IOloBookExt.setMarketFee, (WETH_USDT, 10_001, 0));
        ops[OP_EXPIRE] = abi.encodeCall(IOloBookExt.setGlobalMakerShare, (7_000));
    }

    /// The way back, scheduled by the second admin (ADMIN): WBTC/USDC's floor lifted (the pair named the other way:
    /// one key), the global floor back to 0, and the book proposed to OWNER.
    function _opsB() internal view returns (bytes[] memory ops) {
        ops = new bytes[](3);
        ops[0] = abi.encodeCall(IOloBookExt.setPairFeeFloor, (address(usdc), address(wbtc), 0, false));
        ops[1] = abi.encodeCall(IOloBookExt.setGlobalFeeFloor, (0));
        ops[2] = abi.encodeCall(IOwned2Step.transferOwnership, (a[OWNER]));
    }

    /// The scenario's last step (OLO_INDEXING 4.6): the book handed to an OloSentinel from the core's sentinel build
    /// (admin OWNER, guardian the deployer, a delay of a day): the book's `transferOwnership(sentinel)` and anyone's
    /// `acceptBookOwnership` (refused before the proposal, the book's NotPendingOwner); the owner's own calls refused
    /// from then on (NotOwner); the first ops scheduled (`_opsA`: Scheduled each); what the sentinel refuses, on a
    /// snapshot (`_sentinelRefusals`); and the guardian's cancel of the listing fee's op.
    function _sentinelHandover() internal {
        Artifacts.requireSentinel(Artifacts.SENTINEL_ART);
        vm.startBroadcast(pk[D]); // deployCode creates one level down: a one-call broadcast would not reach it
        sentinel = IOloSentinel(vm.deployCode(Artifacts.SENTINEL_ART, abi.encode(address(book), a[OWNER], a[D], DELAY)));
        vm.stopBroadcast();
        require(
            sentinel.book() == address(book) && sentinel.admin() == a[OWNER] && sentinel.guardian() == a[D]
                && sentinel.delay() == DELAY,
            "devnet: the sentinel's book, admin, guardian and delay"
        );
        address s = address(sentinel);
        bytes memory accept = abi.encodeCall(IOloSentinel.acceptBookOwnership, ());
        _refusedAt(T1, s, 0, accept, _err("NotPendingOwner()"), "acceptBookOwnership before the book proposes it");
        _as(OWNER);
        book.transferOwnership(s);
        _as(T1); // anyone
        sentinel.acceptBookOwnership();
        require(book.owner() == s && book.pendingOwner() == address(0), "devnet: the sentinel owns the book");
        _refused(OWNER, abi.encodeCall(IOloBookExt.setGlobalFeeFloor, (20)), _notOwner(), "an owner call is an op now");
        bytes[] memory ops = _opsA();
        _as(OWNER);
        uint256 eta = sentinel.schedule(ops);
        (bytes32 h, uint64 due) = sentinel.pending(sentinel.keyOf(ops[OP_FEE]));
        require(h == keccak256(ops[OP_FEE]) && due == eta && eta == block.timestamp + DELAY, "devnet: a delay ahead");
        _sentinelRefusals(ops, eta);
        bytes[] memory listing = _oneOp(ops[OP_LISTING]);
        _as(D); // the guardian
        sentinel.cancel(listing);
    }

    /// What the sentinel refuses, each tried on a snapshot, in its order: schedule NotAdmin, then per op UnknownOp (a
    /// call no owner op is, fewer than 4 bytes) and MalformedOp (a value past its type, a byte past its words), then
    /// KeyPending; execute NotAdmin, NotReady (before the eta) and NotScheduled (another op of a pending key); cancel
    /// NotCanceller (neither admin nor guardian; the guardian on a guardian change) and NotScheduled (nothing
    /// pending, or another op of a pending key: a cancel names the op, as an execute does); its own settings NotSelf but
    /// by an op; acceptAdmin NotPendingAdmin with none proposed.
    function _sentinelRefusals(bytes[] memory ops, uint256 eta) internal {
        address s = address(sentinel);
        bytes[] memory one = _oneOp(abi.encodeCall(IOloBookExt.setGlobalFeeFloor, (5)));
        _refusedAt(T1, s, 0, _scheduleData(one), _err("NotAdmin()"), "schedule: the admin only");
        one[0] = _listing(address(wbtc), address(usdc), 700, 6);
        bytes memory err = abi.encodeWithSelector(IOloSentinel.UnknownOp.selector, IOloBookExt.listMarketQuote.selector);
        _refusedAt(OWNER, s, 0, _scheduleData(one), err, "a call no owner op is");
        one[0] = hex"0102";
        err = abi.encodeWithSelector(IOloSentinel.UnknownOp.selector, bytes4(0));
        _refusedAt(OWNER, s, 0, _scheduleData(one), err, "an op of fewer than 4 bytes");
        one[0] =
            abi.encodeWithSelector(IOloBookExt.setMarketFee.selector, uint256(WBTC_USDC), uint256(1 << 24), uint256(0));
        _refusedAt(OWNER, s, 0, _scheduleData(one), _err("MalformedOp()"), "a fee past 24 bits");
        one[0] = bytes.concat(abi.encodeCall(IOloBookExt.setGlobalFeeFloor, (5)), hex"00");
        _refusedAt(OWNER, s, 0, _scheduleData(one), _err("MalformedOp()"), "a byte past its words");
        one[0] = abi.encodeCall(IOloBookExt.setMarketMakerShare, (WBTC_USDC, 4_000));
        err = abi.encodeWithSelector(IOloSentinel.KeyPending.selector, sentinel.keyOf(one[0]));
        _refusedAt(OWNER, s, 0, _scheduleData(one), err, "an op of a key pending");
        bytes memory run = abi.encodeCall(IOloSentinel.execute, (ops));
        _refusedAt(T1, s, 0, run, _err("NotAdmin()"), "execute: the admin only");
        err = abi.encodeWithSelector(IOloSentinel.NotReady.selector, sentinel.keyOf(ops[0]), eta);
        _refusedAt(OWNER, s, 0, run, err, "before the eta");
        one[0] = abi.encodeCall(IOloBookExt.setGlobalMakerShare, (6_000));
        err = abi.encodeWithSelector(IOloSentinel.NotScheduled.selector, sentinel.keyOf(one[0]));
        _refusedAt(OWNER, s, 0, abi.encodeCall(IOloSentinel.execute, (one)), err, "another op of a pending key");
        bytes memory cancel = abi.encodeCall(IOloSentinel.cancel, (_oneOp(ops[OP_GUARDIAN])));
        _refusedAt(T1, s, 0, cancel, _err("NotCanceller()"), "cancel: the admin or the guardian");
        _refusedAt(D, s, 0, cancel, _err("NotCanceller()"), "the guardian on a guardian change");
        one[0] = abi.encodeCall(IOloBookExt.setFeeRecipient, (a[T2]));
        err = abi.encodeWithSelector(IOloSentinel.NotScheduled.selector, sentinel.keyOf(one[0]));
        _refusedAt(OWNER, s, 0, abi.encodeCall(IOloSentinel.cancel, (one)), err, "a key with nothing pending");
        // a cancel names the op it stops, as an execute does: another op of a pending key leaves that key's op
        one[0] = abi.encodeCall(IOloBookExt.setGlobalMakerShare, (6_000));
        err = abi.encodeWithSelector(IOloSentinel.NotScheduled.selector, sentinel.keyOf(one[0]));
        _refusedAt(D, s, 0, abi.encodeCall(IOloSentinel.cancel, (one)), err, "cancel: another op of a pending key");
        _refusedAt(OWNER, s, 0, abi.encodeCall(IOloSentinel.setDelay, (DELAY_2)), _err("NotSelf()"), "but by an op");
        bytes memory acceptAdmin = abi.encodeCall(IOloSentinel.acceptAdmin, ());
        _refusedAt(ADMIN, s, 0, acceptAdmin, _err("NotPendingAdmin()"), "acceptAdmin with none proposed");
    }

    /// `sentinelRun()`, a day after the scheduling (OLO_INDEXING 4.6): WBTC/USDC's share then its fee in one execute
    /// (two versions in one transaction: the book's MarketConfigSet each, then the sentinel's Executed each), the
    /// floors in a second; the op whose target refuses it (a fee step past 10,000) refused as the book gives it, the
    /// whole execute with it, then cancelled by the admin; an op run again NotScheduled; a listing under the pair's new
    /// floor FeeTooLow; the sentinel's own settings (the delay, the guardian, the admin proposed); the former guardian
    /// NotCanceller; acceptAdmin NotPendingAdmin but by the admin proposed, who accepts and schedules the way back
    /// (`_opsB`, the new delay of two days ahead; NotAdmin for the former admin).
    function _sentinelOps() internal {
        bytes[] memory ops = _opsA();
        address s = address(sentinel);
        uint256 before = MarketWord.unwrap(cfg[WBTC_USDC]);
        _as(OWNER);
        sentinel.execute(_twoOps(ops[OP_SHARE], ops[OP_FEE]));
        // two versions in one transaction: the share's (its C, recorded here: the book keeps the current one only),
        // then the fee's
        uint256 shared = _atVersion(_withShare(before, 3_000), MarketWord.wrap(before).version() + 1);
        vers[WBTC_USDC].push(MarketWord.wrap(shared));
        _versioned(WBTC_USDC);
        require(
            MarketWord.unwrap(cfg[WBTC_USDC])
                == _atVersion(_withFee(shared, 510), MarketWord.wrap(shared).version() + 1),
            "devnet: the share's version, then the fee's"
        );
        _as(OWNER);
        sentinel.execute(_twoOps(ops[OP_PAIR_FLOOR], ops[OP_FLOOR]));
        bytes[] memory one = _oneOp(ops[OP_BAD]);
        bytes memory step = abi.encodePacked(IOloBookBase.FeeStepTooLarge.selector);
        _refusedAt(OWNER, s, 0, abi.encodeCall(IOloSentinel.execute, (one)), step, "the book's revert, as it gave it");
        one[0] = ops[OP_SHARE];
        bytes memory err = abi.encodeWithSelector(IOloSentinel.NotScheduled.selector, sentinel.keyOf(one[0]));
        _refusedAt(OWNER, s, 0, abi.encodeCall(IOloSentinel.execute, (one)), err, "an op run");
        bytes memory list = _listing(address(wbtc), address(usdc), 39, 5);
        _refusedV(T3, LISTING_FEE, list, IOloBookBase.FeeTooLow.selector, "a listing under the pair's new floor");
        _as(OWNER);
        sentinel.cancel(_oneOp(ops[OP_BAD]));
        bytes[] memory own = new bytes[](3);
        (own[0], own[1], own[2]) = (ops[OP_DELAY], ops[OP_GUARDIAN], ops[OP_ADMIN]);
        _as(OWNER);
        sentinel.execute(own);
        require(
            sentinel.delay() == DELAY_2 && sentinel.guardian() == a[T3] && sentinel.pendingAdmin() == a[ADMIN]
                && sentinel.admin() == a[OWNER],
            "devnet: the sentinel's own settings, by its ops"
        );
        bytes memory cancel = abi.encodeCall(IOloSentinel.cancel, (_oneOp(ops[OP_EXPIRE])));
        _refusedAt(D, s, 0, cancel, _err("NotCanceller()"), "the guardian replaced");
        bytes memory acceptAdmin = abi.encodeCall(IOloSentinel.acceptAdmin, ());
        _refusedAt(T1, s, 0, acceptAdmin, _err("NotPendingAdmin()"), "acceptAdmin: the admin proposed only");
        _as(ADMIN);
        sentinel.acceptAdmin();
        require(sentinel.admin() == a[ADMIN] && sentinel.pendingAdmin() == address(0), "devnet: the new admin");
        bytes[] memory back = _opsB();
        _refusedAt(OWNER, s, 0, _scheduleData(back), _err("NotAdmin()"), "the former admin");
        _as(ADMIN);
        uint256 eta = sentinel.schedule(back);
        require(eta == block.timestamp + DELAY_2, "devnet: the new delay");
    }

    /// `sentinelEnd()`, past the first ops' grace (OLO_INDEXING 4.6: an op runs from its eta to its eta plus 7 days):
    /// the global share's op expired (its execute Expired, its cancel NotScheduled), its key scheduled again and
    /// cancelled by the new guardian; the way back run (WBTC/USDC's floor lifted, the global floor 0, the book proposed
    /// to OWNER) and OWNER's accept: the sentinel keeps its settings and no op pending, and owns the book no more.
    function _sentinelBack() internal {
        address s = address(sentinel);
        bytes[] memory ops = _opsA();
        bytes32 kz = sentinel.keyOf(ops[OP_EXPIRE]);
        (, uint64 etaZ) = sentinel.pending(kz);
        require(etaZ != 0 && block.timestamp > etaZ + sentinel.GRACE(), "devnet: past the op's grace");
        bytes memory err = abi.encodeWithSelector(IOloSentinel.Expired.selector, kz, uint256(etaZ));
        bytes memory run = abi.encodeCall(IOloSentinel.execute, (_oneOp(ops[OP_EXPIRE])));
        _refusedAt(ADMIN, s, 0, run, err, "an op past its grace");
        err = abi.encodeWithSelector(IOloSentinel.NotScheduled.selector, kz);
        _refusedAt(ADMIN, s, 0, abi.encodeCall(IOloSentinel.cancel, (_oneOp(ops[OP_EXPIRE]))), err, "an expired op");
        bytes[] memory again = _oneOp(abi.encodeCall(IOloBookExt.setGlobalMakerShare, (7_500)));
        _as(ADMIN);
        sentinel.schedule(again); // its key free again
        _as(T3); // the guardian
        sentinel.cancel(again);
        _as(ADMIN);
        sentinel.execute(_opsB());
        require(book.pendingOwner() == a[OWNER], "devnet: the book proposed to its owner");
        _as(OWNER);
        book.acceptOwnership();
        require(book.owner() == a[OWNER] && book.pendingOwner() == address(0), "devnet: owned by OWNER again");
        (, uint24 floor,,,,) = book.pairDefaultsOf(address(0), address(1));
        (,, bool pairSet,,,) = book.pairDefaultsOf(address(wbtc), address(usdc));
        require(floor == 0 && !pairSet, "devnet: no fee floor left in force");
        bytes[] memory back = _opsB();
        for (uint256 i; i < ops.length + back.length; ++i) {
            (bytes32 h, uint64 eta) = sentinel.pending(sentinel.keyOf(i < ops.length ? ops[i] : back[i - ops.length]));
            require(h == 0 && eta == 0, "devnet: no op left pending");
        }
    }

    /// `ops` as `schedule`'s calldata.
    function _scheduleData(bytes[] memory ops) internal pure returns (bytes memory) {
        return abi.encodeCall(IOloSentinel.schedule, (ops));
    }

    function _oneOp(bytes memory op) internal pure returns (bytes[] memory ops) {
        ops = new bytes[](1);
        ops[0] = op;
    }

    function _twoOps(bytes memory op0, bytes memory op1) internal pure returns (bytes[] memory ops) {
        ops = new bytes[](2);
        (ops[0], ops[1]) = (op0, op1);
    }

    /// The revert data of an error without arguments, by its signature.
    function _err(string memory sig) internal pure returns (bytes memory) {
        return abi.encodePacked(bytes4(keccak256(bytes(sig))));
    }

    /// C with its share field (bits 174-187) `bps`.
    function _withShare(uint256 c, uint256 bps) internal pure returns (uint256) {
        return (c & ~(uint256(0x3fff) << 174)) | (bps << 174);
    }

    /// C with its fee field (bits 188-207) `ppm`.
    function _withFee(uint256 c, uint256 ppm) internal pure returns (uint256) {
        return (c & ~(uint256(0xfffff) << 188)) | (ppm << 188);
    }
}
