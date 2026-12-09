#!/usr/bin/env bash
set -euo pipefail

REPO_OWNER="notCorwin"
REPO_NAME="Mac-AltTab"
REPO_URL="https://github.com/${REPO_OWNER}/${REPO_NAME}.git"
API_BASE="https://api.github.com/repos/${REPO_OWNER}/${REPO_NAME}"

APP_NAME="MacAltTab"
DISPLAY_NAME="Mac AltTab"
BUNDLE_ID="com.local.MacAltTab"
MIN_MACOS_MAJOR=14

INSTALL_DIR="${INSTALL_DIR:-/Applications}"
MODE="auto"       # auto | release | source
VERSION=""
LAUNCH_APP=1
UNINSTALL=0

TMP_DIR=""
MOUNT_DIR=""

info() {
    printf '==> %s\n' "$*"
}

warn() {
    printf 'Warning: %s\n' "$*" >&2
}

die() {
    printf 'Error: %s\n' "$*" >&2
    exit 1
}

usage() {
    cat <<EOF
${DISPLAY_NAME} installer

Usage:
  ./scripts/install.sh [options]
  curl -fsSL https://raw.githubusercontent.com/${REPO_OWNER}/${REPO_NAME}/main/scripts/install.sh | bash
  curl -fsSL https://raw.githubusercontent.com/${REPO_OWNER}/${REPO_NAME}/main/scripts/install.sh | bash -s -- [options]

Options:
  --release, --from-release   Download and install from GitHub Releases
  --source,  --from-source    Build from source (local checkout if present, otherwise git clone)
  --version <tag>             Install a specific release tag (e.g. v1.0.0) or git ref with --source
  --dir <path>                Target Applications directory (default: /Applications)
  --no-launch                 Install without launching ${DISPLAY_NAME} afterwards
  --uninstall                 Quit and remove ${APP_NAME}.app from the target directory
  -h, --help                  Show this help message

Environment variables:
  INSTALL_DIR                 Default target directory (overridden by --dir)
  CODESIGN_IDENTITY           Optional codesign identity when building from source
  GITHUB_TOKEN                Optional GitHub token for release API requests
EOF
}

cleanup() {
    if [[ -n "$MOUNT_DIR" && -d "$MOUNT_DIR" ]]; then
        hdiutil detach "$MOUNT_DIR" -quiet 2>/dev/null || hdiutil detach "$MOUNT_DIR" -force -quiet 2>/dev/null || true
    fi
    if [[ -n "$TMP_DIR" && -d "$TMP_DIR" ]]; then
        rm -rf "$TMP_DIR"
    fi
}
trap cleanup EXIT

parse_args() {
    while [[ $# -gt 0 ]]; do
        case "$1" in
            --release|--from-release)
                MODE="release"
                shift
                ;;
            --source|--from-source)
                MODE="source"
                shift
                ;;
            --version)
                [[ $# -ge 2 ]] || die "--version requires an argument"
                VERSION="$2"
                shift 2
                ;;
            --version=*)
                VERSION="${1#*=}"
                [[ -n "$VERSION" ]] || die "--version requires a non-empty value"
                shift
                ;;
            --dir|--install-dir)
                [[ $# -ge 2 ]] || die "$1 requires an argument"
                INSTALL_DIR="$2"
                shift 2
                ;;
            --dir=*|--install-dir=*)
                INSTALL_DIR="${1#*=}"
                [[ -n "$INSTALL_DIR" ]] || die "--dir requires a non-empty value"
                shift
                ;;
            --no-launch)
                LAUNCH_APP=0
                shift
                ;;
            --uninstall)
                UNINSTALL=1
                shift
                ;;
            -h|--help)
                usage
                exit 0
                ;;
            *)
                die "Unknown option: $1 (run with --help for usage)"
                ;;
        esac
    done
}

check_macos() {
    if [[ "$(uname -s)" != "Darwin" ]]; then
        die "${DISPLAY_NAME} only supports macOS."
    fi

    local macos_ver macos_major
    macos_ver="$(sw_vers -productVersion 2>/dev/null || echo "")"
    macos_major="${macos_ver%%.*}"
    if [[ -n "$macos_major" && "$macos_major" -lt "$MIN_MACOS_MAJOR" ]]; then
        die "${DISPLAY_NAME} requires macOS ${MIN_MACOS_MAJOR}.0 or later (detected ${macos_ver})."
    fi
}

