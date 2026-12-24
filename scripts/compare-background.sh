#!/usr/bin/env bash
# Linux, after swift test. Never rebuild a device binary for this comparison.
set -euo pipefail
out="$1"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
base=bf90000c049f9338ac16b46c234a748bc0258b7f
mkdir -p "$out" "$work/base" "$work/28" "$work/30"
git -c safe.directory="$PWD" archive "$base" Package.swift Sources Tests | tar -xf - -C "$work/base"
swift build -j 2 --package-path "$work/base" --target CarGaugeCore
bash scripts/test-upgrade28.sh "$work/base"
for revision in 28 30; do
    args=()
    if [[ "$revision" == 28 ]]; then args=("$work/base"); fi
    echo "ms,initial_c,coolant_requests,optional_requests,coolant,idle_rpm,idle_spread,stft,ltft,map,intake,o2_1,o2_2,load,adapter_v,ecu_v,idle_fuel,warmup,p95_s,max_s,fuel_s,distance_s,litres,commands" > "$out/$revision.csv"
    TRACE_DIRECTORY="$work/$revision" bash scripts/replay-background.sh "${args[@]}" >> "$out/$revision.csv"
    cat "$out/$revision.csv"
done
diff -qr "$work/28" "$work/30"
awk -F, '
  FNR==1 { next }
  NR==FNR { rows[FNR]=$0; next }
  {
    split(rows[FNR], old, ",")
    if ($1!=old[1] || $2!=old[2] || $3!=old[3]) exit 1
    for(i=19;i<=23;i++) if ($i!=old[i]) exit 1
    if ($16!=0 || ($2>=40 && $18!=0)) exit 1
    if ($1<=240 && $2!=57) {
      for(i=5;i<=17;i++) if(i!=16 && $i<1) exit 1
      if ($2==35 && $18!=1) exit 1
    }
    if ($2==57 && ($12!=0 || $13==0)) exit 1
    if ($1==410 && $4!=0) exit 1
  }
  END { if (FNR!=8 || length(rows)!=7) exit 1 }
' "$out/28.csv" "$out/30.csv"
echo 'PASS identical primary and regular PID timelines, frame times and fuel estimates on seven replays'
