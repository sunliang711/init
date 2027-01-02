#!/usr/bin/env bash
set -euo pipefail

SCRIPT_NAME="${0##*/}"
DEFAULT_DROPIN_FILE="/etc/systemd/journald.conf.d/99-limit.conf"
MAIN_CONF="/etc/systemd/journald.conf"

DROPIN_FILE="${DEFAULT_DROPIN_FILE}"
MAX_USE="500M"
MAX_FILE_SIZE="50M"
KEEP_FREE="2G"
MAX_RETENTION="1month"
RUNTIME_MAX_USE=""
EXPLICIT_MAX_FILE_SIZE=0

DRY_RUN=0
DO_VACUUM=1
DO_RESTART=1
BACKUP=1

log() {
    printf '%s\n' "$*"
}

warn() {
    printf 'WARN: %s\n' "$*" >&2
}

die() {
    printf 'ERROR: %s\n' "$*" >&2
    exit 1
}

quote_cmd() {
    local arg
    printf '+'
    for arg in "$@"; do
        printf ' %q' "${arg}"
    done
    printf '\n'
}

require_arg() {
    if [ "$#" -lt 2 ] || [ -z "${2:-}" ]; then
        die "Option $1 requires a value"
    fi
}

require_command() {
    local cmd
    for cmd in "$@"; do
        command -v "${cmd}" >/dev/null 2>&1 || die "Required command not found: ${cmd}"
    done
}

require_linux() {
    [ "$(uname -s)" = "Linux" ] || die "This action only runs on Linux (use --dry-run to preview)."
}

require_root() {
    [ "${EUID}" -eq 0 ] || die "Root privilege is required (use sudo or --dry-run)."
}

usage() {
    cat <<EOF
Usage:
  ${SCRIPT_NAME} [apply] [OPTIONS]
  ${SCRIPT_NAME} status [OPTIONS]
  ${SCRIPT_NAME} reset [OPTIONS]
  ${SCRIPT_NAME} help

Configure systemd-journald disk and retention limits via a drop-in file.

Commands:
  apply                    Write drop-in limit config, restart journald, and vacuum (default)
  status                   Show current journal disk usage and effective config
  reset                    Remove the managed drop-in file and restart journald
  help                     Show this help message

Options (apply):
  --max-use SIZE           SystemMaxUse limit (e.g. 500M, 1G, 10%). Default: ${MAX_USE}
  --max-file-size SIZE     SystemMaxFileSize limit, or "none" to omit. Default: ${MAX_FILE_SIZE}
  --keep-free SIZE         SystemKeepFree limit, or "none" to omit. Default: ${KEEP_FREE}
  --max-retention TIME     MaxRetentionSec limit (e.g. 1month, 14d), or "none". Default: ${MAX_RETENTION}
  --runtime-max-use SIZE   RuntimeMaxUse limit for /run/log/journal (optional)
  --config PATH            Drop-in config path. Default: ${DEFAULT_DROPIN_FILE}
  --no-vacuum              Do not run journalctl --vacuum-* after applying
  --no-restart             Do not restart systemd-journald after writing config
  --no-backup              Do not back up an existing drop-in file before overwriting
  --dry-run                Print generated config and planned commands without modifying files
  -h, --help               Show this help message

Options (status / reset):
  --config PATH            Drop-in config path. Default: ${DEFAULT_DROPIN_FILE}
  --no-restart             (reset) Do not restart systemd-journald after removing config
  --dry-run                (reset) Print planned removal without modifying files

Examples:
  ${SCRIPT_NAME} --dry-run
  sudo ${SCRIPT_NAME}
  sudo ${SCRIPT_NAME} apply --max-use 1G --max-file-size 100M --max-retention 30d
  sudo ${SCRIPT_NAME} --max-use 200M --max-retention none --no-vacuum
  ${SCRIPT_NAME} status
  sudo ${SCRIPT_NAME} reset
EOF
}

normalize_size_value() {
    local flag="$1"
    local raw="$2"
    local lower_raw

    lower_raw="$(printf '%s' "${raw}" | tr '[:upper:]' '[:lower:]')"
    case "${lower_raw}" in
        none | off)
            printf '\n'
            return 0
            ;;
    esac

    if [[ "${raw}" =~ ^([1-9][0-9]*)([kKmMgGtT]?)$ ]]; then
        local num="${BASH_REMATCH[1]}"
        local unit="${BASH_REMATCH[2]}"
        unit="$(printf '%s' "${unit}" | tr '[:lower:]' '[:upper:]')"
        printf '%s%s\n' "${num}" "${unit}"
        return 0
    fi

    if [[ "${raw}" =~ ^([1-9][0-9]?)%$|^100%$ ]]; then
        printf '%s\n' "${raw}"
        return 0
    fi

    die "Invalid size for ${flag}: ${raw} (expected e.g. 500M, 2G, 10%, or none)"
}

