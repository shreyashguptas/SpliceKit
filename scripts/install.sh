#!/bin/bash
#
# Guided setup for this SpliceKit checkout.  Run it with: make install
#
# Checks everything this Mac needs, and for anything missing offers to install
# it — arrow keys to choose, Return to confirm. Takes a clean clone and leaves
# you with:
#
#   1. Homebrew, if it is needed to install anything else
#   2. Xcode Command Line Tools (clang, codesign, otool)
#   3. a Python 3.10+ interpreter (the mcp package needs it; macOS ships 3.9)
#   4. a patched, renamed copy of Final Cut Pro with the SpliceKit dylib injected,
#      after checking its version against FCP_TESTED_VERSION (the release this
#      checkout was last checked against) and rebuilding a patched copy that the
#      App Store copy has moved past
#   5. the MCP server (official MCP Python SDK 2.x) in its own virtualenv, proven
#      over the real MCP wire: every tool, resource and prompt, before it is
#      wired into Claude Desktop and Claude Code
#   6. the patched Final Cut Pro opened and driven through that MCP server
#      (read-only), so "it works" is verified, not assumed
#
# Safe to re-run: every step checks whether it already did its work.
#
# Usage:
#   make install                    # guided, asks before installing anything
#   ./scripts/install.sh --check    # report status, change nothing
#   ./scripts/install.sh --yes      # assume yes, never prompt (CI / scripting)
#   ./scripts/install.sh --no-launch  # do everything except open Final Cut Pro
#
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
REPO_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"

# Defaults. Override with the flags below or by exporting these before running.
APP_NAME="${SPLICEKIT_APP_NAME:-Final Cut Pro Modified}"
DEST_DIR="${SPLICEKIT_DEST_DIR:-/Applications}"
SOURCE_APP="${SPLICEKIT_SOURCE_APP:-}"
PYTHON_FORMULA="python@3.13"
DISK_NEEDED_GB=10

CHECK_ONLY=false
ASSUME_YES=false
NO_LAUNCH=false
BRIDGE_PORT=9876
LAUNCH_WAIT_SECONDS="${SPLICEKIT_LAUNCH_WAIT:-180}"
LIVE_STATUS="skipped"          # verified | skipped | failed  (set by verify_live)
CLAUDE_DESKTOP_SKIPPED=false   # set when setup-mcp.sh could not write its config

