# UniPool v3

This repository is the official mirror of the UniPool V3 protocol's source code. The documentation of the protocol is
at [everything.inc/docs/v3](https://everything.inc/docs/v3/).

The smart contracts of Everything V3: swaps, lending, borrowing and leveraged trades on one pool laid out on a grid of
ticks. Each pair of tokens is one contract, `UniPoolPair`, created by `UniPoolFactory`.

| Folder    | What it holds                                             |
| --------- | --------------------------------------------------------- |
| `src/`    | the contracts                                             |
| `test/`   | their tests (Foundry)                                     |
| `script/` | the deploy scripts, and the pair configurations they read |

## Build

The build needs [Foundry](https://getfoundry.sh) and [`just`](https://github.com/casey/just). The deployed contracts
were built with forge 1.7.1 and solc 0.8.38, which forge installs by itself.

```bash
just install      # the dependencies, at the versions soldeer.lock pins
just build        # the contracts and the deploy scripts, with the production settings
```

`foundry.toml` holds the production settings: solc 0.8.38 through the IR pipeline, 10,000 optimizer runs, EVM version
cancun.

## Test

```bash
just test         # the fast tests: no fork, fuzz or invariant test, and none slow-tests.txt names
```

The tests build with legacy codegen (`[profile.ci]` in `foundry.toml`): through the IR pipeline they take hours and
tens of GB of memory. With legacy codegen, building every test takes about a quarter of an hour and 23 GB of memory;
the fast tests then run in about ten minutes and 8 GB. `slow-tests.txt` names the tests of 7 s and more each, which
`just test` leaves out: run with the others, they take the run past 46 GB of memory. Arguments go to `forge test`
(`just test --match-path 'test/unit/*'`). The fork tests read the RPC URL of their chain from the environment
(`.env.example`).

`test/human-spec` holds the tests of the protocol's rules as a user reads them, one rule a sentence, each with the
cases that hold it; `test/unit` and `test/integration` test the mechanisms, `test/matrix` runs suites on other curves
and tick tiers when `UNIPOOL_V3_MATRIX_PRESET` names one, and `test/gas` measures.

## Versions

Each commit of `main` is one version of the contracts, tagged `unipool-v<version>`. This repository is published
from the one the contracts are developed in, a version at a time: a change made here is overwritten by the next
version, so pull requests are not merged here.

## Security

Report a vulnerability to security@ra2.tech, not in a public issue.

## Licence

Each file is under the licence its SPDX header names. `LICENSE` is the Business Source License 1.1 with its parameters,
for the files whose header is `BUSL-1.1`; `LICENSES/` holds the texts of the other licences: MIT, GPL-2.0-or-later and
GPL-3.0-or-later.