size_to_bytes() {
    local value="$1"
    if [[ "${value}" =~ ^([1-9][0-9]*)([KMGT]?)$ ]]; then
        local num="${BASH_REMATCH[1]}"
        local unit="${BASH_REMATCH[2]}"
        case "${unit}" in
            "") printf '%s\n' "${num}" ;;
            K) printf '%s\n' "$((num * 1024))" ;;
            M) printf '%s\n' "$((num * 1024 * 1024))" ;;
            G) printf '%s\n' "$((num * 1024 * 1024 * 1024))" ;;
            T) printf '%s\n' "$((num * 1024 * 1024 * 1024 * 1024))" ;;
        esac
        return 0
    fi
    return 1
}

normalize_retention_value() {
    local raw="$1"
    local lower_raw

    lower_raw="$(printf '%s' "${raw}" | tr '[:upper:]' '[:lower:]')"
    case "${lower_raw}" in
        none | off)
            printf '\n'
            return 0
            ;;
    esac

    if [[ ! "${raw}" =~ ^[1-9][0-9]*([a-zA-Z]+)?$ ]]; then
        die "Invalid duration for --max-retention: ${raw} (expected e.g. 1month, 14d, 2weeks, or none)"
    fi

    if command -v systemd-analyze >/dev/null 2>&1; then
        systemd-analyze timespan "${raw}" >/dev/null 2>&1 ||
            die "Invalid systemd timespan for --max-retention: ${raw}"
    fi

    printf '%s\n' "${raw}"
}

