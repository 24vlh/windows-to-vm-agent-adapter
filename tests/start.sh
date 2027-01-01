#!/usr/bin/env bash
# Start this Linux from Windows with the program's own code. It changes nothing.
# Supply a private folder outside the checkout and optionally a trusted
# program built here. The test only reads its Linux install request.
set -euo pipefail
here=$(cd -- "${BASH_SOURCE[0]%/*}/.." && pwd)
[[ $# == 1 || $# == 2 ]] || exit 2
mkdir -p "$1"
output=$(realpath -- "$1")
out=$(wslpath -w "$output") src=$(wslpath -w "$here")
payload=()
if [[ $# == 2 ]]; then
    [[ -f $2 ]] || { echo "Program missing" >&2; exit 1; }
    payload=("$(wslpath -w "$(realpath -- "$2")")" "$src")
fi
cd /mnt/c/Windows
Microsoft.NET/Framework64/v4.0.30319/csc.exe /nologo /target:winexe /platform:x64 /warnaserror+ /reference:System.Web.Extensions.dll \
    /reference:System.Windows.Forms.dll /reference:System.Drawing.dll \
    "/out:$out\\Start.exe" "/resource:$src\\windows\\Linux.py,Linux.py" "$src\\windows\\Window.cs" "$src\\windows\\Linux.cs" "$src\\tests\\Start.cs"
chmod +x "$output/Start.exe"
rm -f "$output/start.txt"
"$output/Start.exe" "$out\\start.txt" "$WSL_DISTRO_NAME" "${payload[@]}" || true
said=$(tr -d '\r' < "$output/start.txt")
[[ $said == ok ]] || { printf '%s\n' "$said" >&2; exit 1; }
printf '%s\n' 'ok the program starts this Linux from Windows, reads the names of sessions and reports the reason when it cannot'
if [[ $# == 2 ]]; then printf '%s\n' 'ok the program sends the expected version, launcher, receipt reader and names'; fi
