#!/bin/zsh -f
set -eu
cd "${0:A:h}"
exec ../A2540-Mic.command --hold-hid
