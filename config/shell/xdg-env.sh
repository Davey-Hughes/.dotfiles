# XDG Base Directory environment variables — canonical definitions for POSIX
# shells (bash via ~/.bashrc + ~/.profile, zsh via ~/.zshenv).
#
# Fish has its own copy at $XDG_CONFIG_HOME/fish/conf.d/xdg.fish.
# KEEP THE TWO IN SYNC when adding or changing a variable.
#
# Spec: https://specifications.freedesktop.org/basedir-spec/latest/
#
# Sourced, so it has no shebang and shellcheck cannot infer a dialect. Declared
# as `sh` and not `bash`: bash and zsh both source this, so it may only use what
# both accept.
# shellcheck shell=sh

# --- XDG base directories (only set if the session did not already provide them) ---
export XDG_CONFIG_HOME="${XDG_CONFIG_HOME:-$HOME/.config}"
export XDG_DATA_HOME="${XDG_DATA_HOME:-$HOME/.local/share}"
export XDG_STATE_HOME="${XDG_STATE_HOME:-$HOME/.local/state}"
export XDG_CACHE_HOME="${XDG_CACHE_HOME:-$HOME/.cache}"

# --- Per-tool XDG redirects (added incrementally, verified one at a time) ---

# node — REPL history
export NODE_REPL_HISTORY="${NODE_REPL_HISTORY:-$XDG_STATE_HOME/node/repl_history}"

# python — REPL history (Python 3.13+ honors PYTHON_HISTORY)
export PYTHON_HISTORY="${PYTHON_HISTORY:-$XDG_STATE_HOME/python/history}"

# redis-cli — REPL history
export REDISCLI_HISTFILE="${REDISCLI_HISTFILE:-$XDG_DATA_HOME/redis/rediscli_history}"

# psql — query history
export PSQL_HISTORY="${PSQL_HISTORY:-$XDG_STATE_HOME/psql/history}"

# wget — point at an XDG wgetrc that relocates the HSTS database (no env var for it)
export WGETRC="${WGETRC:-$XDG_CONFIG_HOME/wget/wgetrc}"

# ipython
export IPYTHONDIR="${IPYTHONDIR:-$XDG_CONFIG_HOME/ipython}"

# jupyter — use platformdirs (XDG) instead of ~/.jupyter
export JUPYTER_PLATFORM_DIRS="${JUPYTER_PLATFORM_DIRS:-1}"

# npm — relocate cache and user config out of $HOME
export NPM_CONFIG_CACHE="${NPM_CONFIG_CACHE:-$XDG_CACHE_HOME/npm}"
export NPM_CONFIG_USERCONFIG="${NPM_CONFIG_USERCONFIG:-$XDG_CONFIG_HOME/npm/npmrc}"

# dotnet
export DOTNET_CLI_HOME="${DOTNET_CLI_HOME:-$XDG_DATA_HOME/dotnet}"

# rust — CARGO_HOME (registry cache, bins, credentials) + RUSTUP_HOME (toolchains).
# Replaces sourcing ~/.cargo/env, whose generated content hardcodes $HOME/.cargo/bin.
export CARGO_HOME="${CARGO_HOME:-$XDG_DATA_HOME/cargo}"
export RUSTUP_HOME="${RUSTUP_HOME:-$XDG_DATA_HOME/rustup}"
case ":$PATH:" in *":$CARGO_HOME/bin:"*) ;; *) export PATH="$CARGO_HOME/bin:$PATH" ;; esac

# go
export GOPATH="${GOPATH:-$XDG_DATA_HOME/go}"
case ":$PATH:" in *":$GOPATH/bin:"*) ;; *) export PATH="$GOPATH/bin:$PATH" ;; esac

# less — pager search history
export LESSHISTFILE="${LESSHISTFILE:-$XDG_STATE_HOME/less/history}"

# azure cli
export AZURE_CONFIG_DIR="${AZURE_CONFIG_DIR:-$XDG_CONFIG_HOME/azure}"

# aws cli
export AWS_CONFIG_FILE="${AWS_CONFIG_FILE:-$XDG_CONFIG_HOME/aws/config}"
export AWS_SHARED_CREDENTIALS_FILE="${AWS_SHARED_CREDENTIALS_FILE:-$XDG_CONFIG_HOME/aws/credentials}"

# pm2 (node process manager)
export PM2_HOME="${PM2_HOME:-$XDG_DATA_HOME/pm2}"

# ts-node — REPL history
export TS_NODE_HISTORY="${TS_NODE_HISTORY:-$XDG_STATE_HOME/ts-node/history}"