require_cmd() {
    command -v "$1" >/dev/null 2>&1 || die "Required command '$1' not found.${2:+ $2}"
}

detect_local_repo() {
    local script_path="${BASH_SOURCE[0]:-}"
    if [[ -z "$script_path" || ! -f "$script_path" ]]; then
        return 1
    fi
    local script_dir candidate
    script_dir="$(cd "$(dirname "$script_path")" && pwd)"
    for candidate in "$(cd "${script_dir}/.." && pwd)" "$script_dir"; do
        if [[ -f "${candidate}/Package.swift" && -f "${candidate}/scripts/build_app.sh" ]]; then
            printf '%s\n' "$candidate"
            return 0
        fi
    done
    return 1
}

needs_sudo_for_install() {
    local target_app="$1"
    if [[ -e "$target_app" ]]; then
        [[ ! -w "$target_app" || ! -w "$INSTALL_DIR" ]]
        return
    fi
    if [[ -d "$INSTALL_DIR" ]]; then
        [[ ! -w "$INSTALL_DIR" ]]
        return
    fi
    local parent_dir
    parent_dir="$(dirname "$INSTALL_DIR")"
    [[ ! -w "$parent_dir" ]]
}

run_privileged() {
    local use_sudo="$1"
    shift
    if [[ "$use_sudo" -eq 1 ]]; then
        if [[ ! -t 0 ]] && ! sudo -n true 2>/dev/null; then
            die "Administrator permission is required to modify '${INSTALL_DIR}', but stdin is not interactive. Re-run with '--dir \"\$HOME/Applications\"' or run the script interactively."
        fi
        sudo "$@"
    else
        "$@"
    fi
}

stop_running_app() {
    local target_app="${1:-}"
    local pids=""

    if [[ -n "$target_app" ]]; then
        pids="$(pgrep -f "^${target_app}/Contents/MacOS/${APP_NAME}" 2>/dev/null || true)"
    else
        pids="$(pgrep -x "$APP_NAME" 2>/dev/null || true)"
    fi

    if [[ -z "$pids" ]]; then
        return 0
    fi

    info "Stopping running ${DISPLAY_NAME}..."
    if [[ -z "$target_app" ]]; then
        osascript -e "tell application id \"${BUNDLE_ID}\" to quit" >/dev/null 2>&1 || true
    else
        kill -TERM $pids 2>/dev/null || true
    fi

    local i
    for i in 1 2 3 4 5 6; do
        if [[ -n "$target_app" ]]; then
            pids="$(pgrep -f "^${target_app}/Contents/MacOS/${APP_NAME}" 2>/dev/null || true)"
        else
            pids="$(pgrep -x "$APP_NAME" 2>/dev/null || true)"
        fi
        [[ -z "$pids" ]] && return 0
        sleep 0.5
    done

    kill -TERM $pids 2>/dev/null || true
    sleep 1

    if [[ -n "$target_app" ]]; then
        pids="$(pgrep -f "^${target_app}/Contents/MacOS/${APP_NAME}" 2>/dev/null || true)"
    else
        pids="$(pgrep -x "$APP_NAME" 2>/dev/null || true)"
    fi
    if [[ -n "$pids" ]]; then
        kill -KILL $pids 2>/dev/null || true
        sleep 0.5
    fi
}

