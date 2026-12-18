#!/bin/bash

SCRIPT_DIR="$(CDPATH='' cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
RUNTIME_LIB="${SCRIPT_DIR}/../lib/runtime.sh"
# shellcheck disable=SC2034
INIT_CALLER_SOURCE="${BASH_SOURCE[0]}"
# shellcheck source=../lib/runtime.sh
source "${RUNTIME_LIB}"
unset RUNTIME_LIB INIT_CALLER_SOURCE SCRIPT_DIR

# ------------------------------------------------------------
# 子命令数组
# shellcheck disable=SC2034
COMMANDS=("help" "install" "uninstall" "check" "list" "update")
# shellcheck disable=SC2034
HELP_OPTIONS=("-l LOG_LEVEL  Set the log level (FATAL ERROR, WARNING, INFO, SUCCESS, DEBUG)")
# shellcheck disable=SC2034
CONFIG_INFO=()

# 解析可选多仓库配置文件路径，默认落在公共配置目录 ~/.config/init/repos。
resolve_repos_config_file() {
    if [ -n "${INIT_REPO_UPDATE_CONFIG:-}" ]; then
        printf '%s\n' "${INIT_REPO_UPDATE_CONFIG}"
        return 0
    fi

    printf '%s\n' "${XDG_CONFIG_HOME:-${INIT_TARGET_HOME}/.config}/init/repos"
}

show_help() {
    # shellcheck disable=SC2034
    CONFIG_INFO=("$(resolve_repos_config_file) (optional extra repo paths, one per line)")
    show_standard_help \
        "$0 [-l LOG_LEVEL] <command>" \
        COMMANDS \
        HELP_OPTIONS \
        "Optional extra repos config" \
        CONFIG_INFO
}

JOB_SCRIPT_PATH="${INIT_REPO_ROOT}/bootstrap/jobs/repo-update.sh"
CRON_LINE="0 0 * * * ${JOB_SCRIPT_PATH} update >/dev/null 2>&1"
LEGACY_CRON_LINE_BROKEN="0 0 * * * /repo-update.sh update >/dev/null 2>&1"
LEGACY_CRON_LINE_OLD_PATH="0 0 * * * ${INIT_REPO_ROOT}/tools/updateInit.sh update >/dev/null 2>&1"
LAUNCH_AGENT_LABEL="local.init.repo-update"
LAUNCH_AGENT_PATH="${INIT_TARGET_HOME}/Library/LaunchAgents/${LAUNCH_AGENT_LABEL}.plist"

# 转义 plist XML 文本节点中的特殊字符，避免路径包含特殊字符时生成无效 plist。
xml_escape() {
    sed \
        -e 's/&/\&amp;/g' \
        -e 's/</\&lt;/g' \
        -e 's/>/\&gt;/g' \
        -e 's/"/\&quot;/g' \
        -e "s/'/\&apos;/g"
}

filter_repo_update_crontab_lines() {
    grep -Fvx "${CRON_LINE}" | grep -Fvx "${LEGACY_CRON_LINE_BROKEN}" | grep -Fvx "${LEGACY_CRON_LINE_OLD_PATH}" || true
}

# install to crontab
install_crontab() {
    local existing_crontab
    existing_crontab="$(crontab -l 2>/dev/null || true)"

    if printf '%s\n' "${existing_crontab}" | grep -Fqx "${CRON_LINE}"; then
        echo "update crontab already exists"
        return 0
    fi

    (
        printf '%s\n' "${existing_crontab}" | filter_repo_update_crontab_lines
        echo "${CRON_LINE}"
    ) | sed '/^$/d' | crontab -
}

uninstall_crontab() {
    local existing_crontab
    existing_crontab="$(crontab -l 2>/dev/null || true)"
    [ -n "${existing_crontab}" ] || return 0

    printf '%s\n' "${existing_crontab}" | filter_repo_update_crontab_lines | crontab -
}

# 生成当前目标用户的 launchd domain，供 macOS 用户级 LaunchAgent 使用。
launchctl_domain() {
    local uid
    uid="$(id -u "${INIT_TARGET_USER}" 2>/dev/null || id -u)"
    printf 'gui/%s\n' "${uid}"
}

