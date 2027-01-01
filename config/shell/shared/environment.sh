export LC_CTYPE=en_US.UTF-8
export LC_ALL=en_US.UTF-8

#default editor for `systemctl edit --full <service>`
#sudo -E systemctl edit --full <service>
if command -v vim >/dev/null 2>&1; then
    export SYSTEMD_EDITOR=vim
else
    export SYSTEMD_EDITOR=vi
fi

#解决git log乱码
#因为git log调用less命令
export LESSCHARSET=utf-8
#END environment variable
# 设置下面三个环境变量会让macos下终端显示文件名乱码(中文文件名变成一堆问号，虽然可以在终端输入中文)
# export LANG="en_US.utf8"
# export LC_ALL="en_US.utf8"
# export LC_CTYPE="en_US.utf8"

# macOS 下tar打包时莫名添加._开头的文件
export COPYFILE_DISABLE=1

#BEGIN PATH
# export PATH=""
_init_setup_macos_homebrew() {
    local candidates="${INIT_BREW_CANDIDATES:-/opt/homebrew/bin/brew:/usr/local/bin/brew}"
    local brew_bin=""
    local brew_dir=""

    [ "$(uname -s)" = "Darwin" ] || return 0

    while [ -n "${candidates}" ]; do
        brew_bin="${candidates%%:*}"
        if [ "${brew_bin}" = "${candidates}" ]; then
            candidates=""
        else
            candidates="${candidates#*:}"
        fi

        if [ -n "${brew_bin}" ] && [ -x "${brew_bin}" ]; then
            brew_dir="${brew_bin%/*}"
            case ":${PATH}:" in
            *":${brew_dir}:"*)
                if [ -z "${HOMEBREW_PREFIX:-}" ]; then
                    eval "$("${brew_bin}" shellenv)"
                fi
                ;;
            *)
                eval "$("${brew_bin}" shellenv)"
                ;;
            esac
            return 0
        fi
    done
}

_init_setup_macos_homebrew
unset -f _init_setup_macos_homebrew

append_paths "$HOME/.bin" "$HOME/.local/bin"
append_paths "$HOME/.npm/bin" "$HOME/.cargo/bin" "$GOPATH/bin" "${INIT_REPO_ROOT}/bin"

append_paths /usr/local/sbin /usr/local/bin

append_paths /usr/sbin /usr/bin

append_paths /sbin /bin

#BEGIN custom PATH

#END custom PATH
#END PATH

# vim: set ft=sh:
