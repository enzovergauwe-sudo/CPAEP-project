#!/usr/bin/env bash
#-----------------------------
# Coverage flow for the flex accelerator (Questasim)
#
# Usage (from the repository root, after `source ./questa_setup.sh`):
#   ./scripts/coverage.sh
#
# Three stages, to show how coverage grows as tests are added:
#   stage 1: the 6 project workloads              (+cases=6)
#   stage 2: + the 7 corner cases                 (all fixed cases)
#   stage 3: + 160 random sizes (4 seeds x 40)    (merged with stage 2)
#
# Output in cov/ (git-ignored):
#   stageN.ucdb, stageN.txt  coverage database and summary per stage
#   html/                    browsable HTML report of stage 3
#-----------------------------
set -euo pipefail
cd "$(dirname "$0")/.."

OUT=cov
DUT=/tb_flex_accelerator/i_dut
mkdir -p "$OUT"

# Compile with statement, branch, condition, expression, FSM and toggle coverage
vlib "$OUT/work" > /dev/null
vlog -work "$OUT/work" +cover=bcesft -sv -f flists/tb_flex_accelerator.flist +incdir+. > "$OUT/compile.log"

# Run one simulation and save its coverage database: run <name> <plusargs...>
run() {
  local name=$1; shift
  vsim -c -coverage -lib "$OUT/work" tb_flex_accelerator "$@" \
       -do "coverage save -onexit $OUT/$name.ucdb; run -all; quit -f" > "$OUT/$name.log"
  grep -q "cases passed" "$OUT/$name.log" || { echo "FAILED: $name (see $OUT/$name.log)"; exit 1; }
  echo "ran $name"
}

run stage1 +cases=6
run stage2
for seed in 1 3 7 42; do run "rand_$seed" +random=40 +seed=$seed; done
vcover merge -out "$OUT/stage3.ucdb" "$OUT/stage2.ucdb" "$OUT"/rand_*.ucdb > /dev/null

# Summary per stage (DUT only, testbench and memories excluded)
for st in 1 2 3; do
  vcover report -instance=$DUT -recursive "$OUT/stage$st.ucdb" 2> /dev/null > "$OUT/stage$st.txt"
  echo "== stage $st"
  grep -E "Branches|Conditions|Expressions|FSM|Statements|Toggles" "$OUT/stage$st.txt"
done

# HTML report of the final stage (open cov/html/index.html in a browser)
vcover report -html -htmldir "$OUT/html" -details "$OUT/stage3.ucdb" > /dev/null 2>&1
echo "HTML report: $OUT/html/index.html"
