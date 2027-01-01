#!/usr/bin/env bash
set -euo pipefail
if [[ $(uname -s) != Linux || $# != 1 || ! -d $1 ]]; then
    echo "Usage on Linux: $0 EXISTING_SCRATCH_DIRECTORY" >&2
    exit 2
fi
umask 077
here=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)
tmp=$(mktemp -d -- "$(realpath -- "$1")/controller.XXXXXXXX")
export HOME="$tmp" TMPDIR="$tmp" XDG_CACHE_HOME="$tmp/cache"
export POWERSHELL_TELEMETRY_OPTOUT=1 POWERSHELL_UPDATECHECK=Off

# These parts share nothing, so they run side by side, each in its own folder.
parts=(readme controller protocol linux names)
mkdir "${parts[@]/#/$tmp/}"
part() {
    case $1 in
        readme) python3 -IB "$here/tests/readme.py" ;;
        linux) python3 -IB "$here/tests/linux.py" "$tmp/linux" ;;
        names) python3 -IB "$here/tests/names.py" "$tmp/names" ;;
        *) pwsh -NoLogo -NoProfile -NonInteractive -File "$here/tests/$1.ps1" -Scratch "$tmp/$1" ;;
    esac
}
declare -A running
for name in "${parts[@]}"; do part "$name" > "$tmp/$name.log" 2>&1 & running[$name]=$!; done
failed=
for name in "${parts[@]}"; do wait "${running[$name]}" || failed+=" $name"; cat "$tmp/$name.log"; done
[[ -z $failed ]] || { echo "Failed:$failed" >&2; exit 1; }

# No Windows programs are on this fixture's PATH.
mkdir "$tmp/bin"
ln -s "$(command -v bash)" "$tmp/bin/bash"
ln -s "$(command -v python3)" "$tmp/bin/python3"
cat > "$tmp/bin/wslpath" <<'STUB'
#!/usr/bin/env bash
set -eu
[[ $1 == -w && $2 == "$PWD" ]]
printf '%s\n' 'Windows path with spaces'
STUB
cat > "$tmp/bin/cvm.exe" <<'STUB'
#!/usr/bin/env bash
set -eu
if [[ $1 == tools ]]; then
    printf '%s|%s|%s\n' "${CVM_SESSIONS:-}" "${CVM_SESSION_PID:-}" "$WSLENV"
    exit 0
fi
if [[ $1 != push ]]; then
    printf '%s\n' "$MOCK_REPLY"
    exit "$MOCK_EXIT"
fi
[[ "$#" == 5 && $1 == push && $2 == -FileName && $3 == input.zip && $4 == -Directory && $5 == 'Windows path with spaces' ]]
[[ "$CVM_OWNER" == "$EXPECTED_OWNER" && "$WSLENV" == CVM_OWNER/w:CVM_AGENT/w:CVM_VM/w:WSL_DISTRO_NAME/w:EXAMPLE && "$CVM_AGENT" == "$EXPECTED_AGENT" ]]
exit 23
STUB
chmod 700 "$tmp/bin/"{wslpath,cvm.exe}
# A stand-in for the search of the program. It reads all input, as Windows does.
mkdir -p "$tmp/find" "$tmp/pf/Windows to VM Agent Adapter"
ln -s "$(command -v bash)" "$tmp/find/bash"
printf '%s\n' '#!/usr/bin/env bash' 'while read -r _; do :; done' "printf '%s\r\n' '$tmp/pf'" > "$tmp/find/cmd.exe"
printf '%s\n' '#!/usr/bin/env bash' '[[ $1 == -u ]]; printf "%s\n" "${2//\\//}"' > "$tmp/find/wslpath"
printf '%s\n' '#!/usr/bin/env bash' 'read -r line; printf "got %s\n" "$line"' > "$tmp/pf/Windows to VM Agent Adapter/cvm.exe"
chmod 700 "$tmp/find/"{cmd.exe,wslpath} "$tmp/pf/Windows to VM Agent Adapter/cvm.exe"
cd "$tmp"
export PATH="$tmp/bin" CVM_CLIENT="$tmp/bin/cvm.exe" WSLENV=EXAMPLE
unset CODEX_THREAD_ID CLAUDE_CODE_SESSION_ID CVM_OWNER CLAUDE_CONFIG_DIR
check_owner() {
    local rc=0
    (export EXPECTED_OWNER="$1" EXPECTED_AGENT="$2" "${@:3}"; exec "$here/cvm" push -FileName input.zip) || rc=$?
    [[ $rc == 23 ]]
}
check_owner codex Codex CODEX_THREAD_ID=codex
check_owner claude 'Claude Code' CLAUDE_CODE_SESSION_ID=claude
check_owner manual '' CVM_OWNER=manual
check_owner manual 'My script' CVM_OWNER=manual CVM_AGENT='My script'
check_owner codex Codex CODEX_THREAD_ID=codex CLAUDE_CODE_SESSION_ID=claude CVM_OWNER=manual
check_owner claude 'Claude Code' CLAUDE_CODE_SESSION_ID=claude CVM_OWNER=manual
check_owner '' ''
# Only the tools of Claude Code learn where its present session is recorded.
for try in 'claude CLAUDE_CODE_SESSION_ID=claude' 'other CLAUDE_CODE_SESSION_ID=claude CLAUDE_CONFIG_DIR=/other' 'none CODEX_THREAD_ID=codex CLAUDE_CODE_SESSION_ID=claude' 'none CVM_OWNER=manual'; do
    read -r kind settings <<< "$try"
    case $kind in claude) want="$HOME/.claude/sessions" ;; other) want=/other/sessions ;; none) want= ;; esac
    # shellcheck disable=SC2086
    got=$(export $settings; "$here/cvm" tools; echo "$BASHPID")
    [[ $got == "$want|"* && ( -z $want || $got == *"|${got##*$'\n'}|CVM_SESSIONS/wp:CVM_SESSION_PID/w:CVM_OWNER/w:"* ) ]] || { echo "Wrong session record: $try gave $got" >&2; exit 1; }
