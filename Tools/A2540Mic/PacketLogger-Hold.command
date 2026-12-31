#!/bin/zsh -f
set -eu
cd "${0:A:h}"
exec ./PacketLogger-Mic.command --hold
