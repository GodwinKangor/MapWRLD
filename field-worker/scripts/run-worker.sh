#!/bin/zsh
# Run the Mac worker, keeping the Mac awake while it runs (caffeinate -i: no idle sleep;
# -s: no system sleep on AC power). Closing the lid still sleeps a MacBook unless it's in
# clamshell mode with power + external display, so leave the lid open.
cd "$(dirname "$0")/.."
exec caffeinate -is python3 -m mwrld_field.worker "$@"
