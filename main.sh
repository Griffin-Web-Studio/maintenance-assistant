#!/bin/bash
skip_dep_check=false
debug_mode=false

# Full path of the current script
THIS=$(readlink -f "${BASH_SOURCE[0]}" 2>/dev/null || echo $0)

# The directory where current script resides
DIR=$(dirname "${THIS}")

maintenance_start_time=$(date +\%Y\%m\%d_\%H\%M)

# import bundles
source "$DIR/scripts/helpers/env_check.sh"

# find arguments
for arg in "$@"; do
    if [[ "$arg" == "--skip-dep-check" ]]; then
        skip_dep_check=true
    elif [[ "$arg" == "--debug" || "$arg" == "-d" ]]; then
        debug_mode=true
    fi
done

# Create/sync and activate the virtual python environment (uv)
activate_venv "$skip_dep_check"

sleep 1

if $skip_dep_check; then
    echo "⏩️  Skipping dependency sync due to --skip-dep-check flag."
else
    echo "▶️  Starting Pre-Maintenance Environment..."
    if ! $debug_mode; then
        printf "3 "
        sleep 1
        printf "2 "
        sleep 1
        printf "1"
        echo ""
        sleep 1
    fi
fi

echo "✅  Pre-Maintenance Environment setup. Elevating to Python."
python3 $DIR/main.py "$@"
