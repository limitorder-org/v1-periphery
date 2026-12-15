// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Limitorder Technology Pte. Ltd.
pragma solidity 0.8.38;

import {Test} from "forge-std/Test.sol";
import {Brutalizer} from "olobook/test/utils/Brutalizer.sol";
import {TokenOps, IERC20Calls} from "../../src/libraries/TokenOps.sol";
import {ViewCall} from "../../src/libraries/ViewCall.sol";
import {IBroker} from "../../src/broker/IBroker.sol";
import {BrokerSig} from "../broker/BrokerTestLib.sol";
import {LockProbe, OwnerProbe, CloneProbeFactory, BrokerAsmProbe, FlipStreamProbe} from "./AsmProbes.sol";

/// A token that answers every call with the bytes it was set to, or reverts with them, and records the call data of
/// the last call it did not revert (state: for the writes only, `transfer` and `transferFrom`).
contract AnswerToken {
    bytes internal _answer;
    bool internal _reverts;
    bytes32 public lastCall;

    function set(bytes calldata answer, bool reverts) external {
        _answer = answer;
        _reverts = reverts;
        lastCall = 0;
    }

    fallback(bytes calldata data) external returns (bytes memory) {
        bytes memory a = _answer;
        if (_reverts) {
            assembly ("memory-safe") {
                revert(add(a, 0x20), mload(a))
            }
        }
        lastCall = keccak256(data);
        return a;
    }
}

/// AnswerToken for a static call (`balanceOf`): it writes nothing. With `echo` it answers the keccak256 of the call
/// data it was sent, one word.
contract ViewAnswerToken {
    bytes internal _answer;
    bool internal _reverts;
    bool internal _echo;

    function set(bytes calldata answer, bool reverts, bool echo) external {
        _answer = answer;
        _reverts = reverts;
        _echo = echo;
    }

    fallback(bytes calldata data) external returns (bytes memory) {
        bytes memory a = _answer;
        if (_reverts) {
            assembly ("memory-safe") {
                revert(add(a, 0x20), mload(a))
            }
        }
        if (_echo) return abi.encode(keccak256(data));
        return a;
    }
}