done
printf '%s\n' 'ok the tools follow the present Claude Code session'
# Finding the program must leave the first message of an agent alone.
got=$(unset CVM_CLIENT; export PATH="$tmp/find"; printf 'first message\n' | "$here/cvm" tools)
[[ $got == 'got first message' ]] || { echo "The first message was lost: $got" >&2; exit 1; }
printf '%s\n' 'ok the first message of an agent reaches the tools'
printf '%s\n' 'ok WSL bridge preserves file arguments, owner, directory and exit code'
for command in service rights RIGHTS free; do
    rc=0
    response=$("$here/cvm" "$command") || rc=$?
    [[ $rc == 1 && $response == *'"code":"operator_only"'* ]]
done
printf '%s\n' 'ok WSL bridge refuses all operator actions'

check_receipt() {
    local raw=$1 status=$2 expected=$3 result=$4 action=$5 response rc=0
    response=$(MOCK_REPLY="$raw" MOCK_EXIT="$status" "$here/cvm" "$action") || rc=$?
    [[ $rc == "$expected" && $response == *"$result"* && $response != *fixture-name* ]]
}
check_receipt '{"ok":true,"code":"ok","result":{"exitCode":0}}' 0 0 '"exitCode":0' screenshot
check_receipt '{"ok":false,"code":"guest_failed","result":{"exitCode":{"value":7,"PSComputerName":"fixture-name"}}}' 3 3 '"exitCode":7' desktop
check_receipt '{"ok":false,"code":"desktop_unavailable"}' 1 1 desktop_unavailable screenshot
check_receipt '{"ok":false,"code":"guest_failed","result":{"exitCode":1,"output":"za\u017c\u00f3\u0142\u0107","outputFile":"a.ps1.1.txt","truncated":false}}' 3 3 '"output":"zażółć","outputFile":"a.ps1.1.txt","truncated":false' exec
check_receipt '{"ok":false,"code":"cancelled","message":"stopped","result":{"exitCode":1,"output":"half"}}' 1 1 '"output":"half"' exec
check_receipt '{"ok":true,"code":"ok","result":{"exitCode":0,"output":{"value":"x","PSComputerName":"fixture-name"},"outputFile":"a","truncated":false}}' 0 1 invalid_receipt exec
check_receipt '{"ok":true,"code":"ok","result":{"exitCode":7}}' 0 1 invalid_receipt exec
check_receipt '{"ok":true,"code":"ok","result":{"exitCode":false}}' 0 1 invalid_receipt exec
check_receipt 'incomplete' 0 1 invalid_receipt desktop
printf '%s\n' 'ok WSL receipts preserve codes, omit session details and reject inconsistent replies'

