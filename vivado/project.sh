#!/usr/bin/env bash
# SPDX-License-Identifier: CERN-OHL-S-2.0
#
# Create the telconic Vivado project (VCU118) if needed, bring its source list
# up to date, and open it in the Vivado GUI. Run with --help for the options.

set -eo pipefail

here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
xpr="$here/project/telconic.xpr"
gui=1
synth=0

usage() {
    cat <<USAGE
Usage: vivado/project.sh [--synth] [--no-gui]

Creates vivado/project if it does not exist, otherwise adds new RTL files to
it, then opens the project in the Vivado GUI.

  --synth    run synthesis first (reports go to vivado/reports)
  --no-gui   do not open the GUI
  -h, --help show this help

Vivado is taken from VIVADO_SETTINGS (path of a settings64.sh), then from
PATH, then from the newest version in the usual install directories.
USAGE
}

die() { echo "Error: $*" >&2; exit 1; }

while [ $# -gt 0 ]; do
    case "$1" in
        --synth)   synth=1 ;;
        --no-gui)  gui=0 ;;
        -h|--help) usage; exit 0 ;;
        *)         usage >&2; die "unknown option: $1" ;;
    esac
    shift
done

# --- Vivado environment ----------------------------------------------------

settings=${VIVADO_SETTINGS:-}
if [ -n "$settings" ]; then
    [ -f "$settings" ] || die "VIVADO_SETTINGS: no such file: $settings"
elif ! command -v vivado >/dev/null; then
    shopt -s nullglob
    found=()
    for d in "$HOME/amd" "$HOME/Xilinx" /opt/amd /opt/Xilinx /tools/amd /tools/Xilinx; do
        # <version>/Vivado (2025.1 and later) and Vivado/<version>
        found+=("$d"/*/Vivado/settings64.sh "$d"/Vivado/*/settings64.sh)
    done
    shopt -u nullglob
    [ ${#found[@]} -gt 0 ] || die "Vivado not found; set VIVADO_SETTINGS to its settings64.sh"
    # newest by version number, wherever it is installed
    settings=$(printf '%s\n' "${found[@]}" \
        | sed -E 's#^(.*/([0-9]{4}\.[0-9]+)/.*)$#\2 \1#' | sort -V | tail -n 1 | sed -E 's#^[0-9.]+ ##')
fi
if [ -n "$settings" ]; then
    echo "Using $settings"
    # shellcheck disable=SC1090
    source "$settings"
fi
command -v vivado >/dev/null || die "vivado is not on PATH after loading $settings"

run_tcl() { vivado -mode batch -nojournal -nolog -notrace -source "$here/$1"; }

# --- Project ---------------------------------------------------------------

if [ -f "$xpr" ]; then
    echo "Project exists, checking its source files"
    run_tcl update_project.tcl
elif [ -e "$here/project" ]; then
    die "$here/project exists but has no telconic.xpr; check it and delete it first"
else
    echo "Creating the project"
    if ! run_tcl create_project.tcl; then
        # do not leave a half-made project for the next run to pick up
        rm -rf "$here/project"
        die "creating the project failed, see the messages above"
    fi
fi

if [ "$synth" = 1 ]; then
    echo "Running synthesis (several minutes)"
    run_tcl synth.tcl
fi

if [ "$gui" = 1 ]; then
    if [ -z "${DISPLAY:-}${WAYLAND_DISPLAY:-}" ]; then
        echo "Project ready: $xpr"
        die "no display, cannot open the GUI (use --no-gui, or ssh -X)"
    fi
    echo "Opening $xpr"
    # Vivado writes its logs and scratch files to the current directory
    cd "$here/project"
    exec vivado -mode gui -nojournal -nolog "$xpr"
fi

echo "Project ready: $xpr"