validate_dropin_path() {
    local path="$1"

    if [ -z "${path}" ] || [[ "${path}" != /* ]] || [ "${path}" = "/" ]; then
        die "Config path must be a valid absolute file path: ${path}"
    fi

    if [[ "${path}" != *.conf ]]; then
        die "Drop-in config path must end with .conf: ${path}"
    fi

    if [ -L "${path}" ]; then
        die "Config path must not be a symbolic link: ${path}"
    fi

    if [ -d "${path}" ]; then
        die "Config path is a directory: ${path}"
    fi
}

adjust_file_size_against_max_use() {
    local max_use_bytes=""
    local file_size_bytes=""

    [ -n "${MAX_USE}" ] || return 0
    [ -n "${MAX_FILE_SIZE}" ] || return 0

    max_use_bytes="$(size_to_bytes "${MAX_USE}" || true)"
    file_size_bytes="$(size_to_bytes "${MAX_FILE_SIZE}" || true)"
    [ -n "${max_use_bytes}" ] || return 0
    [ -n "${file_size_bytes}" ] || return 0

    if [ "${file_size_bytes}" -gt "${max_use_bytes}" ]; then
        if [ "${EXPLICIT_MAX_FILE_SIZE}" -eq 1 ]; then
            die "--max-file-size (${MAX_FILE_SIZE}) cannot be larger than --max-use (${MAX_USE})"
        fi
        # Omit default SystemMaxFileSize when user sets a smaller --max-use so systemd picks 1/8 automatically.
        MAX_FILE_SIZE=""
    fi
}

render_config() {
    printf '# Managed by tools/journald-limit.sh\n'
    printf '[Journal]\n'
    [ -n "${MAX_USE}" ] && printf 'SystemMaxUse=%s\n' "${MAX_USE}"
    [ -n "${MAX_FILE_SIZE}" ] && printf 'SystemMaxFileSize=%s\n' "${MAX_FILE_SIZE}"
    [ -n "${KEEP_FREE}" ] && printf 'SystemKeepFree=%s\n' "${KEEP_FREE}"
    [ -n "${MAX_RETENTION}" ] && printf 'MaxRetentionSec=%s\n' "${MAX_RETENTION}"
    [ -n "${RUNTIME_MAX_USE}" ] && printf 'RuntimeMaxUse=%s\n' "${RUNTIME_MAX_USE}"
    return 0
}

parse_apply_args() {
    while [ "$#" -gt 0 ]; do
        case "$1" in
            --max-use)
                require_arg "$@"
                MAX_USE="$(normalize_size_value "$1" "$2")"
                shift 2
                ;;
            --max-use=*)
                MAX_USE="$(normalize_size_value "--max-use" "${1#*=}")"
                shift
                ;;
            --max-file-size)
                require_arg "$@"
                MAX_FILE_SIZE="$(normalize_size_value "$1" "$2")"
                EXPLICIT_MAX_FILE_SIZE=1
                shift 2
                ;;
            --max-file-size=*)
                MAX_FILE_SIZE="$(normalize_size_value "--max-file-size" "${1#*=}")"
                EXPLICIT_MAX_FILE_SIZE=1
                shift
                ;;
            --keep-free)
                require_arg "$@"
                KEEP_FREE="$(normalize_size_value "$1" "$2")"
                shift 2
                ;;
            --keep-free=*)
                KEEP_FREE="$(normalize_size_value "--keep-free" "${1#*=}")"
                shift
                ;;
            --max-retention)
                require_arg "$@"
                MAX_RETENTION="$(normalize_retention_value "$2")"
                shift 2
                ;;
            --max-retention=*)
                MAX_RETENTION="$(normalize_retention_value "${1#*=}")"
                shift
                ;;
            --runtime-max-use)
                require_arg "$@"
                RUNTIME_MAX_USE="$(normalize_size_value "$1" "$2")"
                shift 2
                ;;
            --runtime-max-use=*)
                RUNTIME_MAX_USE="$(normalize_size_value "--runtime-max-use" "${1#*=}")"
                shift
                ;;
            --config)
                require_arg "$@"
                DROPIN_FILE="$2"
                shift 2
                ;;
            --config=*)
                DROPIN_FILE="${1#*=}"
                shift
                ;;
            --no-vacuum)
                DO_VACUUM=0
                shift
                ;;
            --no-restart)
                DO_RESTART=0
                shift
                ;;
            --no-backup)
                BACKUP=0
                shift
                ;;
            --dry-run)
                DRY_RUN=1
                shift
                ;;
            -h | --help)
                usage
                exit 0
                ;;
            *)
                die "Unknown option: $1"
                ;;
        esac
    done

    validate_dropin_path "${DROPIN_FILE}"
    adjust_file_size_against_max_use

    if [ -z "${MAX_USE}" ] && [ -z "${MAX_FILE_SIZE}" ] && [ -z "${KEEP_FREE}" ] && [ -z "${MAX_RETENTION}" ] && [ -z "${RUNTIME_MAX_USE}" ]; then
        die "All journald limit parameters are empty; nothing to configure (use 'reset' to remove limits)."
    fi
}

parse_common_args() {
    while [ "$#" -gt 0 ]; do
        case "$1" in
            --config)
                require_arg "$@"
                DROPIN_FILE="$2"
                shift 2
                ;;
            --config=*)
                DROPIN_FILE="${1#*=}"
                shift
                ;;
            --no-restart)
                DO_RESTART=0
                shift
                ;;
            --dry-run)
                DRY_RUN=1
                shift
                ;;
            -h | --help)
                usage
                exit 0
                ;;
            *)
                die "Unknown option: $1"
                ;;
        esac
    done

    validate_dropin_path "${DROPIN_FILE}"
}

cmd_apply() {
    local dropin_dir
    local tmp_file
    local config_changed=1

    parse_apply_args "$@"
    dropin_dir="${DROPIN_FILE%/*}"

    if [ "${DRY_RUN}" -eq 1 ]; then
        log "Dry-run config for ${DROPIN_FILE}:"
        render_config
        log ""
        log "Dry-run commands:"
        quote_cmd mkdir -p "${dropin_dir}"
        quote_cmd install -m 0644 "<tmpfile>" "${DROPIN_FILE}"
        if [ "${DO_RESTART}" -eq 1 ]; then
            quote_cmd systemctl restart systemd-journald
        fi
        if [ "${DO_VACUUM}" -eq 1 ]; then
            if [ -n "${MAX_USE}" ] && [[ "${MAX_USE}" != *% ]]; then
                quote_cmd journalctl --vacuum-size="${MAX_USE}"
            fi
            if [ -n "${MAX_RETENTION}" ]; then
                quote_cmd journalctl --vacuum-time="${MAX_RETENTION}"
            fi
        fi
        return 0
    fi

    require_linux
    require_root
    require_command install mkdir mktemp date cmp systemctl journalctl

    tmp_file="$(mktemp)"
    trap 'rm -f "${tmp_file:-}"' RETURN
    render_config >"${tmp_file}"

    if [ -f "${DROPIN_FILE}" ] && cmp -s "${tmp_file}" "${DROPIN_FILE}"; then
        config_changed=0
        log "Configuration already up to date: ${DROPIN_FILE}"
    else
        mkdir -p "${dropin_dir}"
        if [ -f "${DROPIN_FILE}" ] && [ "${BACKUP}" -eq 1 ]; then
            local backup_file="${DROPIN_FILE}.bak.$(date +%Y%m%d%H%M%S)"
            cp -a "${DROPIN_FILE}" "${backup_file}"
            log "Backed up existing config to ${backup_file}"
        fi
        install -m 0644 "${tmp_file}" "${DROPIN_FILE}"
        log "Wrote journald limit config: ${DROPIN_FILE}"
    fi

    if [ "${config_changed}" -eq 1 ] && [ "${DO_RESTART}" -eq 1 ]; then
        systemctl restart systemd-journald
        log "Restarted systemd-journald."
    fi

    if [ "${DO_VACUUM}" -eq 1 ]; then
        if [ -n "${MAX_USE}" ]; then
            if [[ "${MAX_USE}" == *% ]]; then
                warn "Skipping --vacuum-size because --max-use is percentage-based (${MAX_USE}); systemd-journald enforces it on rotation."
            else
                journalctl --vacuum-size="${MAX_USE}"
            fi
        fi
        if [ -n "${MAX_RETENTION}" ]; then
            journalctl --vacuum-time="${MAX_RETENTION}"
        fi
    fi

    journalctl --disk-usage
    rm -f "${tmp_file:-}"
    trap - RETURN
}

cmd_status() {
    local dropin_dir
    parse_common_args "$@"
    dropin_dir="${DROPIN_FILE%/*}"

    if command -v journalctl >/dev/null 2>&1; then
        log "=== Journal disk usage ==="
        journalctl --disk-usage || true
    else
        warn "journalctl not found."
    fi

    log ""
    log "=== Managed drop-in (${DROPIN_FILE}) ==="
    if [ -f "${DROPIN_FILE}" ]; then
        cat "${DROPIN_FILE}"
    else
        log "(not present)"
    fi

    if [ -d "${dropin_dir}" ]; then
        log ""
        log "=== Drop-in directory (${dropin_dir}) ==="
        ls -la "${dropin_dir}"
    fi

    log ""
    log "=== Effective journald.conf ==="
    if command -v systemd-analyze >/dev/null 2>&1; then
        systemd-analyze cat-config systemd/journald.conf | grep -vE '^\s*(#|$)' || true
    elif [ -r "${MAIN_CONF}" ]; then
        grep -vE '^\s*(#|$)' "${MAIN_CONF}" || true
    else
        log "(unable to inspect ${MAIN_CONF})"
    fi
}

cmd_reset() {
    parse_common_args "$@"

    if [ "${DRY_RUN}" -eq 1 ]; then
        if [ -e "${DROPIN_FILE}" ]; then
            quote_cmd rm -f "${DROPIN_FILE}"
            if [ "${DO_RESTART}" -eq 1 ]; then
                quote_cmd systemctl restart systemd-journald
            fi
        else
            log "Dry-run: ${DROPIN_FILE} does not exist; nothing to remove."
        fi
        return 0
    fi

    require_linux
    require_root
    require_command systemctl

    if [ -e "${DROPIN_FILE}" ]; then
        rm -f "${DROPIN_FILE}"
        log "Removed ${DROPIN_FILE}"
        if [ "${DO_RESTART}" -eq 1 ]; then
            systemctl restart systemd-journald
            log "Restarted systemd-journald."
        fi
    else
        log "Already absent: ${DROPIN_FILE}"
    fi
}

main() {
    local subcmd="${1:-}"

    case "${subcmd}" in
        "" | -*)
            cmd_apply "$@"
            ;;
        apply)
            shift
            cmd_apply "$@"
            ;;
        status)
            shift
            cmd_status "$@"
            ;;
        reset)
            shift
            cmd_reset "$@"
            ;;
        help)
            usage
            ;;
        *)
            die "Unknown command: ${subcmd} (run '${SCRIPT_NAME} --help' for usage)"
            ;;
    esac
}

main "$@"
