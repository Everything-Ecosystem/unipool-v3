# The contracts and the deploy scripts build with the production settings of foundry.toml: solc 0.8.38 through the
# IR pipeline, 10,000 optimizer runs. The tests build with legacy codegen (`[profile.ci]`): through the IR pipeline
# they take hours and tens of GB of memory.

# show all recipes
default:
    just --list

# install the dependencies (soldeer)
install:
    forge soldeer install

# build the contracts and the deploy scripts with the production settings
build:
    forge build --skip test

# build the tests, with legacy codegen
build-tests:
    FOUNDRY_PROFILE=ci forge build

# slow-tests.txt names the tests of 7 s and more each, one name pattern a line: run with the others, they take the
# run past 46 GB of memory.
#
# run the fast tests: no fork, fuzz or invariant test, and none slow-tests.txt names (args are forwarded to `forge test`)
test *args:
    FOUNDRY_PROFILE=ci forge test --no-match-test "(FFI|Fork|Fuzz|invariant|$(paste -s -d '|' slow-tests.txt))" --no-match-contract "(Fork|Upgrade|Deploy)" {{ args }}
