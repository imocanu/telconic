#!/usr/bin/env bash
# SPDX-License-Identifier: CERN-OHL-S-2.0
#
# Create the telconic Vivado project of a board if needed, bring its source list
# up to date, and open it in the Vivado GUI. Run with --help for the options.

set -eo pipefail

here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
boards_dir="$here/../boards"
board=vcu118
gui=1
synth=0
bitstream=0
rdma=0

# every directory in boards/ with a board.tcl
list_boards() {
    local f
    for f in "$boards_dir"/*/board.tcl; do
        basename "$(dirname "$f")"
    done | paste -sd ' '
}

usage() {
    cat <<USAGE
Usage: vivado/project.sh [--board NAME] [--rdma] [--synth | --bitstream] [--no-gui]

Creates vivado/projects/<board> if it does not exist, otherwise brings it up to
date with the RTL and board files, then opens the project in the Vivado GUI.

  --board NAME  board to build for (default: vcu118)
                available: $(list_boards)
  --rdma        include the RoCE core (generated with Vitis HLS); a project of its
                own, vivado/projects/<board>-rdma
  --synth       run synthesis first (reports go to vivado/reports/<board>)
  --bitstream   run synthesis, place and route, and write the bitstream first
                (only for boards with a complete design)
  --no-gui      do not open the GUI
  -h, --help    show this help

Vivado is taken from VIVADO_SETTINGS (path of a settings64.sh), then from
PATH, then from the newest version in the usual install directories.
USAGE
}

die() { echo "Error: $*" >&2; exit 1; }

while [ $# -gt 0 ]; do
    case "$1" in
        --board)   [ $# -ge 2 ] || die "--board needs a name (available: $(list_boards))"
                   board=$2; shift ;;
        --board=*) board=${1#*=} ;;
        --rdma)    rdma=1 ;;
        --synth)   synth=1 ;;
        --bitstream) synth=1; bitstream=1 ;;
        --no-gui)  gui=0 ;;
        -h|--help) usage; exit 0 ;;
        *)         usage >&2; die "unknown option: $1" ;;
    esac
    shift
done

[ -n "$board" ] && [ -f "$boards_dir/$board/board.tcl" ] \
    || die "unknown board: '$board' (available: $(list_boards))"
if [ "$bitstream" = 1 ] && ! grep -Eq '^set[[:space:]]+bitstream[[:space:]]+1' "$boards_dir/$board/board.tcl"; then
    die "$board has no complete design yet, only --synth"
fi
variant=$board
if [ "$rdma" = 1 ]; then variant=$board-rdma; fi
prj="$here/projects/$variant"
xpr="$prj/telconic_$variant.xpr"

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

tcl_args=("$board")
if [ "$rdma" = 1 ]; then tcl_args+=(rdma); fi

run_tcl() { vivado -mode batch -nojournal -nolog -notrace -source "$here/$1" -tclargs "${tcl_args[@]}"; }

# --- RoCE core ---------------------------------------------------------------

if [ "$rdma" = 1 ]; then
    if ! command -v vitis-run >/dev/null; then
        # Vitis is installed next to Vivado
        vitis="$(dirname "$(dirname "$(dirname "$(command -v vivado)")")")/Vitis/settings64.sh"
        [ -f "$vitis" ] || die "Vitis not found (vitis-run); it is needed to generate the RoCE core"
        # shellcheck disable=SC1090
        source "$vitis"
    fi
    part=$(sed -nE 's/^set[[:space:]]+part[[:space:]]+([^[:space:]]+).*/\1/p' "$boards_dir/$board/board.tcl")
    "$here/../hls/build.sh" "$part"
fi

# --- Project ---------------------------------------------------------------

if [ -f "$here/project/telconic.xpr" ]; then
    echo "Note: $here/project is from before the per-board projects and is no longer used"
fi

if [ -f "$xpr" ]; then
    echo "Project exists, checking its source files"
    run_tcl update_project.tcl
elif [ -e "$prj" ]; then
    die "$prj exists but has no $(basename "$xpr"); check it and delete it first"
else
    echo "Creating the project for $variant"
    if ! run_tcl create_project.tcl; then
        # do not leave a half-made project for the next run to pick up
        rm -rf "$prj"
        die "creating the project failed, see the messages above"
    fi
fi

if [ "$synth" = 1 ]; then
    echo "Running synthesis (several minutes)"
    run_tcl synth.tcl
fi

if [ "$bitstream" = 1 ]; then
    echo "Running place and route (several minutes)"
    run_tcl bitstream.tcl
fi

if [ "$gui" = 1 ]; then
    if [ -z "${DISPLAY:-}${WAYLAND_DISPLAY:-}" ]; then
        echo "Project ready: $xpr"
        die "no display, cannot open the GUI (use --no-gui, or ssh -X)"
    fi
    echo "Opening $xpr"
    # Vivado writes its logs and scratch files to the current directory
    cd "$prj"
    exec vivado -mode gui -nojournal -nolog "$xpr"
fi

echo "Project ready: $xpr"
