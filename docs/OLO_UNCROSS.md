# OloFlashUncross

`OloFlashUncross` uncrosses one pair of one OloBook: a cross inside one market, or a cross between two markets listed for the same base and quote (another fee, spacing, minQuote or proprietary bit, so another id and key). The caller names the two takes. The contract flashes the first take's input, runs both takes on its own accounts, and the book debits that account by the flashed amount when the callback returns. What the takes earned is withdrawn to `recipient` in the same transaction. The caller brings no tokens.

This is not an AMM integration. There is no adapter address, no pool, and no second venue. A route that leaves this book is `OloRouter`.

The core is the submodule `lib/v1-core` (limitorder-org/v1-core) at **8ae05c4** (`09735c6b` is that commit's tree). `flash` is `IOloBookExt.flash`, selector `0xf740f328`, implemented on the extension and reached by the book's fallback. The book this contract stores is the OloBook the caller flashes: the callback's `msg.sender` is that address. The book opens one flash at a time and keeps a flash's token in while its callback runs: an `uncross` called from inside another contract's flash callback reverts `FlashLocked`, and so does a withdrawal of the flashed token there.

Nothing here is a deployment. `script/build.sh` builds the artifacts; it does not broadcast.

## Retired from the deploy: an uncross is the book's multicall

The book's `multicall` runs takes (TAKE, 0x07, ahead of any other op; v1-core 8ae05c4) and settles one net amount a
token, so an uncross needs no flash and no contract of its own: the caller sends `multicall(WALLET, data)`, `data` the
header (one market word, or two for a cross between two listings of the pair) and two TAKE ops of opposite sides, the
buy of the cheaper side's asks and the sell into the dearer side's bids, each over its own list. The takes' flows net:
the base bought pays the base sold, and the net gain is paid to the caller's wallet. A net loss would be pulled from the
wallet, so the caller bounds it as with any take (the lists' entries and ticks, FOK and `maxLeft`), or sends from an
address with no allowance to the book, where a shortfall reverts. Measured with the same cross as `GasBenchUncross`
(receipt gas): 78,940 for the multicall against 106,660 for `uncross` in the steady state, 96,040 against 157,960 the
first time.

`script/DeployOlo.s.sol` therefore deploys no OloFlashUncross: `UNCROSS=1` is refused (`UNCROSS_RETIRED`), and a
deployment record that names one keeps it as recorded. The source, its tests and its artifact stay.

## Selectors

Pinned for the SDK. The JSON is `docs/abi/OloFlashUncross.abi.json`; `script/check-artifacts.py` checks it against the build.

| Call | Selector |
| --- | --- |
| `uncross((address,uint256,address,uint256,address,uint256,(uint256,uint256,bytes),(uint256,uint256,bytes)))` | `0x03ca9cb2` |
| `oloFlashCallback(address,uint256,bytes)` | `0x45ece9da` |
| `book()` | `0x05a8da72` |
| `sweepToFees(address)` | `0xd66951fd` (sorts after `uncross` and the callback in the dispatcher) |
| book's `flash(address,uint256,bytes)` (the adapter calls this; a user does not) | `0xf740f328` |

`uncross` calldata is `0x03ca9cb2` plus the ABI encoding of one `UncrossParams` tuple. `first` and `second` are dynamic because each `list` is `bytes`, so the head is eight 32-byte words (the six static fields, then the offset of `first`, then the offset of `second`) and each leg is `c`, `params`, then the offset and the bytes of `list`. Encode it with the ABI above. Do not pack it by hand.

## The call

```solidity
struct Leg {
    uint256 c;       // C of the version whose orders `list` names
    uint256 params;  // take params, bits 206-255 zero
    bytes list;      // the take list
}

struct UncrossParams {
    address token;        // flashed, and the first leg's input
    uint256 amount;       // the credit, 1 .. 2^255-1
    address profitToken;  // the market's base or its quote
    uint256 minProfit;    // least gained of profitToken
    address recipient;    // not 0, not this contract, not the book
    uint256 deadline;
    Leg first;            // spends token
    Leg second;           // the other side, same base and quote
}

function uncross(UncrossParams calldata p) external returns (uint256 profit);
function oloFlashCallback(address token, uint256 amount, bytes calldata data) external;
function book() external view returns (address);
function sweepToFees(address token) external returns (uint256 account, uint256 wallet);
```

| Field | Rule |
| --- | --- |
| `token` | The first leg's input: the quote when that leg buys base, the base when it sells |
| `amount` | 1 to 2^255 - 1 (the book's account bound: `AmountOverflow` past it); 0 reverts `ZeroAmount` |
| `profitToken` | The pair's base or its quote (`BadLeg` otherwise) |
| `minProfit` | `NotProfit` when the net of `profitToken` is below it, or when neither token gained |
| `recipient` | Receives every positive net of both tokens; not zero, this contract or the book (`BadRecipient`) |
| `deadline` | `Expired` once `block.timestamp` is past it |
| `first`, `second` | One pair (the same base and quote ids, market ids not 0), the two one market (their versions may differ) or two markets of the pair, and opposite `buyBase` bits (`BadLeg` otherwise) |

`uncross` is the call a user sends. `oloFlashCallback` is the book's, and reverts unless it is the callback of the flash this contract just started (`NotBook`, `BadCallback`). `profit` is what `recipient` received of `profitToken`. The contract counts what the two takes earned from the amounts each take returns, the amounts the book moves on its accounts; it reads no balance around the flash. The flash's `data` is the `uncross` call's own parameters, which the book passes back to the callback as given. Both tokens' positive nets from the call are paid to `recipient`; a balance the contract already held is neither spent nor paid by `uncross`. Anyone sweeps that leftover to the book's fee recipient with `sweepToFees`. The contract keeps the two nets in one word, 128 bits each, so a net of either token of 2^128 wei or more reverts the whole call (`AmountOverflow`, this contract's: the book's accounts hold up to 2^255 - 1). Only a token whose supply passes 2^128 wei (3.4e38) can reach it.

`params` is the take word the router uses: buyBase at bit 0, amount at bits 1-112 (0 means this operation's whole balance of the input, and the mode is then quote for a buy and base for a sell), mode at 113-120 (`QUOTE` `0x02`, `FOK` `0x80`; `WALLET` and any other mode bit are refused), maxLeft at 121-197. Bits 198-205 are unused by the book's `take` and any of them set reverts `BadLeg`. Bits 206-255 must be zero; the contract writes the version's tag there. A leg's word is not looked up: the book derives every order's slot from the full C, so a word no listing has (the pair's ids under another market id, or a proprietary bit the market was not listed with) finds no order. Its take fills nothing, or, with a proprietary bit, the book refuses it (`NotAdmitted`), and the uncross reverts with nothing moved. The two legs share the base and quote ids: one market (two versions of it are allowed) or two listings of the pair, each take running under its own market's key at the version its `c` names. A proprietary leg's take asks that market's policy about this contract (`NotAdmitted` otherwise, reverting the whole flash). Their buyBase bits differ.

The amount is quote wei in quote mode and base wei otherwise. Only a quote-mode buy and a base-mode sell name the input, and only those are refused before the take when the amount exceeds this operation's balance of it. A base-mode buy of 1,000,000 base at tick `T - 1000` pays 999,050 quote. A quote-mode sell whose budget is 1,009,949 quote spends base, not 1,009,949 of it. `Overspent` after the take is that input. A balance already held is still not spent.

## What the book does

1. `flash` checks the lock, that `token` is registered, that `amount` is in `1 .. 2^255-1`, and that the caller has code.
2. It credits the caller's account by `amount`. It does not check that the book holds the tokens: the credit can be spent inside the book, and a withdrawal of more than the book holds fails.
3. It calls `oloFlashCallback(token, amount, data)` with the lock open. The two takes run here, on this contract's accounts, at the version each leg's C names.
4. It debits the account by `amount`. Less than `amount` reverts `InsufficientBalance`, the takes with it. A token transferred to the book in the callback credits no account and does not repay.
5. It logs `Flash`.

A take that does not restore `amount`, a fill-or-kill that is not met, a `minProfit` that is not met, or a call that earns neither token reverts the whole flash. Makers' orders are as they were.

A fee of 1,000,000 ppm settles no taker sell that fills (`SellBelowFee`). The contract does not price the legs; the book does, including its rounding. `minProfit` is checked on the balances after that.

A batch sub-order's side is its own bit: params bits 136-139, stored at bits 246-249, 1 a bid. Params bit 3 is `BadBatch`. A take skips a sub-order on the taker's own side and fills the others the list names. `marketIdGivenListingWord` / `OloListings.marketIdOf` is how a list finds the market from the parameters it was listed with, including the proprietary bit and the fee at the listing.

## Build and tests

```shell
script/build.sh
forge test --match-contract OloFlashUncross -vv
```

`build.sh` builds `OloFlashUncross` in its own hirun compilation (20,000 runs), apart from the router; the README's table has its size and hash. The tests deploy that artifact (`Artifacts.UNCROSS_ART`, refused when a source it was built from has changed since), as the router's and the Broker's tests deploy theirs, so the gas test measures the bytecode that ships. In it (`GasBenchUncross`, receipt gas) a steady uncross of one ask and one bid costs 100,679 gas (28 of them the nets' bound), against 108,961 for the same two takes sent to the book directly as two transactions.

The callback reads `uncross`'s params where they lie in calldata (`_paramsIn`), instead of `abi.decode` copying them into memory, which costs 1,037 more an uncross on the shipping build. Solidity makes a calldata struct only from a parameter and the callback's is `bytes`, so one assembly line names where the tuple starts. Solidity reads the tuple's offset and slices `data` from it, each step bounds-checked, and reads every field with its own accessors; the block touches no memory and does no arithmetic, as the core's rules for assembly ask (lib/v1-core/docs/ASSEMBLY.md). It relies on `data` being `uncross`'s own calldata after the selector, whose tuple head Solidity checked on entry. A list is bounded by the callback's calldata, not by `data`: a list declared past `data`'s end into its padding (fewer than 32 zero bytes) reads those zeros where `abi.decode` would revert, and the book takes it as it would that list from any taker. `OloFlashUncrossParams` holds the read to `abi.decode` of the same bytes (a differential fuzz, the tuple moved behind junk words and before a junk tail, under junk memory and a misaligned free memory pointer) and pins the padding case; checking each list's bounds in `uncross` instead would cost 601 an uncross.

## What this contract will not do

- It will not uncross two pairs. Two listings of the same base and quote (another fee, spacing, minQuote or proprietary bit) are two markets a single uncross may span, one leg on each; a leg on another pair is `BadLeg`. Two versions of one market are one market: each leg's `c` is that version, and the take fills the orders that version holds.
- It will not call an AMM, a second book, or Broker. There is no address for one.
- It does not pass its caller to a proprietary market's policy. The book asks the policy about this contract, the taker of both legs, and anyone may call `uncross`: a policy that admits it admits every uncross, whoever calls it. A market for its members alone leaves it out.
- It will not settle a leg through its wallet. `WALLET` and any mode bit other than `QUOTE` and `FOK` are `BadLeg`. Bits 198-205 and 206-255 set on input are `BadLeg`.
- An amount of 0 is this operation's whole input, and only for a quote-mode buy or a base-mode sell. A base-mode buy and a quote-mode sell of amount 0 are `BadLeg`.
- It will not spend or pay a balance it already held. `Overspent` is the input token a take paid above this operation's own balance. Parking quote does not fund a base-mode buy or a quote-mode buy whose amount exceeds the flash. Parking base does not fund a base-mode sell or a quote-mode sell that would spend it.
- `oloFlashCallback` is the book's. A user call, a foreign flash, and a re-entered `uncross` or `sweepToFees` from a token transfer do not run the legs: `uncross` holds its lock until the profit is withdrawn to the recipient, so a token's hook in that withdrawal cannot start another uncross or a sweep (`Locked`).
- The contract has no owner and no admin entry. `sweepToFees(token)` is anyone's call and sends this contract's book account and wallet balance of `token` (0: native ETH) to the book's fee recipient, never during an uncross. It is not how profit is paid: an uncross leaves nothing here; a sweep only collects what was sent here outside one.