# 写入 macOS LaunchAgent plist，保持与原 cron 一样每天 00:00 执行。
write_launch_agent_plist() {
    local job_script_path_xml
    local repo_root_xml

    job_script_path_xml="$(printf '%s' "${JOB_SCRIPT_PATH}" | xml_escape)"
    repo_root_xml="$(printf '%s' "${INIT_REPO_ROOT}" | xml_escape)"

    ensure_dir "$(dirname "${LAUNCH_AGENT_PATH}")"
    cat >"${LAUNCH_AGENT_PATH}" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>Label</key>
    <string>${LAUNCH_AGENT_LABEL}</string>
    <key>ProgramArguments</key>
    <array>
        <string>/bin/bash</string>
        <string>${job_script_path_xml}</string>
        <string>update</string>
    </array>
    <key>StartCalendarInterval</key>
    <dict>
        <key>Hour</key>
        <integer>0</integer>
        <key>Minute</key>
        <integer>0</integer>
    </dict>
    <key>WorkingDirectory</key>
    <string>${repo_root_xml}</string>
    <key>StandardOutPath</key>
    <string>/dev/null</string>
    <key>StandardErrorPath</key>
    <string>/dev/null</string>
</dict>
</plist>
EOF
    chmod 644 "${LAUNCH_AGENT_PATH}"
}

# 在 macOS 上安装用户级 LaunchAgent，并清理本仓库历史 cron 行。
install_launch_agent() {
    local domain

    write_launch_agent_plist
    domain="$(launchctl_domain)"
    launchctl bootout "${domain}" "${LAUNCH_AGENT_PATH}" >/dev/null 2>&1 || true
    launchctl enable "${domain}/${LAUNCH_AGENT_LABEL}" >/dev/null 2>&1 || true
    launchctl bootstrap "${domain}" "${LAUNCH_AGENT_PATH}"

    if command_exists crontab; then
        uninstall_crontab
    fi
}

# 在 macOS 上卸载用户级 LaunchAgent，同时清理旧 cron 行。
uninstall_launch_agent() {
    local domain

    domain="$(launchctl_domain)"
    if [ -f "${LAUNCH_AGENT_PATH}" ]; then
        launchctl bootout "${domain}" "${LAUNCH_AGENT_PATH}" >/dev/null 2>&1 || true
        launchctl disable "${domain}/${LAUNCH_AGENT_LABEL}" >/dev/null 2>&1 || true
        case "${LAUNCH_AGENT_PATH}" in
        "${INIT_TARGET_HOME}/Library/LaunchAgents/"*.plist)
            rm -f "${LAUNCH_AGENT_PATH}"
            ;;
        esac
    fi

    if command_exists crontab; then
        uninstall_crontab
    fi
}

# 按系统选择调度器，macOS 使用 launchd，其他系统保持 crontab。
install() {
    case "$(uname -s)" in
    Darwin)
        install_launch_agent
        ;;
    *)
        install_crontab
        ;;
    esac
}

# 按系统选择卸载方式，macOS 额外兼容清理历史 cron 行。
uninstall() {
    case "$(uname -s)" in
    Darwin)
        uninstall_launch_agent
        ;;
    *)
        uninstall_crontab
        ;;
    esac
}

check() {
    case "$(uname -s)" in
    Darwin)
        require_commands git launchctl sed
        ;;
    *)
        require_commands crontab git
        ;;
    esac
}

TARGET_REPOS=()
TARGET_REPO_KEYS=()

