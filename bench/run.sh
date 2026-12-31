#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")"
export MIX_ENV=dev

mix deps.get
mix compile --warnings-as-errors

dir=$(mktemp -d results/run-XXXXXXXX)
echo "Writing rounds to $dir"
for round in 1 2 3; do
  mix run --no-start -e 'Bench.run(hd(System.argv()))' "$dir/round-$round.tsv"
done

mix run --no-start results/median.exs "$dir"