install_app_bundle() {
    local source_app="$1"
    local target_app="${INSTALL_DIR}/${APP_NAME}.app"
    local use_sudo=0

    [[ -d "$source_app" ]] || die "App bundle not found at: ${source_app}"

    if needs_sudo_for_install "$target_app"; then
        use_sudo=1
        info "Administrator permission required to write to ${INSTALL_DIR}"
    fi

    if [[ "$LAUNCH_APP" -eq 1 ]]; then
        stop_running_app
    else
        stop_running_app "$target_app"
    fi

    info "Installing ${APP_NAME}.app to ${INSTALL_DIR}..."
    run_privileged "$use_sudo" mkdir -p "$INSTALL_DIR"
    if [[ -e "$target_app" ]]; then
        run_privileged "$use_sudo" rm -rf "$target_app"
    fi
    run_privileged "$use_sudo" ditto "$source_app" "$target_app"
    run_privileged "$use_sudo" xattr -dr com.apple.quarantine "$target_app" 2>/dev/null || true

    local installed_version=""
    if [[ -f "${target_app}/Contents/Info.plist" ]]; then
        installed_version="$(/usr/libexec/PlistBuddy -c "Print :CFBundleShortVersionString" "${target_app}/Contents/Info.plist" 2>/dev/null || true)"
    fi

    if [[ -n "$installed_version" ]]; then
        info "Installed ${DISPLAY_NAME} v${installed_version} at ${target_app}"
    else
        info "Installed ${DISPLAY_NAME} at ${target_app}"
    fi

    if [[ "$LAUNCH_APP" -eq 1 ]]; then
        info "Launching ${DISPLAY_NAME}..."
        open "$target_app"
    fi

    cat <<EOF

Done!
- App path: ${target_app}
- Reopen Settings anytime: open "${target_app}"
- Required permission: System Settings -> Privacy & Security -> Accessibility
- Optional permission: System Settings -> Privacy & Security -> Screen & System Audio Recording (for window thumbnails)
EOF
}

uninstall_app() {
    local target_app="${INSTALL_DIR}/${APP_NAME}.app"
    stop_running_app "$target_app"

    if [[ ! -e "$target_app" ]]; then
        info "${target_app} is not installed."
        return 0
    fi

    local use_sudo=0
    if needs_sudo_for_install "$target_app"; then
        use_sudo=1
        info "Administrator permission required to remove ${target_app}"
    fi

    info "Removing ${target_app}..."
    run_privileged "$use_sudo" rm -rf "$target_app"
    info "Uninstalled ${DISPLAY_NAME}."
}

github_curl() {
    if [[ -n "${GITHUB_TOKEN:-}" ]]; then
        curl -fsSL \
            -H "Accept: application/vnd.github+json" \
            -H "Authorization: Bearer ${GITHUB_TOKEN}" \
            "$@"
    else
        curl -fsSL \
            -H "Accept: application/vnd.github+json" \
            "$@"
    fi
}

extract_asset_url() {
    local json="$1"
    local ext="$2"
    { printf '%s\n' "$json" | grep -Eo "\"browser_download_url\"[[:space:]]*:[[:space:]]*\"[^\"]+\\.${ext}\"" || true; } \
        | awk 'NR == 1 { sub(/^"browser_download_url"[[:space:]]*:[[:space:]]*"/, ""); sub(/"$/, ""); print }'
}

extract_tag_name() {
    local json="$1"
    { printf '%s\n' "$json" | grep -Eo '"tag_name"[[:space:]]*:[[:space:]]*"[^"]+"' || true; } \
        | awk 'NR == 1 { sub(/^"tag_name"[[:space:]]*:[[:space:]]*"/, ""); sub(/"$/, ""); print }'
}