trim_whitespace() {
    local value="${1:-}"
    value="${value#"${value%%[![:space:]]*}"}"
    value="${value%"${value##*[![:space:]]}"}"
    printf '%s' "${value}"
}

# 生成用于去重的物理路径，目录存在时解析符号链接与相对段。
repo_dedup_key() {
    local path="${1:?missing path}"

    if [ -d "${path}" ]; then
        (
            CDPATH='' cd -- "${path}" && pwd -P
        )
        return 0
    fi

    printf '%s\n' "${path}"
}

# 规范化配置中的仓库路径：展开 ~/$HOME，要求为绝对路径并去掉末尾斜杠。
normalize_repo_path() {
    local raw_path="${1:-}"
    local expanded=""

    case "${raw_path}" in
    [\~])
        expanded="${INIT_TARGET_HOME}"
        ;;
    [\~]/*)
        expanded="${INIT_TARGET_HOME}/${raw_path#?/}"
        ;;
    "\$HOME" | "\${HOME}")
        expanded="${INIT_TARGET_HOME}"
        ;;
    "\$HOME/"*)
        expanded="${INIT_TARGET_HOME}/${raw_path#"\$HOME/"}"
        ;;
    "\${HOME}/"*)
        expanded="${INIT_TARGET_HOME}/${raw_path#"\${HOME}/"}"
        ;;
    /*)
        expanded="${raw_path}"
        ;;
    *)
        return 1
        ;;
    esac

    while [ "${#expanded}" -gt 1 ] && [ "${expanded%/}" != "${expanded}" ]; do
        expanded="${expanded%/}"
    done

    if [ -d "${expanded}" ]; then
        (
            CDPATH='' cd -- "${expanded}" && pwd -P
        )
        return 0
    fi

    printf '%s\n' "${expanded}"
}

# 按去重键追加仓库路径，确保同一目录只会被处理一次。
append_unique_repo() {
    local repo_dir="${1:?missing repo dir}"
    local key
    local existing

    key="$(repo_dedup_key "${repo_dir}")"
    for existing in "${TARGET_REPO_KEYS[@]+"${TARGET_REPO_KEYS[@]}"}"; do
        if [ "${existing}" = "${key}" ]; then
            return 0
        fi
    done

    TARGET_REPOS+=("${repo_dir}")
    TARGET_REPO_KEYS+=("${key}")
}

# 收集待更新仓库：始终以当前 init 仓库为基本项，再读取公共配置目录下的可选目录。
collect_target_repos() {
    local config_file
    local line
    local repo_path

    TARGET_REPOS=()
    TARGET_REPO_KEYS=()
    append_unique_repo "${INIT_REPO_ROOT}"

    config_file="$(resolve_repos_config_file)"
    [ -e "${config_file}" ] || return 0
    if [ ! -f "${config_file}" ]; then
        echo "skip repos config (not a regular file): ${config_file}" >&2
        return 0
    fi

    while IFS= read -r line || [ -n "${line}" ]; do
        line="${line%$'\r'}"
        line="$(trim_whitespace "${line}")"
        [ -n "${line}" ] || continue
        case "${line}" in
        \#*)
            continue
            ;;
        esac

        if ! repo_path="$(normalize_repo_path "${line}")"; then
            echo "skip non-absolute repo path in ${config_file}: ${line}" >&2
            continue
        fi
        append_unique_repo "${repo_path}"
    done <"${config_file}"
}

# 列出公共配置文件位置以及最终生效的待更新仓库列表。
list() {
    local config_file
    local repo_dir

    config_file="$(resolve_repos_config_file)"
    collect_target_repos

    printf 'Config: %s' "${config_file}"
    if [ -f "${config_file}" ]; then
        printf ' (found)\n'
    else
        printf ' (not found; base repo only)\n'
    fi

    for repo_dir in "${TARGET_REPOS[@]}"; do
        printf '%s\n' "${repo_dir}"
    done
}

# 更新单个仓库：仅当目录为干净的 Git 仓库时执行 fast-forward 拉取。
update_repo() {
    local repo_dir="${1:?missing repo dir}"
    local diff_rc=0

    if [ ! -d "${repo_dir}" ]; then
        echo "[${repo_dir}] skip: directory does not exist." >&2
        return 0
    fi

    if [ ! -e "${repo_dir}/.git" ]; then
        echo "[${repo_dir}] skip: not a git repository." >&2
        return 0
    fi

    git -C "${repo_dir}" diff-index --quiet HEAD -- || diff_rc=$?
    if [ "${diff_rc}" -eq 0 ]; then
        echo "[${repo_dir}] the repo is clean. git pull --ff-only.."
        if ! git -C "${repo_dir}" pull --ff-only; then
            echo "[${repo_dir}] git pull --ff-only failed." >&2
            return 1
        fi
    elif [ "${diff_rc}" -eq 1 ]; then
        echo "[${repo_dir}] the repo has changes."
    else
        echo "[${repo_dir}] git diff-index failed (exit ${diff_rc})." >&2
        return 1
    fi
}

update() {
    local repo_dir
    local failed=0

    collect_target_repos
    for repo_dir in "${TARGET_REPOS[@]}"; do
        if ! update_repo "${repo_dir}"; then
            failed=1
        fi
    done

    return "${failed}"
}

dispatch_cli show_help resolve_cli_handler "$@"