/// The periphery's internal assembly blocks (docs/ASSEMBLY.md) under what they must not care about: junk in the scratch
/// space and the free memory, the free memory pointer off its word boundary, dirty high bits in address arguments, and
/// junk calldata after what a calldata block reads. Each runs clean and armed with the same inputs; the two must agree,
/// and the frame must be intact after the armed run (`_checkMemory`: the free memory pointer, the zero slot, a canary
/// below the free memory). TransientLock's word and the Broker's `_empty`, Solidity whose block forms measure the same
/// (ASSEMBLY.md, "Kept in Solidity"), keep their tests here.
///
/// TokenOps' three calls are held to the library's own Solidity form of each, `tryCall` or `tryRead` of the
/// `abi.encodeCall` (what each block's comment says it is), over any answer a token may give, their address arguments
/// dirty in the armed run.
contract PeripheryAsmMemoryTest is Test, Brutalizer {
    AnswerToken tok;
    ViewAnswerToken vtok;
    BrokerAsmProbe probe;

    /// secp256k1's group order
    uint256 constant N = 0xfffffffffffffffffffffffffffffffebaaedce6af48a03bbfd25e8cd0364141;

    function setUp() public {
        tok = new AnswerToken();
        vtok = new ViewAnswerToken();
        probe = new BrokerAsmProbe(address(vtok)); // any address with code serves as the book
    }

    /// A token's answer: `len` mod 97 bytes from `raw` (a byte's index where `raw` runs out); with `one`, a first
    /// word of 1 (when there is one), so the answers that pass are not left to chance.
    function _answer(bytes memory raw, uint8 len, bool one) internal pure returns (bytes memory a) {
        a = new bytes(uint256(len) % 97);
        for (uint256 i; i < a.length; ++i) {
            a[i] = i < raw.length ? raw[i] : bytes1(uint8(i));
        }
        if (one && a.length >= 32) {
            for (uint256 i; i < 31; ++i) {
                a[i] = 0;
            }
            a[31] = 0x01;
        }
    }

    // ============================================================ TokenOps

    /// `balanceOf` is `tryRead` of `balanceOf(who)` over any answer (a word or more, a short one, none, a revert),
    /// under junk, `who` with dirty high bits (the block clears them); a token address with dirty high bits reads the
    /// same (STATICCALL takes its low 160 bits).
    function testFuzz_balanceOf_is_tryRead_under_junk(
        bytes memory raw,
        uint8 len,
        bool one,
        bool reverts,
        address who,
        uint256 seed
    ) public {
        vtok.set(_answer(raw, len, one), reverts, false);
        (bool wantOk, uint256 want) = TokenOps.tryRead(address(vtok), abi.encodeCall(IERC20Calls.balanceOf, (who)));
        Armed memory armed = _arm(seed);
        (bool ok, uint256 amount) = TokenOps.balanceOf(address(vtok), _dirtyAddress(who, seed));
        (bool ok2, uint256 amount2) = TokenOps.balanceOf(_dirtyAddress(address(vtok), seed), who);
        _checkMemory(armed);
        assertEq(ok, wantOk, "ok");
        assertEq(amount, want, "the word");
        assertEq(ok2, wantOk, "ok, a dirty token address");
        assertEq(amount2, want, "the word, a dirty token address");
    }

    /// The call `balanceOf` sends is `balanceOf(who)`, byte for byte (the echo token answers its keccak256).
    function testFuzz_balanceOf_sends_balanceOf_who(address who, uint256 seed) public {
        vtok.set("", false, true);
        Armed memory armed = _arm(seed);
        (bool ok, uint256 amount) = TokenOps.balanceOf(address(vtok), who);
        _checkMemory(armed);
        assertTrue(ok);
        assertEq(bytes32(amount), keccak256(abi.encodeCall(IERC20Calls.balanceOf, (who))));
    }

    /// `transfer` is `tryCall` of `transfer(to, amount)` over any answer, under junk with `to`'s high bits dirty: the
    /// same outcome and the same call data at the token; a dirty token address the same (CALL and EXTCODESIZE take its
    /// low 160 bits).
    function testFuzz_transfer_is_tryCall_under_junk(
        bytes memory raw,
        uint8 len,
        bool one,
        bool reverts,
        address to,
        uint256 amount,
        uint256 seed,
        bool dirtyToken
    ) public {
        bytes memory answer = _answer(raw, len, one);
        tok.set(answer, reverts);
        bool want = TokenOps.tryCall(address(tok), abi.encodeCall(IERC20Calls.transfer, (to, amount)));
        bytes32 wantCall = tok.lastCall();
        tok.set(answer, reverts);
        address t = address(tok);
        Armed memory armed = _arm(seed);
        if (dirtyToken) t = _dirtyAddress(t, seed);
        bool ok = TokenOps.transfer(t, _dirtyAddress(to, seed), amount);
        _checkMemory(armed);
        assertEq(ok, want, "ok");
        assertEq(tok.lastCall(), wantCall, "the call data");
        if (!reverts) assertEq(wantCall, keccak256(abi.encodeCall(IERC20Calls.transfer, (to, amount))), "transfer");
    }

    /// `transferFrom` as `transfer`, `from` and `to` both dirty.
    function testFuzz_transferFrom_is_tryCall_under_junk(
        bytes memory raw,
        uint8 len,
        bool one,
        bool reverts,
        address from,
        address to,
        uint256 amount,
        uint256 seed,
        bool dirtyToken
    ) public {
        bytes memory answer = _answer(raw, len, one);
        tok.set(answer, reverts);
        bool want = TokenOps.tryCall(address(tok), abi.encodeCall(IERC20Calls.transferFrom, (from, to, amount)));
        bytes32 wantCall = tok.lastCall();
        tok.set(answer, reverts);
        address t = address(tok);
        Armed memory armed = _arm(seed);
        if (dirtyToken) t = _dirtyAddress(t, seed);
        bool ok = TokenOps.transferFrom(t, _dirtyAddress(from, seed >> 96), _dirtyAddress(to, seed), amount);
        _checkMemory(armed);
        assertEq(ok, want, "ok");
        assertEq(tok.lastCall(), wantCall, "the call data");
        if (!reverts) {
            assertEq(wantCall, keccak256(abi.encodeCall(IERC20Calls.transferFrom, (from, to, amount))), "transferFrom");
        }
    }

    /// The answers that decide, one by one, each against `tryCall`: a word of 1 passes, with more bytes after it too;
    /// 0, 2, a 1 in the top byte, 31 bytes or 1 byte, and any revert do not; nothing passes only from an address with
    /// code. Under junk, so a short answer that leaves the scratch word's junk in place is read as short.
    function testFuzz_transfer_answers(uint256 seed) public {
        bytes[9] memory answers = [
            abi.encode(uint256(1)),
            abi.encode(uint256(1), uint256(7)),
            abi.encode(uint256(0)),
            abi.encode(uint256(2)),
            abi.encode(uint256(1) << 248),
            abi.encodePacked(bytes31(0)),
            abi.encodePacked(uint8(1)),
            bytes(""),
            abi.encode(uint256(type(uint256).max))
        ];
        bool[9] memory pass = [true, true, false, false, false, false, false, true, false];
        for (uint256 i; i < answers.length; ++i) {
            for (uint256 r; r < 2; ++r) {
                tok.set(answers[i], r == 1);
                Armed memory armed = _arm(seed ^ i);
                bool ok = TokenOps.transfer(address(tok), address(0xB0B), 5);
                bool okFrom = TokenOps.transferFrom(address(tok), address(0xA11CE), address(0xB0B), 5);
                _checkMemory(armed);
                assertEq(ok, pass[i] && r == 0, "transfer");
                assertEq(okFrom, pass[i] && r == 0, "transferFrom");
                assertEq(ok, TokenOps.tryCall(address(tok), abi.encodeCall(IERC20Calls.transfer, (address(0xB0B), 5))));
            }
        }
    }

    /// An address without code: every call succeeds with nothing, so `transfer` and `transferFrom` fail (no code) and
    /// `balanceOf` reads nothing, as `tryCall` and `tryRead` do.
    function testFuzz_no_code(uint256 seed) public {
        address none = address(0xDEAD0000);
        Armed memory armed = _arm(seed);
        bool ok = TokenOps.transfer(none, address(0xB0B), 5);
        bool okFrom = TokenOps.transferFrom(none, address(0xA11CE), address(0xB0B), 5);
        (bool okBal, uint256 bal) = TokenOps.balanceOf(none, address(0xB0B));
        _checkMemory(armed);
        assertFalse(ok);
        assertFalse(okFrom);
        assertFalse(okBal);
        assertEq(bal, 0);
        assertFalse(TokenOps.tryCall(none, abi.encodeCall(IERC20Calls.transfer, (address(0xB0B), 5))));
    }

    /// The blocks clear an address argument's high bits, as an ABI encoder does: `who`, `to` and `from` with dirty
    /// ones give the call data of the clean address, byte for byte.
    function testFuzz_address_arguments_are_masked(address who, uint96 high) public {
        address dirty = _dirtyAddress(who, high);
        vtok.set("", false, true);
        (, uint256 echoed) = TokenOps.balanceOf(address(vtok), dirty);
        assertEq(bytes32(echoed), keccak256(abi.encodeCall(IERC20Calls.balanceOf, (who))), "who");
        tok.set(abi.encode(uint256(1)), false);
        TokenOps.transfer(address(tok), dirty, 5);
        assertEq(tok.lastCall(), keccak256(abi.encodeCall(IERC20Calls.transfer, (who, 5))), "to");
        TokenOps.transferFrom(address(tok), dirty, dirty, 5);
        assertEq(tok.lastCall(), keccak256(abi.encodeCall(IERC20Calls.transferFrom, (who, who, 5))), "from and to");
    }

    // ============================================================ ViewCall

    /// `ViewCall.read` from a frame of its own (a revert ends it): armed with `seed`, the target's address and the
    /// selector's unused low bytes dirty (STATICCALL takes the low 160 bits; `a` overwrites the selector's word past
    /// its 4 bytes), the memory checked after.
    function viewRead(address target, bytes4 selector, uint256 a, uint256 b, uint256 c, uint256 n, uint256 seed)
        external
        view
        returns (uint256[6] memory out)
    {
        Armed memory armed = _arm(seed);
        assembly ("memory-safe") {
            selector := or(selector, shr(32, seed))
        }
        ViewCall.read(_dirtyAddress(target, seed), selector, a, b, c, out, n);
        _checkMemory(armed);
    }

    /// `read` is the plain static call of `selector ++ a ++ b ++ c` over any answer (a word or more, a short one, none,
    /// a revert), under junk: the same revert data bubbled when the call reverts, a bare revert when the answer holds
    /// fewer than `n` words, else its first `n` words.
    function testFuzz_viewCall_is_the_static_call_under_junk(
        bytes memory raw,
        uint8 len,
        bool reverts,
        bytes4 selector,
        uint256 a,
        uint256 b,
        uint256 c,
        uint8 nSeed,
        uint256 seed
    ) public {
        uint256 n = 1 + uint256(nSeed) % 6;
        bytes memory answer = new bytes(uint256(len) % 225);
        for (uint256 i; i < answer.length; ++i) {
            answer[i] = i < raw.length ? raw[i] : bytes1(uint8(i * 7));
        }
        vtok.set(answer, reverts, false);
        (bool ok, bytes memory ret) = address(vtok).staticcall(abi.encodePacked(selector, a, b, c));
        (bool ok2, bytes memory ret2) =
            address(this).staticcall(abi.encodeCall(this.viewRead, (address(vtok), selector, a, b, c, n, seed)));
        if (!ok) {
            assertFalse(ok2, "the call's revert");
            assertEq(ret2, ret, "its revert data bubbled");
        } else if (ret.length < n * 32) {
            assertFalse(ok2, "a short answer");
            assertEq(ret2.length, 0, "a bare revert");
        } else {
            assertTrue(ok2);
            uint256[6] memory out = abi.decode(ret2, (uint256[6]));
            for (uint256 i; i < n; ++i) {
                assertEq(out[i], uint256(bytes32(_slice32(ret, i * 32))), "word i");
            }
        }
    }

    /// The call `read` sends is the selector and the three words, byte for byte (the echo token answers its
    /// keccak256), whatever the selector's word held below its 4 bytes.
    function testFuzz_viewCall_sends_the_selector_and_three_words(
        bytes4 selector,
        uint256 a,
        uint256 b,
        uint256 c,
        uint256 seed
    ) public {
        vtok.set("", false, true);
        uint256[6] memory out = this.viewRead(address(vtok), selector, a, b, c, 1, seed);
        assertEq(bytes32(out[0]), keccak256(abi.encodePacked(selector, a, b, c)));
    }

    function _slice32(bytes memory data, uint256 at) internal pure returns (bytes32 w) {
        assembly ("memory-safe") {
            w := mload(add(add(data, 0x20), at))
        }
    }

    // ============================================================ FlipStrategy's stream buffer

    /// `_newStream` then `_push` of up to 64 ops (BULK_MAX) of 1 to 25 bytes each (a PLACE is 25, a CANCEL 6): the
    /// stream is its header (the market count, then the one or two words) and each op's first bytes, byte for byte, the
    /// same clean and under junk, and the memory past the buffer untouched.
    function testFuzz_flipStream_is_its_header_and_ops_under_junk(uint256 w0, uint256 w1, uint256 seed, uint8 nSeed)
        public
    {
        FlipStreamProbe flipProbe = new FlipStreamProbe(address(vtok));
        uint256 n = uint256(nSeed) % 65;
        uint256[] memory ops = new uint256[](n);
        uint256[] memory lens = new uint256[](n);
        bytes memory want = w1 == 0 ? abi.encodePacked(uint8(1), w0) : abi.encodePacked(uint8(2), w0, w1);
        for (uint256 i; i < n; ++i) {
            ops[i] = uint256(keccak256(abi.encode(seed, i)));
            lens[i] = 1 + uint256(keccak256(abi.encode(seed, i, "len"))) % 25;
            bytes memory op = abi.encodePacked(bytes32(ops[i]));
            assembly ("memory-safe") {
                mstore(op, mload(add(lens, mul(add(i, 1), 0x20))))
            }
            want = bytes.concat(want, op);
        }
        assertEq(flipProbe.h_stream(w0, w1, ops, lens, false, seed), want, "clean");
        assertEq(flipProbe.h_stream(w0, w1, ops, lens, true, seed), want, "under junk");
    }

    // ============================================================ TransientLock

    /// `_setLockWord` and `_lockWord` round-trip any word, clean and under junk, and share their slot with
    /// `nonReentrant`: a call under the lock runs only on a zero word, and inside it `_lockWord` reads the modifier's 1.
    function testFuzz_lock_word_under_junk(uint256 word, uint256 seed) public {
        LockProbe p = new LockProbe();
        for (uint256 brutal; brutal < 2; ++brutal) {
            (uint256 read, bool ran, uint256 inside, uint256 afterGuard) = p.h_roundTrip(brutal == 1, seed, word);
            assertEq(read, word, "the word read back");
            assertEq(ran, word == 0, "nonReentrant reads the block's word");
            assertEq(inside, word == 0 ? 1 : 0, "the block reads nonReentrant's word");
            assertEq(afterGuard, word, "the word after the guarded call");
        }
    }

    // ============================================================ CloneFactory and FixedOwnerClone

    /// `_cloneOwned` makes the 65 bytes of EIP-1167 then the owner, clean and under junk with the owner's high bits
    /// dirty (the block shifts them out); `_owner` reads the owner back from either clone, clean and under junk.
    function testFuzz_clone_and_owner_under_junk(address owner_, uint256 seed) public {
        OwnerProbe impl = new OwnerProbe();
        CloneProbeFactory f = new CloneProbeFactory(address(impl));
        address a = f.h_clone(owner_, false, seed);
        address b = f.h_clone(owner_, true, seed);
        bytes memory want =
            abi.encodePacked(hex"363d3d373d3d3d363d73", address(impl), hex"5af43d82803e903d91602b57fd5bf3", owner_);
        assertEq(a.code, want, "the clone's code");
        assertEq(b.code, want, "the clone's code, made under junk with a dirty owner");
        assertEq(OwnerProbe(a).h_owner(false, seed), owner_, "the owner");
        assertEq(OwnerProbe(a).h_owner(true, seed), owner_, "the owner under junk");
        assertEq(OwnerProbe(b).h_owner(true, seed), owner_, "the owner of the clone made under junk");
        assertEq(OwnerProbe(a).owner(), owner_, "owner()");
    }

    /// On the implementation `_owner` reads bytes 45-64 of the implementation's own code, which `owner()` does not
    /// report (address(1)).
    function testFuzz_owner_on_the_implementation(uint256 seed) public {
        OwnerProbe impl = new OwnerProbe();
        bytes memory code = address(impl).code;
        uint160 w;
        for (uint256 i = 45; i < 65; ++i) {
            w = (w << 8) | uint8(code[i]);
        }
        assertEq(impl.h_owner(true, seed), address(w), "bytes 45-64 of its code");
        assertEq(impl.owner(), address(1), "owner()");
    }

    // ============================================================ the Broker's calldata blocks

    /// `_empty` is an empty calldata slice: offset 0, length 0 (what `msg.data[0:0]` gives).
    function test_empty_is_the_empty_slice() public {
        (uint256 offset, uint256 length) = probe.h_empty();
        assertEq(offset, 0, "offset");
        assertEq(length, 0, "length");
    }

    /// `_recover` reads the signature's 65 bytes, whatever follows them in the calldata (its 31 bytes of padding and
    /// bytes after the call data, junk here): the signer of any digest and key.
    function testFuzz_recover_reads_the_65_bytes_whatever_follows(uint256 key, bytes32 digest, bytes memory junk)
        public
    {
        key = bound(key, 1, N - 1);
        BrokerAsmProbe p = probe;
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(key, digest);
        bytes memory data = abi.encodeCall(p.h_recover, (digest, abi.encodePacked(r, s, v)));
        // the selector, the digest, the offset, the length; then the 65 bytes and 31 of padding
        uint256 pad = 4 + 0x60 + 65;
        for (uint256 i; i < 31; ++i) {
            data[pad + i] = i < junk.length ? junk[i] : bytes1(0xff);
        }
        data = bytes.concat(data, junk);
        (bool ok, bytes memory ret) = address(p).staticcall(data);
        assertTrue(ok, "recovered");
        assertEq(abi.decode(ret, (address)), vm.addr(key), "the signer");
    }

    /// What `_recover` refuses after the block (BadSignature): a length other than 65, the high-s twin of a valid
    /// signature (which ecrecover would take), v other than 27 or 28, and a signature ecrecover finds no signer for.
    function test_recover_refusals() public {
        BrokerAsmProbe p = probe;
        uint256 key = 0xA11CE;
        bytes32 digest = keccak256("digest");
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(key, digest);
        assertEq(p.h_recover(digest, abi.encodePacked(r, s, v)), vm.addr(key));
        bytes32 highS = bytes32(N - uint256(s));
        uint8 otherV = v == 27 ? 28 : 27;
        assertEq(ecrecover(digest, otherV, r, highS), vm.addr(key), "the high-s twin is the signer's to ecrecover");
        bytes[6] memory bad = [
            abi.encodePacked(r, s),
            abi.encodePacked(r, s, v, uint8(0)),
            abi.encodePacked(r, highS, otherV),
            abi.encodePacked(r, s, uint8(0)),
            abi.encodePacked(r, s, uint8(29)),
            abi.encodePacked(bytes32(0), s, v)
        ];
        for (uint256 i; i < bad.length; ++i) {
            vm.expectRevert(IBroker.BadSignature.selector);
            p.h_recover(digest, bad[i]);
        }
    }
}