install_from_release() {
    require_cmd curl
    require_cmd hdiutil
    require_cmd ditto

    local api_url release_json tag_name asset_url
    if [[ -n "$VERSION" ]]; then
        local normalized_tag="$VERSION"
        [[ "$normalized_tag" == v* ]] || normalized_tag="v${normalized_tag}"
        info "Fetching release metadata for ${normalized_tag}..."
        api_url="${API_BASE}/releases/tags/${normalized_tag}"
        if ! release_json="$(github_curl "$api_url" 2>/dev/null)"; then
            if [[ "$normalized_tag" != "$VERSION" ]]; then
                api_url="${API_BASE}/releases/tags/${VERSION}"
                release_json="$(github_curl "$api_url")" || die "Release '${VERSION}' not found on GitHub."
            else
                die "Release '${VERSION}' not found on GitHub."
            fi
        fi
    else
        info "Fetching latest release metadata from GitHub..."
        api_url="${API_BASE}/releases/latest"
        release_json="$(github_curl "$api_url" 2>/dev/null)" || release_json=""
    fi

    tag_name=""
    asset_url=""
    if [[ -n "$release_json" ]]; then
        tag_name="$(extract_tag_name "$release_json" || true)"
        asset_url="$(extract_asset_url "$release_json" "dmg" || true)"
        if [[ -z "$asset_url" ]]; then
            asset_url="$(extract_asset_url "$release_json" "zip" || true)"
        fi
    fi

    # Fallback when the GitHub API is rate-limited
    if [[ -z "$asset_url" && -z "$VERSION" ]]; then
        local latest_url
        latest_url="$(curl -fsSLI -o /dev/null -w '%{url_effective}' "https://github.com/${REPO_OWNER}/${REPO_NAME}/releases/latest" 2>/dev/null || true)"
        if [[ "$latest_url" == */releases/tag/* ]]; then
            tag_name="${latest_url##*/releases/tag/}"
            asset_url="https://github.com/${REPO_OWNER}/${REPO_NAME}/releases/download/${tag_name}/${REPO_NAME}-${tag_name}.dmg"
        fi
    fi

    [[ -n "$asset_url" ]] || die "Could not find a downloadable .dmg or .zip asset in GitHub Releases."

    TMP_DIR="$(mktemp -d)"
    local filename="${asset_url##*/}"
    local download_path="${TMP_DIR}/${filename}"

    info "Downloading ${tag_name:-latest} (${filename})..."
    curl -fL --progress-bar "$asset_url" -o "$download_path"

    local source_app=""
    case "$filename" in
        *.dmg)
            MOUNT_DIR="${TMP_DIR}/mnt"
            mkdir -p "$MOUNT_DIR"
            info "Mounting disk image..."
            hdiutil attach -nobrowse -readonly -mountpoint "$MOUNT_DIR" "$download_path" >/dev/null
            if [[ -d "${MOUNT_DIR}/${APP_NAME}.app" ]]; then
                source_app="${MOUNT_DIR}/${APP_NAME}.app"
            else
                source_app="$(find "$MOUNT_DIR" -maxdepth 2 -name "*.app" -type d | head -n 1)"
            fi
            ;;
        *.zip)
            local extract_dir="${TMP_DIR}/extract"
            mkdir -p "$extract_dir"
            info "Extracting archive..."
            ditto -x -k "$download_path" "$extract_dir"
            if [[ -d "${extract_dir}/${APP_NAME}.app" ]]; then
                source_app="${extract_dir}/${APP_NAME}.app"
            else
                source_app="$(find "$extract_dir" -maxdepth 2 -name "*.app" -type d | head -n 1)"
            fi
            ;;
        *)
            die "Unsupported release asset format: ${filename}"
            ;;
    esac

    [[ -n "$source_app" && -d "$source_app" ]] || die "No .app bundle found inside ${filename}."
    install_app_bundle "$source_app"
}

install_from_source() {
    require_cmd swift "Install Xcode Command Line Tools with: xcode-select --install"
    require_cmd iconutil
    require_cmd codesign
    require_cmd ditto

    local repo_dir=""
    if [[ -z "$VERSION" ]] && repo_dir="$(detect_local_repo)"; then
        info "Building ${DISPLAY_NAME} from local repository (${repo_dir})..."
    else
        require_cmd git "Install Xcode Command Line Tools with: xcode-select --install"
        TMP_DIR="$(mktemp -d)"
        repo_dir="${TMP_DIR}/${REPO_NAME}"
        if [[ -n "$VERSION" ]]; then
            info "Cloning ${REPO_OWNER}/${REPO_NAME} (${VERSION})..."
            git clone --depth 1 --branch "$VERSION" "$REPO_URL" "$repo_dir"
        else
            info "Cloning ${REPO_OWNER}/${REPO_NAME}..."
            git clone --depth 1 "$REPO_URL" "$repo_dir"
        fi
    fi

    bash "${repo_dir}/scripts/build_app.sh"
    install_app_bundle "${repo_dir}/build/${APP_NAME}.app"
}

main() {
    parse_args "$@"
    if [[ "$INSTALL_DIR" != "/" ]]; then
        INSTALL_DIR="${INSTALL_DIR%/}"
    fi
    check_macos

    if [[ "$UNINSTALL" -eq 1 ]]; then
        uninstall_app
        exit 0
    fi

    if [[ "$MODE" == "auto" ]]; then
        if [[ -n "$VERSION" ]]; then
            MODE="release"
        elif detect_local_repo >/dev/null; then
            MODE="source"
        else
            MODE="release"
        fi
    fi

    case "$MODE" in
        source)
            install_from_source
            ;;
        release)
            install_from_release
            ;;
        *)
            die "Invalid mode: ${MODE}"
            ;;
    esac
}

main "$@"
