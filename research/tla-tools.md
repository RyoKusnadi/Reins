# TLA+ tools for step 3

- The model checker is TLC, inside one file: `tla2tools.jar`. It runs from the command line, with no editor needed: `java -cp tla2tools.jar tlc2.TLC Model.tla`.
- Release `v1.8.0` on GitHub is a rolling pre-release, rebuilt from every commit to master. Pin the build by its checksum. Source: https://www.github.com/tlaplus/tlaplus/releases
- TLC can write the broken path as JSON with `-dumpTrace json <file>`. That's one trace per run, which is all we need. JSON doesn't cover multiple traces; `-dumpTrace tla` does. Sources: https://groups.google.com/g/tlaplus/c/MnL6BzI1H-I/m/YYkhjI11CAAJ, https://www.philipzucker.com/tla_traces/
- `-continue` and `-dumpTrace` didn't work together in 2023. Don't use `-continue`. Source: https://groups.google.com/g/tlaplus/c/TAIX8NdLZHQ
- TLC needs Java 11 or later. Homebrew has `openjdk@25` as a formula. It's keg-only, so call it by its full path, `/opt/homebrew/opt/openjdk@25/bin/java`, and nothing else on the Mac changes. Source: https://formulae.brew.sh/formula/openjdk@25
- Homebrew has no `tlaplus` formula, so download the jar from the GitHub release.
- TLC writes a `states/` folder where it runs. `-metadir <tmp>` keeps it out of the job copy.
- The checker exits non-zero when a rule breaks. Use that exit code in checks.
