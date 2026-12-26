#!/usr/bin/env bash
# Finds how much speed you give up at lower power caps (lower power = less heat = slower, quieter fan).
#   tools/power-sweep.sh                 # caps: 100 120 140 170
#   tools/power-sweep.sh 90 110 130      # your own list, in watts
# Stops the llama service during the run (the benchmark needs the VRAM) and restores everything afterwards.
source "$(dirname "$0")/../lib.sh"
require_user

caps=("$@"); ((${#caps[@]})) || caps=(100 120 140 170)
bench="$LLAMA_DIR/build/bin/llama-bench"
[[ -x "$bench" ]] || die "$bench missing; run ./20-build-llama.sh"
[[ -s "$MODEL_PATH" ]] || die "Model not found at $MODEL_PATH"
have mi25-power-cap || sudo install -m 0755 "$ROOT_DIR/tools/mi25-power-cap" /usr/local/bin/mi25-power-cap

restore() {
  sudo mi25-power-cap "$POWER_CAP_WATTS" >/dev/null 2>&1 || true
  sudo systemctl start "$SERVICE_NAME" 2>/dev/null || true
}
trap restore EXIT

hot() { # hottest temp seen on the card, °C
  local m=0 v f
  for f in /sys/class/drm/card*/device/hwmon/hwmon*/temp*_input; do
    [[ -r "$f" ]] || continue
    v=$(($(cat "$f" 2>/dev/null || echo 0) / 1000)); ((v > m)) && m=$v
  done
  echo "$m"
}

sudo systemctl stop "$SERVICE_NAME" 2>/dev/null || true
sleep 3
printf '%-8s %-14s %-14s %s\n' "cap(W)" "prefill t/s" "decode t/s" "peak temp(°C)"
for w in "${caps[@]}"; do
  sudo mi25-power-cap "$w" >/dev/null || die "could not set ${w} W"
  peak=0; (while :; do t=$(hot); echo "$t" >"${TMPDIR:-/tmp}/mi25-peak.$$"; sleep 1; done) & sampler=$!
  maxt=0
  out="$("$bench" -m "$MODEL_PATH" -ngl 99 -fa 1 -p 512 -n 128 -r 2 2>/dev/null || true)"
  kill "$sampler" 2>/dev/null; wait "$sampler" 2>/dev/null || true
  maxt="$(cat "${TMPDIR:-/tmp}/mi25-peak.$$" 2>/dev/null || echo "?")"; rm -f "${TMPDIR:-/tmp}/mi25-peak.$$"
  pp="$(awk -F'|' '/pp512/ {gsub(/ /,"",$(NF-1)); print $(NF-1)}' <<<"$out" | tail -n1)"
  tg="$(awk -F'|' '/tg128/ {gsub(/ /,"",$(NF-1)); print $(NF-1)}' <<<"$out" | tail -n1)"
  printf '%-8s %-14s %-14s %s\n' "$w" "${pp:-?}" "${tg:-?}" "${maxt}"
  sleep 20   # let it cool a little between runs
done
echo
echo "Pick the lowest cap where decode t/s is still close to the top. Then set POWER_CAP_WATTS in config.local.env"
echo "and run ./50-power-limit.sh. The last sampled temperature is a rough peak, not a thermal test."
