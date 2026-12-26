#!/usr/bin/env bash
# Gives Hermes what it needs to do real work unattended: Python document/data libraries, a working folder, a self-test,
# and a runner for ready-made task prompts.
#
#   ./62-agent-toolkit.sh [install]     install packages, create ~/hermes-work, copy the prompts
#   ./62-agent-toolkit.sh selftest      ask Hermes to build a .docx with its terminal tool and check that it exists
#   ./62-agent-toolkit.sh decade 1970   run the Top-1000 task for the 1970s (also 1980, 1990)
#   add --yolo to selftest/decade to let THIS run execute flagged commands without a human (see Part 15 of the README)
source "$(dirname "$0")/lib.sh"
require_user
export PATH="$HOME/.local/bin:$PATH"
WORK="$HOME/hermes-work"
YOLO=0; ARGS=()
for a in "$@"; do [[ "$a" == --yolo ]] && YOLO=1 || ARGS+=("$a"); done
set -- "${ARGS[@]}"
hermes_run() { # hermes_run <timeout-seconds> <prompt>   (one process; YOLO only for this process when asked)
  if ((YOLO)); then HERMES_YOLO_MODE=1 timeout "$1" hermes -z "$2" </dev/null 2>&1
  else timeout "$1" hermes -z "$2" </dev/null 2>&1; fi
}
blocked_hint() { # blocked_hint <log-or-text>
  if grep -qiE 'unattended|approval|denied|blocked' <<<"$1"; then
    warn "Hermes reported a blocked or denied command. One-shot runs have nobody to approve it (approvals.single_query_mode defaults to deny)."
    echo "     Re-run with --yolo for this run only, or: hermes config set approvals.single_query_mode approve"
  fi
}

do_install() {
  require_arch
  local pkg missing=()
  log "Installing Python libraries and tools (pacman)"
  for pkg in python-docx python-openpyxl python-requests python-beautifulsoup4 python-lxml python-pandas pandoc-cli; do
    sudo pacman -S --needed --noconfirm "$pkg" >/dev/null 2>&1 && ok "$pkg" || { warn "$pkg not installed"; missing+=("$pkg"); }
  done
  ((${#missing[@]})) && warn "Missing: ${missing[*]} (a different name or the AUR; check 'pacman -Ss ${missing[0]#python-}')"
  local out
  out="$(python3 -c 'import docx, openpyxl, requests, bs4, lxml, pandas; print("python imports ok")' 2>&1 || true)"
  if [[ "$out" == *"imports ok"* ]]; then ok "$out"; else warn "python import check failed: $out"; fi

  mkdir -p "$WORK/prompts"; cp "$ROOT_DIR"/prompts/*.md "$WORK/prompts/"
  ok "Working folder: $WORK  (prompts copied to $WORK/prompts)"
  cat <<EOT

Make sure Hermes has the tools switched on. Run:   hermes tools
Enable at least: terminal (shell), file, web, and code execution if listed; then restart the gateway if you use one:
    hermes gateway restart
Then run:   ./62-agent-toolkit.sh selftest
EOT
}

do_selftest() {
  have hermes || die "hermes not found"
  mkdir -p "$WORK"; rm -f "$WORK/selftest.docx"
  log "Asking Hermes to create $WORK/selftest.docx with python-docx (up to 10 minutes)"
  local out; out="$(hermes_run 600 "Using your terminal tool and Python's python-docx library, create the file $WORK/selftest.docx containing three paragraphs: 'alpha', 'beta', 'gamma'. Then reply with the single word DONE." || true)"
  local got; got="$(python3 -c "import docx,sys; print(' '.join(p.text for p in docx.Document('$WORK/selftest.docx').paragraphs))" 2>&1 || true)"
  if [[ "$got" == *alpha*beta*gamma* ]]; then ok "Hermes can run code and write files: selftest.docx contains '$got'"
  else
    warn "selftest.docx missing or wrong: $(tail -n1 <<<"$got" | cut -c1-120)"; blocked_hint "$out"
    echo "     Likely causes: terminal/file toolsets are off (run 'hermes tools'), the model is too weak to call tools (try ./35-switch-model.sh gpt-oss-20b), or python-docx is missing."
    return 1
  fi
}

do_decade() {
  local start="${1:-}" end label prompt dir
  [[ "$start" =~ ^(1970|1980|1990)$ ]] || die "usage: ./62-agent-toolkit.sh decade 1970|1980|1990"
  end=$((start + 9)); label="${start}s"
  have hermes || die "hermes not found"
  mkdir -p "$WORK/songs-$label"; dir="$WORK/songs-$label"
  prompt="$(sed -e "s/@LABEL@/$label/g" -e "s/@START@/$start/g" -e "s/@END@/$end/g" "$ROOT_DIR/prompts/decade-top-1000.md")"
  log "Running the $label task (this can take a long time; log: $dir/run.log)"
  ((YOLO)) && warn "--yolo: Hermes may run any shell command as $USER for this run (hardline blocks such as rm -rf / still apply)."
  (cd "$dir" && hermes_run 7200 "$prompt" | tee "$dir/run.log") || warn "hermes exited non-zero or timed out"
  if [[ -s "$dir/$label-top-1000.docx" ]]; then
    local n; n="$(python3 -c "import docx; print(len(docx.Document('$dir/$label-top-1000.docx').tables[0].rows)-1)" 2>/dev/null || echo '?')"
    ok "$dir/$label-top-1000.docx exists with $n data rows (expected 1000)"
  else warn "no .docx produced; read $dir/run.log and $dir/NOTES.md"; blocked_hint "$(cat "$dir/run.log" 2>/dev/null)"; return 1; fi
}

case "${1:-install}" in
  install)  do_install ;;
  selftest) do_selftest ;;
  decade)   shift; do_decade "$@" ;;
  *) sed -n '2,8p' "$0"; exit 1 ;;
esac
