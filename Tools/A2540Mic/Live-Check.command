#!/bin/zsh -f
set -eu
cd "${0:A:h}"
app="$(./Live-Build.command meter)"
umask 077
dir=$(mktemp -d /private/tmp/a2540-cal.XXXXXXXX)
touch "$dir/counts.txt"
open --stdout "$dir/counts.txt" "$app"
