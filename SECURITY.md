# Security policy

Report a vulnerability privately. Never open a public issue, discussion or pull request for one: no one can upgrade the
deployed contracts, so a vulnerability made public before users can act puts their funds at risk.

- **GitHub:** "Report a vulnerability" on this repository's Security tab.
- **Email:** <contact@limitorder.org>.

## What to include

- The contract, with the network and address, or the commit.
- The root cause, and what an attacker can do with it.
- How to reproduce it, best as a Foundry test that shows the loss.

Test on a local chain or a local fork only, never against the deployed contracts or funds that are not yours.

The deployed contracts and their addresses are on
[Supported networks](https://docs.limitorder.org/resources/supported-networks).