# bun — home (global bins under $BUN_INSTALL/bin) + install cache split into XDG cache
export BUN_INSTALL="${BUN_INSTALL:-$XDG_DATA_HOME/bun}"
export BUN_INSTALL_CACHE_DIR="${BUN_INSTALL_CACHE_DIR:-$XDG_CACHE_HOME/bun}"
case ":$PATH:" in *":$BUN_INSTALL/bin:"*) ;; *) export PATH="$BUN_INSTALL/bin:$PATH" ;; esac

# rubygems — relocate the API source-index spec cache (~/.gem/specs)
export GEM_SPEC_CACHE="${GEM_SPEC_CACHE:-$XDG_CACHE_HOME/gem}"

# Codex uses one home for configuration and state.
export CODEX_HOME="${CODEX_HOME:-$XDG_CONFIG_HOME/codex}"

# OpenClaw — split along XDG lines instead of one ~/.openclaw: the config file
# under XDG config, everything else (state database, sessions, credentials,
# agent workspace, logs) under XDG data. The config dir must stay a REAL
# directory: OpenClaw replaces openclaw.json by atomic rename and refuses a
# symlinked parent. Tracked fragments are stowed in beside it and pulled in
# with $include; they resolve into this checkout, which OPENCLAW_INCLUDE_ROOTS
# admits (read-only to OpenClaw). See the OpenClaw section of the README.
export OPENCLAW_CONFIG_PATH="${OPENCLAW_CONFIG_PATH:-$XDG_CONFIG_HOME/openclaw/openclaw.json}"
export OPENCLAW_STATE_DIR="${OPENCLAW_STATE_DIR:-$XDG_DATA_HOME/openclaw}"
export OPENCLAW_INCLUDE_ROOTS="${OPENCLAW_INCLUDE_ROOTS:-$HOME/.dotfiles/config/openclaw}"

# Claude Code — point its config dir at the stowed XDG copy (mirrors
# config/fish/conf.d/xdg.fish so bash & zsh behave the same as fish). Guarded on
# the dir existing so a machine without the stowed config keeps using ~/.claude
# instead of pointing at an empty dir.
if [ -d "$XDG_CONFIG_HOME/.claude" ]; then
  export CLAUDE_CONFIG_DIR="${CLAUDE_CONFIG_DIR:-$XDG_CONFIG_HOME/.claude}"
fi
# antigravity (agy) — no variable moves its ~/.gemini; the wrappers
# os/{arch,macos}/home/.local/bin/agy pass its --gemini_dir flag instead. herdr does
# not know the flag, so ANTIGRAVITY_CLI_CONFIG_DIR, which only herdr reads,
# tells `herdr integration install antigravity-cli` where agy's hooks.json is.
# Guarded on the dir existing: agy creates it only where the wrapper runs it,
# and anywhere else herdr's own default, ~/.gemini/config, is right.
if [ -d "$XDG_CONFIG_HOME/.gemini/config" ]; then
  export ANTIGRAVITY_CLI_CONFIG_DIR="${ANTIGRAVITY_CLI_CONFIG_DIR:-$XDG_CONFIG_HOME/.gemini/config}"
fi

# android — the SDK, plus the tools' user dir (AVDs, adb keys, caches) that
# would otherwise sit in ~/Android/Sdk and ~/.android. Set unconditionally,
# unlike everything above: Arch's android-sdk-cmdline-tools-latest ships a
# /etc/profile.d snippet exporting ANDROID_HOME=/opt/android-sdk, so a
# ${VAR:-default} guard would keep that value — and /opt holds only
# cmdline-tools, none of the platforms, NDKs or system images.
#
# ANDROID_USER_HOME is the modern name and the newer tools honour it, but the
# emulator (37.1.11) still only searches $ANDROID_AVD_HOME, $ANDROID_SDK_HOME
# and $HOME/.android — hence the two extra variables rather than the one.
export ANDROID_HOME="$XDG_DATA_HOME/android-sdk"
export ANDROID_SDK_ROOT="$ANDROID_HOME"
export ANDROID_USER_HOME="$XDG_DATA_HOME/android"
export ANDROID_EMULATOR_HOME="$ANDROID_USER_HOME"
export ANDROID_AVD_HOME="$ANDROID_USER_HOME/avd"

# --- Non-XDG shell behaviour (kept here so ~/.zshenv sets it before /etc/zshrc) ---

# macOS Terminal.app / zsh: stop it writing per-session restore files to
# ~/.zsh_sessions. Harmless on Linux and other shells (they ignore it).
export SHELL_SESSIONS_DISABLE=1
