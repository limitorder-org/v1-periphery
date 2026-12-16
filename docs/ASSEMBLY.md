# Periphery inline assembly: the index

Every inline assembly block of the periphery's shipping contracts (OloRouter, OloFlashUncross, Broker, FlipStrategy and
the two factories), one row each: what it does, why it is assembly, what its Solidity form costs, what it relies on,
what memory it touches, and what holds it: 28 blocks, 127 lines (comments inside them included) of 3,480 non-interface
source lines (4%). OloFlashUncross has one of its own, `_paramsIn`, and runs TokenOps'. The bulk's op stream is read
by two blocks (`Broker._bulk`'s offset, `_word`); its lists are Solidity slices, so a length the stream gives passes
through no block (the core's rule 4). The bulk's Stream operation and FlipStrategy's streams have six, each with its
row, Solidity form, pinning tests and mutants ("The Stream's blocks: mutants"). The router's FLIPS hops have one, where
a hop's flips start (`_flipThenTake`): their flips, the list's patch and the book call they make are Solidity
(`_flipThenTake`, `_flipAll`, `_flipInto`, `_flip`), a FLIPS hop's flip costing tens of thousands of gas where a
hand-encoded take would save 331.

The rules are the core's (lib/v1-core/docs/ASSEMBLY.md, "The rules"), which this repo keeps close to. Four conflicts
are kept on purpose because their Solidity forms cost gas: the router's ledger, held instead the way the core holds a
loop in assembly (a twin, a differential fuzz, mutants), and three blocks that write call data past the free memory
pointer ("Accepted"). Code that a block would not make cheaper stays in Solidity ("Kept in Solidity").

## The rules, as the periphery reads them

1. **Where.** A leaf with a one-line contract: a raw slot, a calldata pointer, a word read from calldata, a call whose
   bytes Solidity would build at a cost. No loop, no arithmetic on amounts, no check that decides money.
2. **Pinned.** A test holds each block to the plain statement of what it does: where the block is internal, run clean
   and under the core's Brutalizer (junk in the scratch space and the free memory, the free memory pointer off its word
   boundary, dirty high bits) with the same result (test/asm/PeripheryAsmMemory.t.sol, the probes in
   test/asm/AsmProbes.sol; `_paramsIn` in test/OloFlashUncrossParams.t.sol); where it is private (the router's),
   through its entries, with junk in the calldata around what it reads (test/asm/OloRouterAsm.t.sol).
3. **Memory-safe, and said where.** Every block is `assembly ("memory-safe")` and its row names what it touches: the
   scratch space (0x00 .. 0x3f), the caller's bytes within their allocation, calldata, or transient storage. The core
   allows no allocation and no temporary use of the memory past the free memory pointer by a block that returns to
   Solidity (Solidity's own memory-safe rules allow the second); the rows say where a block does either.
4. **Literals only.** A block names literals, a variable's `.slot`, a calldata argument's `.offset` and `.length`, and
   nothing else; a value from the calldata enters no offset, size or slot computed inside a block unless Solidity bounded
   it first (the core adds such values after the block, `_marketSlot`).
5. **A new block pays its way in.** Its Solidity form measured on the bench, the number recorded here, a pinning test,
   an index row. A block whose Solidity form costs nothing goes back to Solidity.
6. **Bounds stated.** Unchecked arithmetic, in a block or in `unchecked`, states its bound in a comment.
7. **A change costs a bench.** A change to a block, or near one, runs the bench before and after and says what moved
   (via-IR moves code with small edits: a second call site takes a helper out of line, a new local can spill). After a
   change, PeripheryNoSpill must still pass: one word via-IR spills moves every entry's free memory start.

## The index

"Solidity form" is what the same costs without the block, measured with the shipping builds (script/build.sh) and
`forge test --isolate --match-contract GasBench -vv`, receipt gas (the `rc_` rows), each form alone against the block,
measured when its row was written (the op stream's two reads together). "Held by" names the tests that would catch the
block going wrong.

| block | lines | does | Solidity form | relies on | memory | held by |
| --- | ---: | --- | --- | --- | --- | --- |
| `OloRouter._swapRoute` (the hops' pointer) | 1 | `hops.offset`: where the packed hops start (the end, offset + length, is Solidity's, unchecked below 2^32) | none for the pointer (`.offset` has no Solidity form); the hops read through `bytes calldata` slices instead, with `_hop`'s reads: +919 a one-hop route, +1,780 two hops, +1,863 two markets, +2,709 split-merge, and a spill (free memory from 0xa0): +6 every swap | nothing | none | every route test |
| `OloRouter._swapRoute` (the ledger) | 3 | the route's ledger: `size` bytes (⌊len / 80⌋ entries of three words, computed in Solidity) taken from the free memory pointer, which moves past them; not zeroed | `new uint256[]` of the same size, the rest unchanged: +305 a one-hop route, +314 two hops, +323 split-merge (the zeroing and the length word) | a hop is at least 80 bytes, so a route has at most ⌊len / 80⌋ hops and the ledger at most one entry a hop (a hop adds at most its output; the last adds none); the route reads only entries below `held`, each written whole when added (`_addHeld`), but for one case: a hop not from the payer whose input token the route does not hold finds `held` (`_find`), has nothing available, and a take that pays 0 reads and rewrites that entry's balance word as it was (`_spendHeld` of 0), within the allocation (`held` is at most the hop's index, below ⌊len / 80⌋), so no value read unwritten is ever used | allocates `size` bytes | RouterLedgerTwin (the twin under junk, a canary right past the allocation), OloRouterLedgerRoutes, `test_route_two_hops_keeps_the_leftover_within_keep`, `test_route_refunds_the_leftover_beyond_keep`, `test_route_split_then_merge` (an entry found again), `test_a_hop_from_and_to_the_routers_account` (two entries, the next take's call data written past the ledger), `testFuzz_route_two_hops`, PeripheryNoSpill |
| `OloRouter._hop` (the three words) | 5 | hop `i`'s three words at `p`: C, take, and keep with the list's length (Solidity then takes the fields, the next offset unchecked below 2^32, and refuses a hop that runs past the end) | with the list block and the pointer: the slices above | reads 96 bytes from `p`, past the hops' end when the hop is short; Solidity's check right after (`p > end`, BadHop) refuses every such hop, as the next offset is at least `p + 80`, so what was read past the end is never used | none: calldata only | `testFuzz_a_short_last_hop_reads_nothing_past_the_hops` (the missing bytes right after the hops, then junk), `testFuzz_junk_after_the_hops_changes_nothing`, `test_route_shape_refusals`, every route test |
| `OloRouter._flipThenTake` (the flips' offset) | 2 | where a FLIPS hop's flips start: its list's end, `list.offset + list.length` (the flips' count byte, then theirs) | the offset carried across the hop in the route's state (`RouteState.flipsAt`): +17 every route, FLIPS or not (measured) | the list is `_hop`'s slice of the hops, its end checked within them before the flips' count is read there (`p >= end` is BadHop), so the sum is a calldata offset below 2^32 | none: calldata offsets only | the FLIPS tests (`OloRouterFlipsTest`: every flip read from that offset, a full and a partial fill, a probed rest, two flips in a hop, a middle hop, the permit entry), `test_badFlipsAreBadHop` (a count or an entry past the hop) |
| `OloRouter._hop` (the list) | 2 | the hop's list as a calldata slice: the offset and length Solidity computed and checked | as above | the slice within the hops (the check before it) | none | as above, `testFuzz_junk_after_the_list_changes_nothing` (the list copied to the book is the slice) |
| `OloRouter._keepOrRefund` (the ledger read) | 4 | ledger entry `e`'s id, balance and keep | with the other ledger blocks (`_find` to `_addHeld`) and the allocation as a checked `uint256[]`: +291 a one-hop route, +297 two markets, +1,294 two hops, +1,774 split-merge | `e` below `held` (the loop's bound) | the ledger, within its allocation | RouterLedgerTwin, OloRouterLedgerRoutes, `test_route_refunds_the_leftover_beyond_keep`, `test_route_two_hops_keeps_the_leftover_within_keep`, `test_a_hop_from_and_to_the_routers_account` (and `_keeps_within_keep`) |
| `OloRouter._find` | 1 | the index of a token id among the ledger's first `n` entries, or `n`: a loop | as above | `n` at most the entries written | reads the ledger within its allocation | RouterLedgerTwin (ledgers of up to 5 tokens), OloRouterLedgerRoutes, `test_route_split_then_merge` (found at entry 0), `test_a_hop_from_and_to_the_routers_account` (found past entry 0: no other test steps past it) |
| `OloRouter._heldBalance` | 1 | ledger entry `e`'s balance | as above | `e` below `held` | reads the ledger within its allocation | RouterLedgerTwin, OloRouterLedgerRoutes, the route tests above |
| `OloRouter._spendHeld` | 2 | ledger entry `e`'s balance less `amount`, unchecked | as above | `amount` at most the balance: HopOverspent checked it against `available`, that balance | writes the ledger within its allocation | RouterLedgerTwin, OloRouterLedgerRoutes, the route tests above, `test_route_charge_above_amountIn_reverts` |
| `OloRouter._addHeld` | 11 | a new entry written whole, or `got` added to an entry's balance and its keep raised to the larger, unchecked | as above | a balance is what the book credited to the router's account during the route, within that account, below the book's account bound of 2^255 | writes the ledger within its allocation | RouterLedgerTwin, OloRouterLedgerRoutes, the route tests above |
| `OloRouter._takeAndPay` | 15 | the book's `takeAndPay(k, list, params, to)`: its call data hand-encoded, its revert data bubbled, its two returned words read | `IOloBook(book).takeAndPay(...)`: +236 .. +237 a takeAndPay (a one-hop swap or route), +475 two hops, +715 split-merge | the book has code (the constructor); `list` within the calldata (the ABI decoder checked `swap`'s, `_hop` a route's); `to` a clean address (the book's decoder refuses a dirty one); the book returns two words (fewer: a bare revert) | the call data written past the free memory pointer, not allocated; the returned words into the scratch space 0x00 .. 0x3f; revert data copied past the free memory pointer, ending the frame | `testFuzz_junk_after_the_list_changes_nothing`, `test_swap_fill_or_kill` (the book's FokNotFilled bubbled), every swap and route test |
| `OloRouter._take` | 14 | the book's account-mode `take(k, list, params)`, as `_takeAndPay` | `IOloBook(book).take(...)`: no bench row runs a hop from and to the router's account; with it, every route hop +8 (the hop's code moved), and a three-hop route with one such hop +286 (`test_a_hop_from_and_to_the_routers_account`'s gas: about +262 the call, +24 its three hops' move) | as `_takeAndPay` | as `_takeAndPay` | `test_a_hop_from_and_to_the_routers_account` (and `_keeps_within_keep`), `test_the_account_take_bubbles_the_books_revert` |
| `TokenOps.balanceOf` | 5 | `tryRead` of `balanceOf(who)`, in the scratch space: no memory allocated; `who` written with its high bits cleared, as an ABI encoder writes it | `tryRead(token, abi.encodeCall(balanceOf, (who)))`: +510 a sweep, +1,008 an ETH-out swap (two reads) | Yul evaluates `and`'s arguments right to left, so the call runs before `returndatasize` is read | scratch: 0x00 .. 0x3f written (the selector, `who`), the answer's first word into 0x00 | `testFuzz_balanceOf_is_tryRead_under_junk` (any answer: a word or more, short, none, a revert; `who` and the token address dirty), `testFuzz_balanceOf_sends_balanceOf_who`, `testFuzz_address_arguments_are_masked`, `testFuzz_no_code`, `test_unwrap_delivers_only_what_the_takes_added`, `test_sweepToFees` |
| `TokenOps.transfer` | 10 | `transfer(to, amount)` called (`to`'s high bits cleared), then `tryCall`'s rule on its answer: an empty answer passes only from an address with code, any other must be a word or more, the first equal to 1 | `tryCall(token, abi.encodeCall(transfer, (to, amount)))`: +441 a router transfer (an ETH-in swap's), +521 a Broker one (a rescue) | nothing runs between the call and the rule: both are in the block | the call data written past the free memory pointer, not allocated; the answer's first word into 0x00 | `testFuzz_transfer_is_tryCall_under_junk` (any answer, the call data byte for byte, `to` and the token address dirty), `testFuzz_transfer_answers` (each answer that decides), `testFuzz_no_code`, `testFuzz_address_arguments_are_masked`, the ETH-in and sweep tests |
| `TokenOps.transferFrom` | 11 | `transferFrom(from, to, amount)`, as `transfer` | `tryCall` of it: +441 every router swap (the callback's pull), +515 a Broker pull | as `transfer` | as `transfer` | `testFuzz_transferFrom_is_tryCall_under_junk` (`from`, `to` and the token address dirty), `testFuzz_transfer_answers`, `testFuzz_no_code`, every swap and Broker pull test, MockUSDT (no answer) |
| `FixedOwnerClone._owner` | 2 | bytes 45-64 of the running account's code: a clone's owner | the owner in storage: +2,115 a steady place; the code read without assembly (`address(this).code`, bytes 45-64 assembled in a loop): +3,425 an owner check (a steady place), +6,850 a flip, +17,086 a createWith with a flip | a clone's code is CloneFactory's 65 bytes, the owner last; on the implementation the bytes are its own code's and `owner()` reports address(1) instead (no caller passes `onlyOwner`) | scratch: 20 bytes copied to 0x00, the word read and shifted (the 12 junk bytes after them dropped) | `testFuzz_clone_and_owner_under_junk`, `testFuzz_owner_on_the_implementation`, `test_ownerIsFixedInTheClonesCode`, `test_theImplementationIsNoAccount`, every `onlyOwner` test |
| `CloneFactory._cloneOwned` | 6 | an EIP-1167 proxy of `implementation` made with CREATE, the owner in the 20 bytes after its 45 | CREATE from raw init code has no Solidity form; the init code built with `abi.encodePacked` and the block only creating: +163 a Broker clone, +151 a flip clone, +316 a createWith of both | `owner_`'s high bits are shifted out (`shl(0x60, owner_)`) | the 75-byte init code written past the free memory pointer, not allocated | `testFuzz_clone_and_owner_under_junk` (the code byte for byte, made under junk with a dirty owner), `test_ownerIsFixedInTheClonesCode`, the factory tests |
| `Broker._bulk` (the stream's offset) | 1 | `ops.offset`: where a bulk's op stream starts (its end, offset + length, is Solidity's, unchecked below 2^32) | none for the offset (`.offset` has no Solidity form); the stream read through `bytes calldata` slices instead (`bytes32(ops[o:o + 32])`, each bounds-checked), with `_word`: +6,074 a relayed bulk of 64 places, +152 of one, +186 a one-place `runBulk`, +1 on nine `cancel` and `manageBatch` rows (their code moved), Broker +810 B. A third block, the list's slice set from the offset and length Solidity checked (the router's `_hop` list form), would save about 197 an operation and stays out: the length is the stream's, and the core's rule 4 lets no value a caller supplies through a block | the offset within the call data | none: calldata only | as `_word`'s |
| `Broker._word` | 1 | the call data word at offset `p`: `_bulk` reads each field of an operation where it computed it (the header byte, the key, the params word, a batch's amount words, a list's 3-byte length), then takes the fields, advances the offset (unchecked, its bound stated), refuses an operation that runs past the stream's end (BadOps) and takes a take's list as a Solidity slice of `ops` | with the offset block: the slices above | reads 32 bytes from `p`: past the stream's end in an operation cut short, junk there, then BadOps | none: calldata only | `test_aStreamCutShortIsBadOps` (every prefix of a four-op stream), `test_junkAfterTheStreamChangesNothing`, `test_aHeaderOfNoKindIsBadOps`, `test_theStreamIsAsDocumented` (BrokerOpStream); the mutants below |
| `BrokerSigned._recover` | 3 | r, s and v of a 65-byte calldata signature | `bytes32(signature[0:32])`, `bytes32(signature[32:64])`, `uint8(signature[64])`: +77 a relayed bulk | the length checked to be 65 before the block; v the 65th byte alone | none: calldata only | `testFuzz_recover_reads_the_65_bytes_whatever_follows` (junk in the padding and after the call data), `test_recover_refusals` (a short or long signature, the high-s twin, v of 0 or 29, no signer), the relayed bulk tests |
| `Broker._stream` (the data's offset) | 1 | `data.offset`: where a Stream operation's multicall data starts in the call data, for `_walkStream`'s reads (`_word`) | none for the offset (`.offset` has no Solidity form) | the data a Solidity slice of the op stream, within it (`_bulk`'s checks) | none | `test_junkAfterAStreamChangesNothing` (junk past the call data: the same stream to the book, the same orders), the rest of BrokerStream (every op kind, refused ops, the header's words); mutant S4 below |
| `Broker._stream` (the header's zero words) | 2 | in the stream's memory copy, header word `i` set to the bulk's key where it is 0 (`listOpenAndRun`'s new market) | with the next block: the header read from the call data a word at a time, the key in each zero word's place, the copy rebuilt by `bytes.concat`: a streamed bulk +1,046 .. +1,071 (the steady stream rows), FlipStrategy's streamed hosting and cancelling +959 .. +1,055, the other bulk rows −21 .. +63; Broker 19,008 B against 17,989 | `i` below the header's market count, the copy holding the whole header (`_walkStream` refused a stream shorter than its header) | the copy `d`, within its allocation | `test_theBookReadsTheHeaderItsZeroWordsTheBulksKey` (the header as the book's Ops event logs it: the zero word the key, the C as given), `test_aStreamKeepsTheBulksKey`, `test_listOpenAndRunsStreamNamesTheNewMarket`; mutants S1, S2 |
| `Broker._stream` (a header word) | 1 | header word `i` of the copy, for `_authorize` | with the block above | as above | reads the copy within its allocation | `test_aDelegateNeedsEveryHeaderMarket` (a delegate refused on a market the header names, allowed on its own); mutant S3 |
| `Broker.ownerSeries` (the revert) | 1 | a failed call's revert data bubbled whole | none: Solidity re-throws no raw revert data | `ret` the failed delegatecall's return | reads `ret` within its allocation; the frame ends | `test_ownerSeriesIsTheOwnersAndAllOrNothing` (the failing call's BadDelegate, whole); mutant S5 |
| `FlipStrategy._newStream` | 5 | a new stream's header written into the bytes Solidity allocated (the market count byte, one word or two), its length set to the header's | with `_push`: the stream built by `abi.encodePacked` and `bytes.concat`, the buffer passed back through `_streamPair` and `_cancelOne`: hosting three pairs +2,948, ten +11,784 (AUTO the same), cancelling three +2,351, ten +9,818; the leg-by-leg rows −21 .. −112; FlipStrategy 16,274 B against 16,223 | the allocation's room: the header, BULK_MAX ops of at most 25 bytes and a word of slack | `data` within its allocation | `testFuzz_flipStream_is_its_header_and_ops_under_junk` (FlipStreamProbe: one header word or two, up to 64 ops of 1 to 25 bytes, against `abi.encodePacked`, clean and under junk, the memory past it checked), the FlipStrategy stream tests (three, ten and 66 legs hosted and cancelled; the book parses every stream); mutants F1 .. F3 |
| `FlipStrategy._push` | 3 | an op of `len` bytes appended: its word written at the data's end, the length grown by `len` | with `_newStream` | as `_newStream`: a stream run when two more ops would pass BULK_MAX | `data` within its allocation | as `_newStream`; mutants F4, F5 |
| `ViewCall.read` | 13 | `target`'s `selector(a, b, c)` as a static call (each argument a word), its answer's first `n` words into `out`; the call's revert data bubbled, a bare revert on fewer than `n` words | typed calls (`IBroker(brk).delegateOf(...)` and the rest): their return decoders moved via-IR's layout of the whole strategy: every flip +48 (steady and route rows), the owner's cancels +50 .. +482 (one to ten pairs), a relocate +97, an operator's call +4.4k against +3.9k, FlipStrategy 17,334 B against 16,223 | `n` at most 6 (its call sites' literals); FlipStrategy reads the answers raw: the clone is a clone of the factory's pinned BrokerFactory and the book is the book, so a bool is 0 or 1 and an action set below 2^16 | the caller's `out` (0xc0 bytes): the call data in its first 0x64, the answer over it; on a revert the revert data from 0 (the frame ends) | `testFuzz_viewCall_is_the_static_call_under_junk` (any answer, short, none, a revert; the target dirty, junk memory), `testFuzz_viewCall_sends_the_selector_and_three_words` (the selector's word dirty below its 4 bytes), FlipStrategyOperatorsTest (each check: 5 mutants killed); 3 mutants of the block killed (below) |
| `OloFlashUncross._paramsIn` | 1 | a calldata pointer to the `UncrossParams` tuple in the flash callback's `data`: Solidity reads the tuple's offset (`data`'s first word) and slices `data` there, each step bounds-checked; the block names the slice's start; Solidity's accessors read the fields | `abi.decode(data, (UncrossParams))` into memory: +1,037 an uncross on the shipping build (1,325 on the test build). A calldata struct has no Solidity form from a `bytes` argument, only from a parameter | `data` is `uncross`'s own calldata after the selector (the callback runs only for that flash), its tuple head checked on entry, so the head is inside `data`; a dynamic field is bounded by the calldata's end, not `data`'s: past `data` lies only its padding, so a list declared into it reads those zeros where `abi.decode` would revert | none: a pointer only | OloFlashUncrossParams (`testFuzz_paramsIn_is_abi_decode`: any params behind junk words with any tail, against `abi.decode`, clean and under junk memory; `test_aListIntoThePaddingReadsZeros`; `test_anUncrossWhoseListRunsIntoThePaddingIsTheListItNames`), every uncross test |

The router's twelve blocks are private, so no test runs them in a frame it armed; a router call's memory is the router's
own. What the caller controls, the calldata, is held: junk after the hops and after a swap's list, a last hop cut short.
The Broker's two op-stream reads are private too, held the same way through `runBulk`: junk after the stream, and every
prefix of a stream (BrokerOpStream). TokenOps' blocks are held to the library's own Solidity forms, `tryCall` and
`tryRead`, over any answer a token may give.

## Kept in Solidity

Each measured against a block doing the same. Tests hold them as they hold the blocks: PeripheryAsmMemory's
`testFuzz_lock_word_under_junk` and `test_empty_is_the_empty_slice`, BrokerLockWord, the router's lock tests.

| code | in Solidity | against a block |
| --- | --- | --- |
| `TransientLock`'s lock word | `word = _locked`, `_locked = word` | the same bytecode, byte for byte (Broker, FlipStrategy, both factories) |
| `Broker._empty` | `msg.data[0:0]` | the same bytecode |
| `OloRouter`'s payer | `_payer` a `uint256 transient`, written and read in Solidity (an assignment to an `address` transient reads the slot first, to keep the bytes the address does not use: +226 a swap) | the same on every swap, 6 less on a sweep (its lock check needs no mask) |

`tryCall`'s rule on a token's answer is part of TokenOps' `transfer` and `transferFrom` blocks, not a block of its own:
out of line, it costs 19 more on every router swap's pull, 33 on a Broker pull and 27 on a transfer.

## Accepted

Four conflicts are kept as they are: their Solidity forms cost gas, and what the rules guard against is held
otherwise.

**1. The router's ledger** (`_swapRoute`'s allocation, `_keepOrRefund`'s read, `_find`, `_heldBalance`, `_spendHeld`,
`_addHeld`; rules 1 and 3): a loop and arithmetic on amounts in assembly, a hand-laid record read by offset, an
allocation in a block. In Solidity: +291 .. +1,774 every route. The core lets a loop stay in assembly only with a twin, a
differential fuzz and mutants (its rule 5); the ledger has all three:
- **the twin** (test/asm/RouterLedgerTwin.t.sol): the six blocks copied as they are, `test_the_twin_is_the_routers_assembly`
  holding each copy to the router's text, against a reference in plain Solidity, step by step over random routes of up
  to 12 hops and 5 tokens, the ledger's memory full of junk from the start (an entry read before it is written reads
  junk) and a canary right past the allocation;
- **the differential through the shipped router** (test/asm/OloRouterLedgerRoutes.t.sol): random routes of two to four
  hops, the router's account holding a standing balance of every token, each route that runs checked against the
  ledger's laws (the account never ends below where it started, grows by at most the keep, the sender is refunded only
  beyond it, a token no hop left in the account is neither kept nor refunded);
- **mutants**, below.

What a ledger slip could reach is bounded in Solidity, outside the blocks: the payer pays at most amountIn (`charged`),
the recipient gets at least amountOut, each hop spends at most what the ledger says the route holds (HopOverspent), and
the router's account holds only what routes kept, which anyone may sweep to the fee recipient.

| mutant | what it breaks | killed by |
| --- | --- | --- |
| `_find`'s stride 0x60 -> 0x40 | an entry past the first is never found | OloRouterAsm's three-hop route (`test_a_hop_from_and_to_the_routers_account` and its keep twin, `testFuzz_junk_after_the_hops_changes_nothing`), OloRouterLedgerRoutes |
| `_spendHeld` drops the debit | a spent balance is refunded again | OloRouterLedgerRoutes, the three-hop route, and the route tests (`test_route_refunds_the_leftover_beyond_keep`, `test_route_split_then_merge`, the ETH routes) |
| `_addHeld` keeps the smaller keep | the router keeps less than the route signed, refunding the rest | OloRouterLedgerRoutes alone |
| `_addHeld` overwrites a balance instead of adding to it | an entry's earlier credit is lost to the router's account | OloRouterLedgerRoutes, `test_route_split_then_merge` |
| the allocation halved | the next take's call data overwrites ledger entries | OloRouterLedgerRoutes alone |
| `_keepOrRefund` reads the balance as the keep | nothing is refunded | OloRouterLedgerRoutes, the three-hop route, the route tests |
| `_heldBalance` reads the keep as the balance | a hop's available amount misread | OloRouterLedgerRoutes, OloRouterAsm, the route tests |

7 of 7 killed (the text pin, which every one of them also fails, aside); three, `_find`'s stride, the keep's maximum and
the allocation's size, only by the ledger's own tests (OloRouterLedgerRoutes, the three-hop route). The same six mutations made to the twin's copy (all but the allocation's)
are each killed by its differential, `testFuzz_ledger_twin_against_its_reference`.

**2. `_takeAndPay` and `_take`, 3. TokenOps' `transfer` and `transferFrom`, 4. `CloneFactory._cloneOwned`** (rule 3):
each writes its call data (or init code) past the free memory pointer without allocating it, makes the call, and
returns to Solidity. Solidity's memory-safe rules allow such temporary use; the core allows it only in a block that
ends the frame. The bytes are written and used inside one block, nothing below the free memory pointer is touched, and
no code reads them after the call (Uniswap v4's `CurrencyLibrary` writes its transfer's call data the same way).
Each is held: the router's by the calldata-junk, revert and account-hop tests, TokenOps' by the differential against
`tryCall` under junk memory, the clone's byte for byte under junk. In Solidity: +236 a takeAndPay and about +262 a take,
+441 .. +521 a transfer or pull, +151 .. +163 a clone.

The blocks that keep every rule: the router's hops pointer and its two `_hop` leaves, `TokenOps.balanceOf`,
`FixedOwnerClone._owner`, `BrokerSigned._recover`, the op stream's two reads, `OloFlashUncross._paramsIn` and
`ViewCall.read`, and the Stream's six: `Broker._stream`'s three, `ownerSeries`' revert, `FlipStrategy._newStream` and
`_push`.

## ViewCall: mutants

| mutant | what it breaks | killed by |
| --- | --- | --- |
| no check that the answer holds `n` words | a short answer read as zeros and what was left of the call data | `testFuzz_viewCall_is_the_static_call_under_junk` |
| a bare revert for the call's revert | the callee's reason lost | `testFuzz_viewCall_is_the_static_call_under_junk` |
| the selector written after `a` | its word's low bytes over `a`'s first 28 bytes | `testFuzz_viewCall_sends_the_selector_and_three_words` |

3 of 3 killed. FlipStrategy's checks on what it reads (the operator's seat, its expiry, its actions and its market, the
clone's pause, the strategy's own seat and its expiry): 7 of 7 killed by FlipStrategyOperatorsTest.

## The op stream's reads: mutants

| mutant | what it breaks | killed by |
| --- | --- | --- |
| no check that an operation ends within the stream (`ptr > end`) | an operation cut short runs on what follows the stream | `test_aStreamCutShortIsBadOps` (TickOutOfRange from the junk), `test_junkAfterTheStreamChangesNothing` |
| `k == 0` for `k \| key == 0` | `listOpenAndRun`'s operations that name the key 0 are refused | `test_listOpenAndRunUsesTheNewKey`, the listing bulk tests |
| no kind check | a header of no kind panics (0x21) instead of BadOps | `test_aHeaderOfNoKindIsBadOps` |
| a list's length in 2 bytes (`>> 240`) | a take's list misread | `test_theStreamIsAsDocumented`, `test_junkAfterTheStreamChangesNothing`, the bulk take tests |
| SAME_KEY read below 0x81 | a place on the key before reads its params as a key | every bulk of two operations on one key, the relayed bulk tests |
| the list's offset in the stream one byte on (`ptr + 4 - start`) | the book takes the list shifted | `test_theStreamIsAsDocumented` (BadTakeList), `test_aStreamCutShortIsBadOps`, `test_junkAfterTheStreamChangesNothing`, the bulk take tests |

6 of 6 killed.

## The Stream's blocks: mutants

The Broker's held through its entries (its source is the shipping build's), FlipStrategy's by the probe
and the strategy's streams.

| mutant | what it breaks | killed by |
| --- | --- | --- |
| S1: a header word filled one byte early (`d + 32 + 32i`) | the key written over the count byte and the word's first 31 bytes: no market | `test_theBookReadsTheHeaderItsZeroWordsTheBulksKey`, `test_aStreamKeepsTheBulksKey`, `test_listOpenAndRunsStreamNamesTheNewMarket` (UnknownMarket) |
| S2: every header word filled, zero or not | a C word replaced by the key: a cancel's market lost | `test_junkAfterAStreamChangesNothing`, `test_aDelegateNeedsEveryHeaderMarket`, the stream, take and claim tests, an operator's hosting (12 tests) |
| S3: a header word read one byte early | a delegate authorized on a word that is no market | `test_aDelegateNeedsEveryHeaderMarket` (MarketDenied for its own market) |
| S4: the data's offset one byte on | the walk reads the header's count from the first word | `test_junkAfterAStreamChangesNothing` and every stream test (BadStreamOp; 12 tests) |
| S5: a bare revert for a failed call | the call's reason lost | `test_ownerSeriesIsTheOwnersAndAllOrNothing` |
| F1: no count byte | the book reads a header of 0 markets | `testFuzz_flipStream_is_its_header_and_ops_under_junk`, the strategy's streams (7 tests, BadStreamOp) |
| F2: no second header word | the current version's C left 0: a cancel of a pair moved there finds no market | `testFuzz_flipStream_is_its_header_and_ops_under_junk`, `test_threePairsAreCancelledAsOneStream` (UnknownMarket) |
| F3: the length one past the header | every op one byte on | the probe, the strategy's streams (7 tests) |
| F4: the length not grown | each op over the last, a stream of none | the probe, the strategy's streams (7 tests) |
| F5: an op written one byte early | over the last byte of the op before | the probe, the strategy's streams (7 tests) |

10 of 10 killed (BrokerStream, BrokerOpStream, BrokerBulk, PeripheryAsmMemory, FlipStrategy and FlipStrategyOperators
run against each, the shipping build rebuilt; the Broker's source restored and its bytecode checked after).

## Running the checks

```
script/build.sh && forge test                                              # everything, on the shipped bytecode
forge test --match-path 'test/asm/*'                                       # the blocks' own tests
forge test --isolate --match-contract GasBench -vv | grep 'GAS rc_'        # the bench, before and after a change
```