# The MCP virtualenv, resolved the same way scripts/setup-mcp.sh and the
# Makefile resolve it, so every step agrees on which interpreter runs the server.
VENV_DIR="${MCP_VENV:-$HOME/.venvs/splicekit-mcp}"
case "$VENV_DIR" in
    /*) ;;
    *)  VENV_DIR="$REPO_DIR/$VENV_DIR" ;;
esac
VENV_PYTHON="$VENV_DIR/bin/python"
CHECK_SCRIPT="$REPO_DIR/tests/mcp_server_check.py"

RED=$'\033[0;31m';   GREEN=$'\033[0;32m'; YELLOW=$'\033[1;33m'
BLUE=$'\033[0;34m';  CYAN=$'\033[0;36m';  DIM=$'\033[2m'
BOLD=$'\033[1m';     NC=$'\033[0m'

log()  { printf '%s[+]%s %s\n' "$GREEN"  "$NC" "$*"; }
warn() { printf '%s[!]%s %s\n' "$YELLOW" "$NC" "$*"; }
err()  { printf '%s[X]%s %s\n' "$RED"    "$NC" "$*" >&2; }
info() { printf '%s[i]%s %s\n' "$BLUE"   "$NC" "$*"; }
step() { printf '\n%s%s=== %s ===%s\n' "$CYAN" "$BOLD" "$*" "$NC"; }

while [[ $# -gt 0 ]]; do
    case $1 in
        --app-name) APP_NAME="$2"; shift 2 ;;
        --dest)     DEST_DIR="$2"; shift 2 ;;
        --source)   SOURCE_APP="$2"; shift 2 ;;
        --check)    CHECK_ONLY=true; shift ;;
        --yes|-y)   ASSUME_YES=true; shift ;;
        --no-launch) NO_LAUNCH=true; shift ;;
        -h|--help)  awk 'NR > 1 { if ($0 !~ /^#/) exit; sub(/^# ?/, ""); print }' "$0"; exit 0 ;;
        *) err "Unknown option: $1"; exit 2 ;;
    esac
done

MODDED_APP="$DEST_DIR/${APP_NAME%.app}.app"

# The audio helpers `make deploy` (run by the patcher) builds into the framework:
# audio-levels (get_audio_levels), silence-detector (the silence remover) and word-aligner
# (the transcript's word-edge refiner).
# Prints the names of the ones that are not in the patched app, one per line;
# prints nothing when all are installed.
missing_audio_helpers() {
    local resources="$MODDED_APP/Contents/Frameworks/SpliceKit.framework/Versions/A/Resources" h
    for h in audio-levels silence-detector word-aligner; do
        [[ -x "$resources/$h" ]] || printf '%s\n' "$h"
    done
}

# A TTY on both stdin and stdout is required to draw a menu and read arrow keys.
# Without one (CI, a pipe, make with output captured) fall back to --yes so the
# run still completes instead of blocking forever on a prompt nobody can see.
INTERACTIVE=true
if [[ ! -t 0 || ! -t 1 ]]; then
    INTERACTIVE=false
fi

# ============================================================
# choose "Question" "Option A" "Option B" ...
#
# Arrow keys (or j/k) to move, Return to pick, Esc/q to cancel. Echoes the
# 1-based index of the chosen option on stdout; returns 1 if cancelled.
# ============================================================
choose() {
    local prompt="$1"; shift
    local options=("$@")
    local count=${#options[@]}
    local selected=0 key rest

    if ! $INTERACTIVE; then
        printf '%s\n' "$prompt" >&2
        printf '  %s(non-interactive: choosing "%s")%s\n' "$DIM" "${options[0]}" "$NC" >&2
        echo 1
        return 0
    fi

    printf '\n%s%s%s\n' "$BOLD" "$prompt" "$NC" >&2

    _render() {
        local i
        for ((i = 0; i < count; i++)); do
            if ((i == selected)); then
                printf '  %s❯ %s%s\n' "$CYAN" "${options[i]}" "$NC" >&2
            else
                printf '    %s%s%s\n' "$DIM" "${options[i]}" "$NC" >&2
            fi
        done
        printf '%s  ↑/↓ move · return select · esc cancel%s\n' "$DIM" "$NC" >&2
    }

    # Hide the cursor while the menu is live, and always put it back — including
    # on Ctrl-C, which aborts the whole script (a global trap that only restored
    # the cursor would swallow Ctrl-C for the rest of the run). The traps are
    # removed again on every way out of this function.
    printf '\033[?25l' >&2
    trap 'printf "\033[?25h" >&2; exit 130' INT TERM
    _leave() { printf '\033[?25h' >&2; trap - INT TERM; }

    _render
    while true; do
        IFS= read -rsn1 key </dev/tty || { _leave; return 1; }
        case "$key" in
            $'\x1b')
                # An arrow key arrives as ESC [ A/B. A lone ESC is the user
                # cancelling. Read the bracket and the letter separately: a
                # single 2-byte read can come up short when the sequence is
                # delivered in more than one chunk, which made every arrow key
                # read as a cancel.
                #
                # The timeout must be a whole number of seconds. macOS still
                # ships bash 3.2, where `read -t 0.3` is not a slightly slower
                # timeout but a hard error ("invalid timeout specification"),
                # which failed the read and turned every arrow key into a
                # cancel. Fractional timeouts need bash 4+.
                if ! IFS= read -rsn1 -t 1 rest </dev/tty; then
                    _leave
                    return 1
                fi
                [[ "$rest" == '[' || "$rest" == 'O' ]] || continue
                IFS= read -rsn1 -t 1 rest </dev/tty || continue
                case "$rest" in
                    'A') ((selected = (selected - 1 + count) % count)) ;;
                    'B') ((selected = (selected + 1) % count)) ;;
                    *) continue ;;
                esac
                ;;
            k) ((selected = (selected - 1 + count) % count)) ;;
            j) ((selected = (selected + 1) % count)) ;;
            q) _leave; return 1 ;;
            '') _leave; printf '\n' >&2; echo $((selected + 1)); return 0 ;;
        esac
        # Redraw in place: one line per option plus the hint line.
        printf '\033[%dA' $((count + 1)) >&2
        _render
    done
}

# Ask to install something. Returns 0 for yes, 1 for no.
confirm_install() {
    local what="$1" how="$2"
    if $ASSUME_YES || ! $INTERACTIVE; then
        info "Installing $what ($how)"
        return 0
    fi
    local pick
    pick="$(choose "$what is not installed. Install it?" \
        "Yes — run: $how" \
        "No — I'll install it myself, stop here")" || return 1
    [[ "$pick" == "1" ]]
}

# ============================================================
# Checks
# ============================================================
have_brew()  { command -v brew >/dev/null 2>&1; }

find_python310() {
    local c p prefix v brew_prefix
    for c in python3.14 python3.13 python3.12 python3.11 python3.10 python3; do
        p="$(command -v "$c" 2>/dev/null)" || continue
        [[ -n "$p" ]] || continue
        "$p" -c 'import sys; sys.exit(0 if sys.version_info >= (3, 10) else 1)' 2>/dev/null || continue
        printf '%s\n' "$p"; return 0
    done
    # A Homebrew python that is not the current default formula is keg-only:
    # installed under opt/, but not linked into PATH.
    brew_prefix="$(brew --prefix 2>/dev/null || true)"
    for prefix in ${brew_prefix:+"$brew_prefix"} /opt/homebrew /usr/local; do
        for v in 3.14 3.13 3.12 3.11 3.10; do
            p="$prefix/opt/python@$v/bin/python$v"
            [[ -x "$p" ]] || continue
            printf '%s\n' "$p"; return 0
        done
    done
    return 1
}

find_source_fcp() {
    local c
    [[ -n "$SOURCE_APP" ]] && { printf '%s\n' "$SOURCE_APP"; return 0; }
    for c in "/Applications/Final Cut Pro.app" "/Applications/Final Cut Pro Creator Studio.app"; do
        [[ -d "$c" ]] && { printf '%s\n' "$c"; return 0; }
    done
    return 1
}

is_patched() {
    [[ -d "$MODDED_APP" ]] && \
        otool -L "$MODDED_APP/Contents/MacOS/Final Cut Pro" 2>/dev/null | grep -q SpliceKit
}

bridge_listening() { nc -z 127.0.0.1 "$BRIDGE_PORT" >/dev/null 2>&1; }

# The App Store copy and the patched copy share one bundle identity, so while the
# original runs, opening the patched one only switches to the original.
stock_fcp_running() {
    pgrep -fl 'Contents/MacOS/Final Cut Pro$' 2>/dev/null | grep -v -F "$MODDED_APP" | grep -q .
}

# "12.4 454072" for an app bundle, or nothing when it has no readable Info.plist.
fcp_version_of() {
    local plist="$1/Contents/Info.plist" v b
    v="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$plist" 2>/dev/null)" || return 1
    b="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' "$plist" 2>/dev/null)" || return 1
    printf '%s %s\n' "$v" "$b"
}

# The release FCP_TESTED_VERSION names: "12.3 450152".
fcp_tested_version() {
    local file="$REPO_DIR/FCP_TESTED_VERSION" v b
    [[ -f "$file" ]] || return 1
    v="$(sed -n 's/^version=//p' "$file" | head -1)"
    b="$(sed -n 's/^build=//p' "$file" | head -1)"
    [[ -n "$v" && -n "$b" ]] || return 1
    printf '%s %s\n' "$v" "$b"
}

# ============================================================
# Final Cut Pro version: the App Store copy vs the release this checkout was
# last checked against (FCP_TESTED_VERSION), and the patched copy vs the App
# Store copy. The patched copy is a frozen snapshot: the App Store updates the
# original only, so after an FCP update the two drift apart and nothing says so.
# Sets REFRESH_PATCHED=true when the patched copy should be rebuilt from the
# App Store copy (the checkout has been checked against that release). Returns 1
# when something needs attention; the install carries on either way.
# ============================================================
REFRESH_PATCHED=false
check_fcp_version() {
    step "Final Cut Pro version"
    local src stock tested patched
    src="$(find_source_fcp)" || { warn "Final Cut Pro not found in /Applications."; return 1; }
    stock="$(fcp_version_of "$src")" || { warn "Cannot read the version of $src"; return 1; }
    tested="$(fcp_tested_version)" || { warn "FCP_TESTED_VERSION is missing or unreadable."; return 1; }
    patched=""
    is_patched && patched="$(fcp_version_of "$MODDED_APP" || true)"

    if [[ "$stock" != "$tested" ]]; then
        warn "This Mac has Final Cut Pro ${stock% *} (build ${stock#* })."
        warn "This repository was last checked against Final Cut Pro ${tested% *} (build ${tested#* })."
        printf '\n'
        printf '    %sAsk Claude, in this repository:%s\n' "$BOLD" "$NC"
        printf '    %s"Can you please update this repository with the latest Final Cut Pro?"%s\n' "$BOLD" "$NC"
        printf '\n'
        info "Claude compares the two releases (make fcp-compat), fixes what changed, tests it"
        info "live, and updates FCP_TESTED_VERSION. Then run make install again."
        if [[ -n "$patched" ]]; then
            info "Until then \"$APP_NAME\" stays on Final Cut Pro ${patched% *}, the copy it was built from."
        else
            info "Until then SpliceKit may not work fully on Final Cut Pro ${stock% *}."
        fi
        return 1
    fi

    log "Final Cut Pro ${stock% *} (build ${stock#* }): the release this repository was checked against"
    if [[ -n "$patched" && "$patched" != "$stock" ]]; then
        warn "\"$APP_NAME\" is still Final Cut Pro ${patched% *} (build ${patched#* }); it does not update itself."
        REFRESH_PATCHED=true
        if $CHECK_ONLY; then
            info "make install would rebuild it from Final Cut Pro ${stock% *}"
        else
            info "The next step rebuilds it from Final Cut Pro ${stock% *}."
        fi
        return 1
    fi
    [[ -n "$patched" ]] && log "\"$APP_NAME\" matches it"
    return 0
}

# ============================================================
# Step 0: macOS + Xcode Command Line Tools
# ============================================================
ensure_toolchain() {
    step "Xcode Command Line Tools"

    if [[ "$(uname -s)" != "Darwin" ]]; then
        err "SpliceKit patches Final Cut Pro, which is macOS only."
        exit 1
    fi

    # /usr/bin/clang and /usr/bin/otool exist on every Mac as shims that only open
    # the installer dialog, so finding them proves nothing: an active developer
    # directory (xcode-select -p) is what says the tools are really installed.
    local devdir="" missing=()
    devdir="$(xcode-select -p 2>/dev/null || true)"
    for t in clang codesign otool; do
        command -v "$t" >/dev/null 2>&1 || missing+=("$t")
    done

    if [[ -n "$devdir" && -d "$devdir" && ${#missing[@]} -eq 0 ]]; then
        log "Present: $devdir"
        return 0
    fi

    warn "Missing build tools: ${missing[*]:-Command Line Tools not selected (xcode-select -p failed)}"
    $CHECK_ONLY && { info "Would install with: xcode-select --install"; return 1; }

    if confirm_install "Xcode Command Line Tools" "xcode-select --install"; then
        xcode-select --install 2>/dev/null || true
        err "A macOS installer window should have opened."
        err "Finish it, then re-run: make install"
        exit 1
    fi
    err "Cannot build the dylib without clang. Stopping."
    exit 1
}

# ============================================================
# Step 1: Homebrew (only needed if something else is missing)
# ============================================================
ensure_brew() {
    have_brew && return 0

    warn "Homebrew is not installed, and it is the simplest way to get Python 3.10+."
    $CHECK_ONLY && { info "Would install from https://brew.sh"; return 1; }

    if confirm_install "Homebrew" '/bin/bash -c "$(curl -fsSL https://raw.githubusercontent.com/Homebrew/install/HEAD/install.sh)"'; then
        if $ASSUME_YES || ! $INTERACTIVE; then export NONINTERACTIVE=1; fi
        /bin/bash -c "$(curl -fsSL https://raw.githubusercontent.com/Homebrew/install/HEAD/install.sh)"
        # A fresh install is not on PATH in this shell yet.
        for p in /opt/homebrew/bin/brew /usr/local/bin/brew; do
            [[ -x "$p" ]] && eval "$("$p" shellenv)" && break
        done
        have_brew || { err "Homebrew installed but not on PATH. Open a new terminal and re-run: make install"; exit 1; }
        log "Homebrew ready: $(brew --version | head -1)"
        return 0
    fi
    return 1
}

# ============================================================
# Step 2: Python 3.10+
# ============================================================
ensure_python() {
    step "Python 3.10+"

    local py
    if py="$(find_python310)"; then
        log "Found: $py ($("$py" --version 2>&1))"
        export SPLICEKIT_BOOTSTRAP_PYTHON="$py"   # setup-mcp.sh / make mcp-setup build the venv with it
        return 0
    fi

    local sysver
    sysver="$(/usr/bin/python3 --version 2>&1 | awk '{print $2}')"
    warn "No Python 3.10+ found (macOS ships ${sysver:-3.9}; the mcp package needs 3.10+)"

    $CHECK_ONLY && { info "Would install with: brew install $PYTHON_FORMULA"; return 1; }

    if ! have_brew; then
        ensure_brew || {
            err "Python 3.10+ is required for the MCP server."
            err "Install it any way you like, then re-run: make install"
            exit 1
        }
    fi

    if confirm_install "Python 3.13" "brew install $PYTHON_FORMULA"; then
        brew install "$PYTHON_FORMULA"
        if py="$(find_python310)"; then
            log "Installed: $py ($("$py" --version 2>&1))"
            export SPLICEKIT_BOOTSTRAP_PYTHON="$py"
            return 0
        fi
        err "Installed $PYTHON_FORMULA but found no Python 3.10+ on PATH or under $(brew --prefix 2>/dev/null)/opt."
        err "Check 'brew doctor', then re-run: make install"
        exit 1
    fi

    err "Python 3.10+ is required for the MCP server. Stopping."
    exit 1
}

# ============================================================
# Step 3: Patch Final Cut Pro
# ============================================================
ensure_patched_app() {
    step "Patched Final Cut Pro"

    # Already patched means update, not skip. Re-running after changing the
    # source should put those changes into the app you actually launch — this
    # used to report "already patched" and do nothing, so edits never reached
    # it. --rebuild skips only the 7GB copy: it rebuilds the dylib from the
    # current source, reinstalls the framework, re-injects, retitles and
    # re-signs, replacing the existing app in place. No second copy, no
    # versioned duplicates, same path and same name.
    if is_patched && $REFRESH_PATCHED && ! $CHECK_ONLY; then
        # The App Store copy moved to a release this checkout has been checked
        # against (check_fcp_version): copy it afresh. --rebuild alone would put
        # new SpliceKit code into the old Final Cut Pro.
        local fresh_src fresh_ver pick
        fresh_src="$(find_source_fcp)"
        fresh_ver="$(fcp_version_of "$fresh_src")"
        if pgrep -f "$MODDED_APP/Contents/MacOS/Final Cut Pro" >/dev/null 2>&1; then
            err "$APP_NAME is running, and rebuilding it replaces the whole app."
            err "Quit it (Cmd+Q) and re-run: make install"
            exit 1
        fi
        pick=1
        if ! $ASSUME_YES && $INTERACTIVE; then
            pick="$(choose "Rebuild \"$APP_NAME\" from Final Cut Pro ${fresh_ver% *}? It replaces the app with a fresh ~7GB copy; your libraries are not touched." \
                "Yes — rebuild it from Final Cut Pro ${fresh_ver% *}" \
                "No — keep the old copy, just update SpliceKit in it")" || { err "Cancelled."; exit 1; }
        fi
        if [[ "$pick" == "1" ]]; then
            log "Rebuilding $MODDED_APP from $fresh_src (${fresh_ver% *})"
            SPLICEKIT_SKIP_MCP_CONFIG=1 "$REPO_DIR/patcher/patch_fcp.sh" --dest "$DEST_DIR" --app-name "$APP_NAME" --source "$fresh_src" --yes
            return 0
        fi
        warn "Keeping the old copy."
    fi

    if is_patched; then
        log "Already patched: $MODDED_APP"

        if $CHECK_ONLY; then
            if $REFRESH_PATCHED; then
                info "Re-running would replace it with a fresh copy of the App Store Final Cut Pro"
            else
                info "Re-running would rebuild the dylib into it from current source"
            fi
            return 0
        fi

        if pgrep -f "$MODDED_APP/Contents/MacOS/Final Cut Pro" >/dev/null 2>&1; then
            err "$APP_NAME is running, and rebuilding replaces its framework."
            err "Quit it (Cmd+Q) and re-run: make install"
            exit 1
        fi

        info "Rebuilding the dylib from current source and redeploying..."
        SPLICEKIT_SKIP_MCP_CONFIG=1 "$REPO_DIR/patcher/patch_fcp.sh" --dest "$DEST_DIR" --app-name "$APP_NAME" --rebuild ${PATCHER_YES[@]+"${PATCHER_YES[@]}"}
        return 0
    fi

    local src
    if ! src="$(find_source_fcp)"; then
        err "Final Cut Pro not found in /Applications."
        err "Install it from the App Store, or point at it with --source."
        $CHECK_ONLY && return 1
        exit 1
    fi
    log "Source: $src ($(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$src/Contents/Info.plist" 2>/dev/null || echo 'unknown'))"

    local avail
    avail="$(df -g "$HOME" | tail -1 | awk '{print $4}')"
    if [[ -n "$avail" ]] && (( avail < DISK_NEEDED_GB )); then
        warn "Only ${avail}GB free; the copy needs about ${DISK_NEEDED_GB}GB."
    fi

    if $CHECK_ONLY; then
        warn "Not patched yet — would create $MODDED_APP"
        return 1
    fi

    if pgrep -f "$MODDED_APP/Contents/MacOS/Final Cut Pro" >/dev/null 2>&1; then
        err "The patched Final Cut Pro is running. Quit it (Cmd+Q) and re-run."
        exit 1
    fi

    if ! $ASSUME_YES && $INTERACTIVE; then
        local pick
        pick="$(choose "Create the patched copy? It copies ~7GB and leaves your Final Cut Pro untouched." \
            "Yes — patch it as \"${APP_NAME}\"" \
            "No — skip this step")" || { err "Cancelled."; exit 1; }
        [[ "$pick" == "1" ]] || { warn "Skipped patching."; return 0; }
    fi

    local args=(--dest "$DEST_DIR" --app-name "$APP_NAME" --source "$src" ${PATCHER_YES[@]+"${PATCHER_YES[@]}"})
    # The MCP config is written by ensure_mcp, after the server passed its self-check.
    SPLICEKIT_SKIP_MCP_CONFIG=1 "$REPO_DIR/patcher/patch_fcp.sh" "${args[@]}"
}

# ============================================================
# Step 4: MCP server
# ============================================================
# setup-mcp.sh creates the virtualenv (mcp 2.x, pinned in mcp/requirements.txt),
# runs tests/mcp_server_check.py — the server as a stdio subprocess, driven by
# the official SDK, every tool/resource/prompt against a fake bridge — and only
# then writes the Claude Desktop / Claude Code configs.
ensure_mcp() {
    step "MCP server"
    if $CHECK_ONLY; then
        "$REPO_DIR/scripts/setup-mcp.sh" --check
        return $?
    fi
    local rc=0
    "$REPO_DIR/scripts/setup-mcp.sh" || rc=$?
    case $rc in
        0) ;;
        3) CLAUDE_DESKTOP_SKIPPED=true ;;   # everything else done; Claude Desktop was running
        *) err "MCP setup failed (exit $rc). Nothing was wired up."; exit "$rc" ;;
    esac
}

# ============================================================
# Step 5: Drive the patched Final Cut Pro through the MCP server
# ============================================================
# The offline check proves the server; this proves the whole chain on this Mac:
# the patched app launches, its bridge answers on 127.0.0.1:9876, and the MCP
# server can read from it (read-only tools only, nothing is edited). Returns 0
# when verified, 1 when it could not be verified (the caller decides how loud).
verify_live() {
    step "Final Cut Pro through the MCP server"

    if [[ ! -x "$VENV_PYTHON" ]]; then
        warn "No MCP virtualenv at $VENV_PYTHON — nothing to drive the app with"
        LIVE_STATUS="skipped"; return 1
    fi
    # The same probe setup-mcp.sh uses: an older venv (mcp 1.x) imports `mcp` but
    # not the 2.x server module the check script needs, and would only print a
    # traceback here.
    if ! "$VENV_PYTHON" -c "import mcp.server.mcpserver" 2>/dev/null; then
        warn "The MCP virtualenv at $VENV_DIR has no working mcp 2.x package — run: make install (or make mcp-setup)"
        LIVE_STATUS="skipped"; return 1
    fi
    if ! is_patched; then
        warn "No patched Final Cut Pro at $MODDED_APP — nothing to verify against"
        LIVE_STATUS="skipped"; return 1
    fi

    if ! bridge_listening; then
        if $CHECK_ONLY || $NO_LAUNCH; then
            warn "The patched Final Cut Pro is not running (nothing on 127.0.0.1:$BRIDGE_PORT)."
            info "Open it, then run:  make mcp-check-live"
            LIVE_STATUS="skipped"; return 1
        fi
        if stock_fcp_running; then
            err "The original Final Cut Pro is running. It shares an app identity with the"
            err "patched copy, so opening the patched copy would only switch to the original."
            err "Quit it (Cmd+Q), then run:  make mcp-check-live"
            LIVE_STATUS="failed"; return 1
        fi
        if ! $ASSUME_YES && $INTERACTIVE; then
            local pick
            pick="$(choose "Open \"$APP_NAME\" now and verify it through the MCP server? (read-only; leave it open afterwards)" \
                "Yes — open it and verify" \
                "No — skip; I will run 'make mcp-check-live' later")" || { LIVE_STATUS="skipped"; return 1; }
            [[ "$pick" == "1" ]] || { warn "Live check skipped."; LIVE_STATUS="skipped"; return 1; }
        fi
        info "Opening \"$APP_NAME\" (the first launch can take a while; answer any dialog it shows)…"
        if ! open "$MODDED_APP"; then
            err "macOS refused to open $MODDED_APP"
            LIVE_STATUS="failed"; return 1
        fi
        local waited=0
        printf '  waiting for the bridge on 127.0.0.1:%s (up to %ss) ' "$BRIDGE_PORT" "$LAUNCH_WAIT_SECONDS"
        while ! bridge_listening; do
            sleep 2
            waited=$((waited + 2))
            if (( waited % 10 == 0 )); then printf '.'; fi
            if (( waited >= LAUNCH_WAIT_SECONDS )); then
                printf '\n'
                err "No bridge on 127.0.0.1:$BRIDGE_PORT after ${waited}s."
                err "If Final Cut Pro is showing a dialog, answer it and leave the app open, then run:"
                err "  make mcp-check-live        (SPLICEKIT_LAUNCH_WAIT=300 make install waits longer)"
                LIVE_STATUS="failed"; return 1
            fi
        done
        printf '\n'
        log "Bridge answered after ${waited}s"
    else
        log "Bridge already live on 127.0.0.1:$BRIDGE_PORT"
    fi

    # The check itself keeps retrying bridge_status for a while: the port opens
    # when the app finishes launching, but the main thread can still be busy.
    if "$VENV_PYTHON" "$CHECK_SCRIPT" --live; then
        LIVE_STATUS="verified"; return 0
    fi
    LIVE_STATUS="failed"; return 1
}

# ============================================================
# Run
# ============================================================
printf '%sSpliceKit install%s  %s(%s)%s\n' "$BOLD" "$NC" "$DIM" "$REPO_DIR" "$NC"
printf '  target: %s\n' "$MODDED_APP"
$INTERACTIVE || printf '  %snon-interactive: assuming yes to prompts%s\n' "$DIM" "$NC"

if $CHECK_ONLY; then
    CHECK_OK=true
    ensure_toolchain   || CHECK_OK=false
    ensure_python      || CHECK_OK=false
    check_fcp_version  || CHECK_OK=false
    ensure_patched_app || CHECK_OK=false
    if is_patched; then
        missing="$(missing_audio_helpers | tr '\n' ' ')"
        if [[ -n "${missing// /}" ]]; then
            warn "Audio helper(s) missing from the patched app: ${missing% } — get_audio_levels will report the helper as missing (re-run: make install)"
            CHECK_OK=false
        else
            log "Audio helpers installed: audio-levels, silence-detector, word-aligner"
        fi
    fi
    ensure_mcp         || CHECK_OK=false
    # setup-mcp.sh --check only warns about a missing or stale virtualenv (mcp 1.x
    # imports `mcp` but not the 2.x server module); that is the state the QA run
    # found, so it counts as needing attention here.
    if [[ ! -x "$VENV_PYTHON" ]] || ! "$VENV_PYTHON" -c "import mcp.server.mcpserver" 2>/dev/null; then
        warn "MCP virtualenv missing or stale at $VENV_DIR — re-run: make install"
        CHECK_OK=false
    fi
    # A live check that could not run (app not open) is reported above but is not a
    # failure of the install; one that ran and failed is.
    if ! verify_live && [[ "$LIVE_STATUS" == "failed" ]]; then CHECK_OK=false; fi
    printf '\n'
    if $CHECK_OK; then
        info "Check complete — nothing was changed."
        exit 0
    fi
    warn "Check complete — something above needs attention (nothing was changed)."
    exit 1
fi

# The patcher asks its own yes/no questions (low disk space, an unpatched copy
# left behind by an earlier attempt); forward the no-prompt choice to it.
# (Expanded as ${PATCHER_YES[@]+"${PATCHER_YES[@]}"}: macOS bash 3.2 treats an
# empty array under set -u as an unbound variable.)
PATCHER_YES=()
if $ASSUME_YES || ! $INTERACTIVE; then PATCHER_YES=(--yes); fi

ensure_toolchain
ensure_python
check_fcp_version || true
ensure_patched_app
ensure_mcp
verify_live || true

step "Done"
EXIT_CODE=0
HELPERS_MISSING=""
if is_patched; then
    HELPERS_MISSING="$(missing_audio_helpers | tr '\n' ' ')"
    HELPERS_MISSING="${HELPERS_MISSING% }"
fi
HELPERS_LINE="  - the audio helpers (audio-levels, silence-detector, word-aligner) are in the patched app"
if [[ -n "$HELPERS_MISSING" ]]; then
    HELPERS_LINE="  - NOT installed: audio helper(s) $HELPERS_MISSING (see below)"
fi
case "$LIVE_STATUS" in
    verified)
cat <<EOF

Verified on this Mac:
  - "$APP_NAME" is patched, running, and its bridge answers on 127.0.0.1:9876
$HELPERS_LINE
  - the MCP server (official MCP SDK 2.x) passed its full self-check: every
    tool, resource and prompt over MCP against a stand-in bridge
  - the same server read from the running Final Cut Pro (bridge, ObjC runtime,
    and the timeline as far as an open project allowed — see the check above)

Leave "$APP_NAME" open.
EOF
        ;;
    skipped)
cat <<EOF

Installed and verified offline: "$APP_NAME" is patched, and the MCP server
passed its full self-check (every tool, resource and prompt over MCP).
The live step — reading from the running Final Cut Pro — was skipped, so run
it once the app is open:

  open "$MODDED_APP"        # leave it open
  make mcp-check-live       # read-only proof through the MCP server
EOF
        ;;
    *)
cat <<EOF

Installed and verified offline, but the last step — reading from the running
Final Cut Pro through the MCP server — failed (see above). Quit any original
Final Cut Pro, then:

  open "$MODDED_APP"        # leave it open; answer any dialog it shows
  make mcp-check-live       # read-only proof through the MCP server
EOF
        EXIT_CODE=1
        ;;
esac

if [[ -n "$HELPERS_MISSING" ]]; then
cat <<EOF

NOT installed: the audio helper(s) $HELPERS_MISSING did not build (make deploy:
the compiler output is above, or swiftc was not found), so get_audio_levels (the silence remover, for silence-detector; the transcript's word-edge refiner, for word-aligner)
will report the helper as missing. Fix the build (swiftc comes with the Command Line
Tools: xcode-select --install), then re-run:  make install
EOF
    EXIT_CODE=1
fi

if $CLAUDE_DESKTOP_SKIPPED; then
cat <<EOF

Claude Desktop was NOT configured: it was running while the config had to be
written. Quit it completely (Cmd+Q) and re-run:  make install
EOF
    EXIT_CODE=1
else
cat <<EOF

For Claude to drive Final Cut Pro:
  1. Fully quit Claude Desktop (Cmd+Q) and reopen it so it reloads the config.
  2. Ask Claude to do something in Final Cut Pro.
EOF
fi
cat <<EOF

Check the wiring any time:
  make install-check        # status of every piece, changes nothing
  make mcp-check            # every tool over MCP against a stand-in bridge (no FCP needed)
  make mcp-check-live       # read from the running Final Cut Pro through MCP (read-only)

EOF
exit "$EXIT_CODE"
