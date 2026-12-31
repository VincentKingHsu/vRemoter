#!/bin/zsh -f
# 在 Finder 中双击，或从任意目录执行本脚本。
setopt NO_UNSET PIPE_FAIL NO_BG_NICE
export PATH=/usr/bin:/bin:/usr/sbin:/sbin

readonly root="${0:A:h}"
readonly binary="$root/.build/debug/vRemote"
readonly dev_app="$root/dist/dev/vRemote Dev.app"
readonly app_binary="$dev_app/Contents/MacOS/vRemote"
staging=""
readonly build_log="$root/.build/vRemoter-dev-build.log"
readonly launch_log="$root/.build/vRemoter-dev-launch.log"

fail() {
    print -ru2 -- "[错误] $1"
    if [[ -t 0 ]]; then
        read -r "?按回车键关闭启动器…" || :
    fi
    exit 1
}

# swift run 启动的进程可能使用相对路径。用它自己的工作目录解析，
# 避免误操作 /Applications 下的正式版或其他项目中的同名程序。
dev_pid() {
    local ids pid exe cwd found=""
    ids=$(pgrep -x -u "$EUID" 'vRemote( Dev)?') || {
        (( $? == 1 )) && return 0
        return 1
    }
    for pid in ${(f)ids}; do
        exe=$(ps -ww -p "$pid" -o comm=) || return 1
        [[ -n "$exe" ]] || return 1
        if [[ "$exe" != /* ]]; then
            cwd=$(lsof -nP -a -p "$pid" -d cwd -Fn | sed -n 's/^n//p') || return 1
            [[ -n "$cwd" ]] || return 1
            exe="$cwd/$exe"
        fi
        [[ "${exe:A}" == "${binary:A}" || "${exe:A}" == "${app_binary:A}" ]] || continue
        [[ -z "$found" ]] || return 1
        found="$pid"
    done
    print -r -- "$found"
}

build_debug() {
    local sdk=/Library/Developer/CommandLineTools/SDKs/MacOSX26.5.sdk
    local revision checkout
    xcode-select -p >/dev/null 2>&1 && xcrun --find swift >/dev/null 2>&1 ||
        fail "未找到本机 Swift 工具链。"
    if [[ ! -d "$sdk" ]]; then
        sdk=$(xcrun --sdk macosx --show-sdk-path) || fail "未找到 macOS SDK。"
    fi

    # 当前项目仅依赖 SwiftSDK。只使用锁定的本地检出，禁止 Git 联网拉取。
    revision=$(plutil -extract pins.0.state.revision raw Package.resolved) ||
        fail "无法读取 Package.resolved 中的 SwiftSDK 版本。"
    checkout=$(git -C .build/checkouts/SwiftSDK rev-parse HEAD 2>/dev/null) || checkout=""
    [[ -n "$revision" && "$revision" == "$checkout" ]] ||
        fail "本机缺少锁定版本的 TelemetryDeck SwiftSDK。请先准备依赖，再运行启动器。"

    print -r -- "[构建] Debug · $sdk"
    GIT_ALLOW_PROTOCOL=file GIT_TERMINAL_PROMPT=0 swift build -c debug \
        --sdk "$sdk" --only-use-versions-from-resolved-file --product vRemote \
        2>&1 | tee "$build_log" || fail "构建失败，未停止旧实例。日志见 $build_log"
    [[ -x "$binary" ]] || fail "未找到可执行的 Debug 产物 $binary"
    mkdir -p "$root/dist/dev" || fail "无法创建开发版目录。"
    staging=$(mktemp -d "$root/dist/dev/.stage.XXXXXXXX") || fail "无法创建临时目录。"
    /bin/zsh -f "$root/Scripts/package-dev-app.sh" "$binary" "$staging/vRemote Dev.app" ||
        fail "开发版打包失败，未停止旧实例。"
}

check_package() {
    [[ ! -L "$dev_app" && -x "$app_binary" ]] &&
        codesign --verify --deep --strict -R '=identifier "local.simaqingfeng.vRemote.dev"' "$dev_app"
}

install_package() {
    [[ -n "$staging" && -d "$staging/vRemote Dev.app" ]] || fail "未找到待安装的开发版。"
    if [[ -e "$dev_app" ]]; then
        [[ ! -L "$dev_app" && "$(plutil -extract CFBundleIdentifier raw "$dev_app/Contents/Info.plist")" == local.simaqingfeng.vRemote.dev ]] ||
            fail "开发版路径被其他文件占用。"
        mv "$dev_app" "$staging/previous" || fail "无法备份旧开发版。"
    fi
    if ! mv "$staging/vRemote Dev.app" "$dev_app"; then
        [[ ! -d "$staging/previous" ]] || mv "$staging/previous" "$dev_app"
        fail "无法安装开发版。"
    fi
}

launch_debug() {
    local current attempt
    current=$(dev_pid) || fail "无法核实进程状态，已取消启动。"
    [[ -z "$current" ]] || fail "已有开发版在运行，未重复启动。"
    if [[ -n "$staging" ]]; then install_package; fi
    check_package || fail "开发版签名检查失败，未启动。"
    # LaunchServices gives the app its own TCC identity. Running the raw
    # executable with nohup leaves Terminal responsible for permission checks.
    /usr/bin/open "$dev_app" || fail "无法打开 $dev_app"
    for attempt in {1..50}; do
        sleep 0.2
        current=$(dev_pid) || fail "无法核实启动结果，请查看 $launch_log"
        [[ -z "$current" ]] || break
    done
    [[ -n "$current" ]] || fail "未检测到新实例，请查看 $launch_log"
    sleep 1
    [[ "$(dev_pid)" == "$current" ]] || fail "开发版未持续运行，请查看 $launch_log"
    if [[ -n "$staging" ]]; then
        if [[ -d "$staging/previous" ]]; then rm -rf -- "$staging/previous"; fi
        rmdir "$staging"
    fi
    print -r -- "[$(date)] 开发版已启动（PID $current） · $dev_app" | tee -a "$launch_log"
    print '如需授权，请在系统设置里选择 vRemote Dev。'
    print -r -- "应用日志：$HOME/Library/Logs/vRemote/vRemote.log"
    print '现在可以关闭终端窗口。'
}

cd -P -- "$root" || fail "无法进入项目目录。"
[[ -f Package.swift && -f Sources/vRemote/main.swift ]] || fail "请将脚本放在 vRemoter 项目根目录。"
print -r -- "vRemoter 开发版 · $root"

if [[ "${1:-}" == --check ]]; then
    current=$(dev_pid) || fail "无法核实进程状态。"
    print -r -- "当前开发版 PID ${current:-无}"
    check_package || fail "开发包不存在或签名检查失败。"
    print -r -- "签名检查通过 · $dev_app"
    exit 0
fi

# 锁覆盖选择、编译、退出和启动验证。启动器退出时由系统释放。
mkdir -p .build || fail "无法创建 .build 目录。"
zmodload zsh/system || fail "无法加载 zsh 文件锁模块。"
touch .build/vRemoter-dev.lock || fail "无法创建启动器锁文件。"
zsystem flock -t 0 .build/vRemoter-dev.lock || fail "无法获取锁，请检查是否已有启动器正在运行。"

old_pid=$(dev_pid) || fail "无法唯一识别本项目的开发进程，已停止操作。"
# Package without starting HID, audio, or requesting any system permission.
if [[ "${1:-}" == --build-only ]]; then
    [[ -z "$old_pid" ]] || fail "请先退出开发版，不会覆盖正在运行的程序。"
    build_debug
    current=$(dev_pid) || fail "无法核实开发版进程状态。"
    [[ -z "$current" ]] || fail "已有开发版在运行，未替换应用。"
    install_package
    check_package || fail "开发包签名检查失败。"
    print -r -- "开发版已就绪 · $dev_app"
    exit 0
fi

old_start=""
choice=1
if [[ -n "$old_pid" ]]; then
    old_start=$(ps -p "$old_pid" -o lstart=) || fail "原进程已变化，请重新运行。"
    print -r -- "已检测到本项目的开发版（PID $old_pid）。"
    print '  1  重新构建，成功后重启'
    print '  2  保持当前实例运行（默认）'
    print '  3  仅退出当前开发版'
    if [[ -x "$app_binary" ]]; then
        print '  4  退出当前开发版，打开已打包的 vRemote Dev（不重新签名）'
    fi
    read -r 'choice?请选择 [2]：' || exit 0
    case "$choice" in
        1|3) ;;
        4) check_package || fail "开发包不存在或签名检查失败，已保留当前进程。" ;;
        2|"") print '已保持当前实例运行。'; exit 0 ;;
        *) fail "无效选项，未操作当前实例。" ;;
    esac
elif [[ -x "$app_binary" && -z "${VREMOTER_DEV_SIGN_IDENTITY:-}" ]]; then
    # Reuse a build that was already authorized if its inputs have not changed.
    newer=$(find Sources/vRemote Sources/A2540Mouse Sources/A2540Voice Tools/a2540-*.h Tools/A2540Mic/*.h Tools/A2540Mic/Dictation/*.h Tools/A2540Mic/packetlogger-verify.zsh Tools/A2540Mic/voice-session.c Scripts/A2540-Voice.command Resources Packaging Design/vRemoter-Logo-v1 VERSION \
        Package.swift Package.resolved Scripts/package-dev-app.sh -newer "$app_binary" -print -quit) ||
        fail "无法检查源文件。"
    if [[ -z "$newer" ]] && check_package; then choice=4; fi
fi

if [[ "$choice" == 1 ]]; then
    build_debug
    print -r -- "[$(date)] 构建完成 · $binary" >> "$launch_log" || fail "无法写入启动日志。"
fi

# 编译期间进程可能变化。只给用户选中的原实例发送 SIGTERM，
# 让 main.swift 正常释放麦克风和按键，超时也不强制结束。
current=$(dev_pid) || fail "无法确认当前实例，已停止操作。"
if [[ -n "$current" ]]; then
    [[ "$current" == "$old_pid" && "$(ps -p "$current" -o lstart=)" == "$old_start" ]] ||
        fail "检测到新的开发实例，已取消操作。"
    kill -TERM "$current" || fail "无法请求开发版退出。"
    for attempt in {1..50}; do
        kill -0 "$current" 2>/dev/null || break
        sleep 0.2
    done
    kill -0 "$current" 2>/dev/null && fail "旧实例还在退出中，未启动第二个实例。"
fi
if [[ "$choice" == 3 ]]; then
    print '开发版已退出。'
    exit 0
fi

launch_debug
