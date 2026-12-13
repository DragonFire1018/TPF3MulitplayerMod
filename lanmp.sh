#!/bin/sh
# Linux/macOS: ./lanmp.sh host --name Anna   bzw.   ./lanmp.sh join --name Ben
cd "$(dirname "$0")/bridge" && exec python3 -m tpf3mp "$@"
