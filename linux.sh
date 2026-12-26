#!/usr/bin/env bash
# kjs-linux-toolbox
set -uo pipefail
export PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin

confirm() { local a; read -r -p "$1 [y/N] " a && [[ $a == y || $a == Y ]]; }
backup() { install -d -m 700 /var/backups/kjs && mktemp -d /var/backups/kjs/change.XXXXXXXX; }
apt_refresh() { apt-get -o APT::Update::Error-Mode=any update; }
# FD 9 belongs to the transaction subshell and remains locked through rollback.
lock_task() { exec 9>>"/run/kjs-$1.lock" && flock -n 9; }
on_rollback() { trap "$1" EXIT; trap 'exit 1' HUP INT TERM; }
# Only inspect active URI fields; preserve all other text, including whitespace.
render_sources() {
    OS=$ID MODE=$1 SOURCE=$3 perl -0777 -pe '
        my %hosts=(debian=>"deb.debian.org", "debian-security"=>"security.debian.org",
                   ubuntu=>"archive.ubuntu.com", "ubuntu-ports"=>"ports.ubuntu.com");
        my %mirror=map { $_ => 1 } qw(mirrors.aliyun.com mirrors.cloud.aliyuncs.com mirrors.tencentyun.com
            mirrors.tencent.com mirrors.tuna.tsinghua.edu.cn mirrors.ustc.edu.cn mirror.sjtu.edu.cn
            mirrors.sjtug.sjtu.edu.cn mirrors.nju.edu.cn repo.huaweicloud.com mirrors.huaweicloud.com mirrors.163.com);
        my ($line,$security)=(0,0);
        sub keep_uri { print STDERR "$ENV{SOURCE}:$line: 未识别或非系统源，保留原地址。\n"; return $_[0] }
        sub uri {
            my ($u)=@_; my ($h,$p)=$u =~ m{^(?i:https?|ftp)://([^/]+)/([^/]+)/?$} or return keep_uri($u);
            $h=lc $h;
            return keep_uri($u) unless $hosts{$p} && $p =~ /^\Q$ENV{OS}\E(?:-|$)/;
            return keep_uri($u) unless $h eq $hosts{$p} || $mirror{$h}
                || ($p eq "debian-security" && $h eq "deb.debian.org")
                || ($p eq "debian" && $h =~ /^ftp(?:\.[a-z]+)?\.debian\.org$/)
                || ($p eq "ubuntu" && $h =~ /^(?:(?:[a-z0-9-]+\.)?clouds?\.archive|[a-z]+\.archive|security)\.ubuntu\.com$/);
            my $dest=$p eq "ubuntu" && $security ? "security.ubuntu.com" : $hosts{$p};
            return "https://".($ENV{MODE} eq "ali" ? "mirrors.aliyun.com" : $dest)."/$p";
        }
        if ($ENV{SOURCE} !~ /\.sources$/) {
            for (split /(?<=\n)/) {
                ++$line; $security=/^\h*deb(?:-src)?\h+(?:\[[^\]]*\]\h+)?\S+\h+\S+-security(?:\s|$)/;
                s{^(\h*deb(?:-src)?\h+(?:\[[^\]]*\]\h+)?)(\S+)}{$1.uri($2)}e;
                $out.=$_;
            }
            $_=$out // "";
        } else {
            my @parts=split /(^\h*\r?\n)/m, $_, -1;
            for my $part (@parts) {
                my $disabled=$part =~ /^Enabled:\h*(?:no|off|false|0)\h*\r?$/im;
                $security=$part =~ /^Suites:\h*\S+-security\h*\r?$(?!\n(?:#[^\n]*\n)*\h+\S)/im;
                my $uris=0; my @lines=split /(?<=\n)/,$part;
                for (@lines) {
                    ++$line; next if $disabled || /^#/;
                    $uris=/^URIs:/i unless /^\h/;
                    next unless $uris;
                    s{(\AURIs:|\#.*)|(\S+)}{defined $1 ? $1 : uri($2)}gei;
                }
                $part=join "",@lines;
            }
            $_=join "",@parts;
        }
        ' -- "$2"
}

# Keep the temporary inode beside the destination so mv never crosses filesystems.
replace_source() (
    local target=$1 data=$2 meta=${3:-$2} tmp
    tmp=$(mktemp -- "${target%/*}/.kjs-XXXXXXXX") || return 1
    trap 'rm -f -- "$tmp"' EXIT
    cp --preserve=all -- "$meta" "$tmp" && { [[ $data == "$meta" ]] || cat -- "$data" > "$tmp"; } && mv -fT -- "$tmp" "$target"
)

change_sources() (
    local mode=$1 aptdir=$2 f b work idx i written=0 added=0 linktmp='' secfile=$2/sources.list.d/kjs-security.list
    local -a files=()
    work=$(mktemp -d /tmp/kjs.XXXXXXXX) || return 1
    finish() {
        local rc=$? j
        trap - EXIT; trap '' HUP INT TERM
        if ((added)) && [[ ! -L $secfile ]] && cmp -s "$secfile" "$work/security"; then rm -f -- "$secfile"; fi
        [[ -z $linktmp ]] || rm -f -- "$linktmp"
        if ((written)); then
            echo '换源未完成，正在恢复本次改动。' >&2
            for ((j=written-1;j>=0;j--)); do
                f=${files[j]}
                if [[ ! -L $f && -f $f ]] && cmp -s -- "$f" "$work/$j.new"; then
                    replace_source "$f" "$b/$j.orig" || echo "恢复失败：$f，请使用备份 $b/$j.orig" >&2
                elif ! cmp -s -- "$f" "$b/$j.orig"; then echo "文件已被其他程序修改，未覆盖：$f；备份：$b/$j.orig" >&2; fi
            done
        fi
        rm -rf -- "$work"; exit "$rc"
    }
    on_rollback finish
    for f in "$aptdir/sources.list" "$aptdir"/sources.list.d/*.{list,sources}; do
        [[ $mode != trixie || ${VERSION_ID:-} != 13 ]] || break
        [[ -f $f ]] || continue
        idx=${#files[@]}
        cp -p -- "$f" "$work/$idx.orig" || return 1
        if [[ $mode == trixie ]]; then render_trixie "$work/$idx.orig" "${f##*.}"; else render_sources "$mode" "$work/$idx.orig" "$f"; fi > "$work/$idx.new" || { echo "无法处理：$f"; return 1; }
        cmp -s "$work/$idx.orig" "$work/$idx.new" && continue
        [[ ! -L $f ]] || { echo "不自动修改符号链接：$f"; return 1; }
        diff -U0 --label "$f" --label "$f (目标)" "$work/$idx.orig" "$work/$idx.new" || [[ $? == 1 ]] || return 1
        files+=("$f")
    done
    if [[ $mode == trixie ]]; then
        confirm "保留主镜像，更新至 Debian 13，缺少安全源时自动补齐（可能移除软件包，请先备份）。" || return 0
    else
        ((${#files[@]})) || { echo '没有需要修改的已识别仓库。'; return 0; }
        confirm "将修改 ${#files[@]} 个源文件、刷新索引并升级软件包（允许新增依赖，不移除软件包），继续？" || { echo '已取消，未修改配置。'; return 0; }
    fi
    if ((${#files[@]})); then b=$(backup) || return 1; echo "备份目录：$b（paths 记录原路径）"; fi
    for i in "${!files[@]}"; do
        f=${files[i]}; [[ ! -L $f && -f $f ]] && cmp -s -- "$work/$i.orig" "$f" || { echo "源文件已变化：$f"; return 1; }
        cp --preserve=all -- "$f" "$b/$i.orig" && cmp -s "$work/$i.orig" "$b/$i.orig" || return 1
        printf '%s\t%s\n' "$i.orig" "$f" >> "$b/paths" || return 1
        written=$((i+1)); replace_source "$f" "$work/$i.new" "$b/$i.orig" || return 1
    done
    apt_refresh || { echo 'APT 刷新失败，请检查网络及软件源。'; return 1; }
    if [[ $mode == trixie ]]; then
        local arch targets uri base
        arch=$(dpkg --print-architecture) || return 1
        indexes() { apt-get indextargets --format '$(ORIGIN) $(CODENAME) $(COMPONENT) $(ARCHITECTURE) $(IDENTIFIER) $(REPO_URI)'; }
        targets=$(indexes) || return 1
        base=$(awk -v a="$arch" '$1=="Debian" && $2=="trixie" && $3=="main" && $4==a && $5=="Packages" {print $6; exit}' <<< "$targets")
        [[ -n $base ]] || { echo '未找到本架构的 Debian 13 主仓库索引，未升级。'; return 1; }
        has_security() { grep -Fq "Debian trixie-security main $arch Packages " <<< "$targets"; }
        if ! has_security; then
            case ${base%/} in https://mirrors.aliyun.com/debian|https://mirrors.tencent.com/debian) uri=${base%/}-security;; *) uri=https://security.debian.org/debian-security;; esac
            echo "补充安全源：$uri trixie-security main"
            printf 'deb [signed-by=/usr/share/keyrings/debian-archive-keyring.gpg] %s trixie-security main\n' "$uri" > "$work/security" || return 1
            linktmp=$(mktemp "${secfile%/*}/.kjs-security.XXXXXXXX") && install -m 644 "$work/security" "$linktmp" && ln -T "$linktmp" "$secfile" || { echo "无法创建 $secfile，不覆盖已有文件。"; return 1; }
            added=1
            apt_refresh && targets=$(indexes) && has_security || { echo '安全源索引验证失败，未执行升级。'; return 1; }
        fi
        written=0; added=0 # 安装开始后不能仅回滚源文件。
        apt-get -y dist-upgrade && . /etc/os-release && [[ $VERSION_ID == 13 ]] || { echo '未完成 Debian 13 升级，请检查 APT 输出。'; return 1; }
        echo 'Debian 13 安全源已验证，APT 更新检查完成。'; [[ ! -e /run/reboot-required ]] || echo '系统提示需要重启。'; return 0
    fi
    written=0
    apt-get -y --with-new-pkgs --no-remove upgrade || { echo '已换源，但软件包升级未完成，请检查 APT 输出。'; return 1; }
    echo '换源和软件包更新完成。'
    kernel_status
)

kernel_status() {
    printf '运行中内核：%s\n' "$(uname -r)"
    local images
    images=$(dpkg-query -W -f='${db:Status-Status} ${Package}\n' 'linux-image-[0-9]*' 2>/dev/null | awk '$1=="installed" {sub(/^linux-image-/, "", $2); print $2}' | sort -V) || :
    printf '已安装内核镜像：\n%s\n' "${images:-未查到标准命名的内核镜像包}"
    echo '若刚安装了新内核，请在维护窗口重启，再用 uname -r 核对。'
}

sources() (
    ((EUID == 0)) || { echo '请用 sudo kjs 操作。'; return 1; }
    . /etc/os-release || return 1
    case ${ID:-} in debian|ubuntu) echo "检测到：${PRETTY_NAME:-$ID}";; *) echo '仅支持 Debian 和 Ubuntu。'; return 1;; esac
    lock_task sources || { echo '无法锁定软件源，请稍后重试。'; return 1; }
    if [[ $1 == trixie ]]; then
        [[ $ID == debian && ${VERSION_ID:-} =~ ^(12|13)$ ]] || { echo '仅支持 Debian 12 或 13。'; return 1; }
        if [[ $VERSION_ID == 12 ]]; then local repos; apt_refresh && repos=$(apt-get indextargets --format '$(ORIGIN) $(REPO_URI)') || return 1; fi
    fi
    change_sources "$1" /etc/apt
)

ssh_prepare() {
    umask 077
    [[ $EUID == 0 && -t 0 && -t 1 ]] || { echo '请在交互终端用 sudo 操作。'; return 1; }
    lock_task ssh || { echo '无法获取 SSH 配置锁。'; return 1; }
    [[ -f $conf && ! -L $conf ]] && sshd -t -f "$conf" || { echo '默认 SSH 配置不可用。'; return 1; }
    for svc in ssh.service sshd.service; do systemctl is-active --quiet "$svc" && return 0; done
    echo '未找到运行中的 SSH 服务。'; return 1
}

ssh_backup_config() {
    b=$(backup) && cp --preserve=all -- "$conf" "$b/sshd_config" || return 1
    echo "原 SSH 配置备份：$b/sshd_config"
}

ssh_port() (
    local conf=/etc/ssh/sshd_config svc unit triggers old new eff b base live dual final busy
    local expected_file changed=0
    ssh_prepare || return 1
    triggers=$(systemctl show -p TriggeredBy --value "$svc") || return 1
    for unit in ssh.socket sshd.socket $triggers; do
        [[ $unit == *.socket ]] || continue
        if systemctl is-active --quiet "$unit" || systemctl is-enabled --quiet "$unit"; then
            echo "不支持 socket 激活（$unit），未修改配置。"; return 1
        fi
    done
    eff=$(sshd -T -f "$conf") || { echo '默认 SSH 配置不可用。'; return 1; }
    old=$(awk '$1=="port" {print $2}' <<< "$eff")
    [[ $old =~ ^[1-9][0-9]{0,4}$ ]] || { echo '仅支持单一旧端口，请检查 Port 和 Include 配置。'; return 1; }

    # 用内核监听表及服务主进程 PID 区分 SSH 与其他占用端口的进程。
    listeners() {
        local pid family rows
        pid=$(systemctl show -p MainPID --value "$svc") && [[ $pid =~ ^[1-9][0-9]*$ ]] || return 1
        for family in 4 6; do
            rows=$(ss -H -"$family" -ltnp) || return 1
            awk -v pid="$pid" -v f="$family" '$0 ~ ("pid=" pid ",") {print f, $4}' <<< "$rows" || return 1
        done
    }
    live=$(listeners | LC_ALL=C sort -u) || { echo '无法读取 SSH 实际监听。'; return 1; }
    [[ -n $live ]] && awk -v p="$old" '$NF !~ (":" p "$") {exit 1}' <<< "$live" || { echo '实际监听与旧端口配置不一致。'; return 1; }
    read -r -p "当前 SSH 端口为 $old，新端口（1 至 65535）：" new || return 1
    [[ $new =~ ^[0-9]{1,5}$ ]] && ((10#$new >= 1 && 10#$new <= 65535)) || { echo '端口无效。'; return 1; }
    new=$((10#$new)); [[ $new != "$old" ]] || { echo '端口未变化。'; return 0; }
    busy=$(ss -H -ltn "sport = :$new") && [[ -z $busy ]] || { echo '新端口已被占用或无法检查。'; return 1; }
    echo '请保留当前连接及备用控制台，并先在防火墙和安全组放行新端口。'
    confirm "临时同时开启 $old 和 $new？" || return 0
    ssh_backup_config || return 1
    base=$b/base; dual=$b/dual; final=$b/final
    awk 'tolower($0) !~ /^[[:space:]]*port([[:space:]]|=)/' "$b/sshd_config" > "$base" || return 1
    { printf 'Port %s\nPort %s\n' "$old" "$new" && cat "$base"; } > "$dual" || return 1
    { printf 'Port %s\n' "$new" && cat "$base"; } > "$final" || return 1

    # 比较展开 Include 后的端口和地址集合，避免覆盖片段或遗漏固定端口的 ListenAddress。
    port_plan() { awk '$1=="port" || $1=="listenaddress"' | LC_ALL=C sort; }
    local orig_plan new_plan dual_plan new_live dual_live
    orig_plan=$(port_plan <<< "$eff") || return 1
    new_plan=$(sed -E "s/([ :])${old}$/\\1${new}/" <<< "$orig_plan" | LC_ALL=C sort) || return 1
    dual_plan=$(printf '%s\n' "$orig_plan" "$new_plan" | LC_ALL=C sort) || return 1
    check_plan() {
        local plan
        sshd -t -f "$1" && plan=$(sshd -T -f "$1" | port_plan) && [[ $plan == "$2" ]]
    }
    check_plan "$dual" "$dual_plan" && check_plan "$final" "$new_plan" || { echo 'Port、ListenAddress 或包含文件与迁移冲突，未修改配置。'; return 1; }
    new_live=$(sed "s/:${old}$/:${new}/" <<< "$live" | LC_ALL=C sort -u) || return 1
    dual_live=$(printf '%s\n' "$live" "$new_live" | LC_ALL=C sort -u) || return 1
    wait_listeners() {
        local i actual
        for ((i=0;i<20;i++)); do
            actual=$(listeners | LC_ALL=C sort -u) && [[ $actual == "$1" ]] && return 0
            sleep 0.25
        done
        echo '实际 SSH 监听未达到预期。' >&2; return 1
    }
    rollback_port() {
        trap - EXIT; trap '' HUP INT TERM
        ((changed)) || return 0
        if [[ -L $conf ]] || ! { cmp -s "$conf" "$dual" || cmp -s "$conf" "$final" || cmp -s "$conf" "$b/sshd_config"; }; then
            echo "配置已被其他操作修改，未覆盖。请从控制台检查备份：$b/sshd_config" >&2
        elif replace_source "$conf" "$b/sshd_config" && sshd -t && systemctl reload "$svc" && wait_listeners "$live"; then
            echo "已恢复原配置和端口 $old 的监听。"
        else echo "回滚失败，请从控制台检查 $b/sshd_config。" >&2; fi
    }
    on_rollback rollback_port
    expected_file=$b/sshd_config
    apply_port() {
        [[ ! -L $conf ]] && cmp -s "$conf" "$expected_file" || { echo '原配置已变化，停止切换。'; return 1; }
        changed=1
        replace_source "$conf" "$1" "$b/sshd_config" && check_plan "$conf" "$2" && systemctl reload "$svc" && wait_listeners "$3" || return 1
        expected_file=$1
    }
    apply_port "$dual" "$dual_plan" "$dual_live" || return 1
    echo "请保持本连接，在新终端测试：ssh -o ControlPath=none -p $new 用户@服务器"
    confirm "已从新端口成功登录，确认关闭旧端口 $old？否则回滚。" || return 1
    apply_port "$final" "$new_plan" "$new_live" || return 1
    changed=0; echo "已切换到 SSH 端口 $new。"
)

ssh_mode() (
    set +x; ulimit -c 0 || return 1
    local mode=$1 conf=/etc/ssh/sshd_config svc user status ctx eff b home oldpaths begin end changed=0 keychange=0 committed=0 installed=test
    ssh_prepare || return 1
    read -r -p "目标账号 [${SUDO_USER:-root}]：" user || return 1; user=${user:-${SUDO_USER:-root}}
    [[ $user =~ ^[a-zA-Z_][a-zA-Z0-9_.-]*$ ]] && id "$user" >/dev/null || { echo '无效账号。'; return 1; }
    local addr cport laddr lport
    read -r addr cport laddr lport <<< "${SSH_CONNECTION:-127.0.0.1 1 127.0.0.1 22}"
    ctx="user=$user,host=$addr,addr=$addr,laddr=$laddr,lport=$lport"
    eff=$(sshd -T -C "$ctx") || return 1
    grep -Fxq 'authenticationmethods any' <<< "$eff" || { echo '检测到组合认证策略，未覆盖。'; return 1; }
    if [[ $user == root ]] && grep -Eq '^permitrootlogin (no|forced-commands-only)$' <<< "$eff"; then echo '现有策略禁止常规 root 登录，未覆盖。'; return 1; fi
    begin="# kjs ssh begin $user"; end="# kjs ssh end $user"
    if [[ $mode == key ]]; then
        echo '新私钥只显示一次。请使用可信且未录屏的终端，并在客户端保存。'
    else
        status=$(passwd -S "$user") && [[ $(awk '{print $2}' <<< "$status") == P ]] || { echo "请先用 passwd $user 设置可用的本地密码。"; return 1; }
        [[ $user != root ]] || echo '注意：确认后将允许 root 通过密码远程登录。'
    fi
    confirm "为 $user 切换 SSH 登录方式？请保留当前连接和备用控制台。" || return 0
    ssh_backup_config || return 1
    # Work as the account owner, never as root in another user's writable home.
    keyfile() {
        runuser -u "$user" -- sh -c '
            set -eu; umask 077; cd "$1"; d=.ssh; f=$d/authorized_keys
            [ ! -L "$d" ] && [ ! -L "$f" ] && { [ ! -e "$f" ] || [ -f "$f" ]; } || exit 1
            case $2 in
                read) if [ -e "$f" ]; then cat "$f"; else exit 3; fi;;
                remove) rm -f -- "$f";;
                write) mkdir -p "$d"; t=$(mktemp "$d/.kjs.XXXXXXXX"); trap '\''rm -f -- "$t"'\'' EXIT; cat > "$t"; mv -fT "$t" "$f";;
            esac' sh "$home" "$1"
    }
    rollback() {
        trap - EXIT; trap '' HUP INT TERM
        ((committed)) && return
        if ((keychange)); then
            if keyfile read | cmp -s - "$b/$installed.keys"; then
                if [[ -e $b/absent ]]; then keyfile remove; else keyfile write < "$b/old.keys"; fi || echo "公钥恢复失败，请检查备份：$b" >&2
            else echo "authorized_keys 已变化，未覆盖。备份：$b" >&2; fi
        fi
        if ((changed)); then replace_source "$conf" "$b/sshd_config" && systemctl reload "$svc" && echo '已恢复原 SSH 配置。' || echo "恢复失败，请从控制台检查 $b/sshd_config。" >&2; fi
    }
    on_rollback rollback
    awk -v a="$begin" -v z="$end" '$0==a {skip=1} !skip {print} $0==z {skip=0} END{if(skip) exit 1}' "$conf" > "$b/base" || return 1
    oldpaths=$(awk '$1=="authorizedkeysfile" {for(i=2;i<=NF;i++) if($i!="none" && $i!=".ssh/authorized_keys" && $i!="/etc/ssh/kjs-keys/%u.pub") printf " %s",$i}' <<< "$eff")
    if [[ $mode == key ]]; then
        home=$(getent passwd "$user" | cut -d: -f6) && [[ $home == /* && -d $home ]] || return 1
        keyfile read > "$b/old.keys" || { [[ $? == 3 ]] && touch "$b/absent"; } || { echo '无法安全读取 authorized_keys。'; return 1; }
        printf '保存为 %s_ssh.key，只复制 BEGIN 到 END（含首尾行）。\n' "${laddr//:/_}" > /dev/tty || return 1
        python3 -I - "$b/new.pub" > /dev/tty <<'PY' || { echo '生成或输出失败，请检查终端和 python3-cryptography。'; return 1; }
import sys
from pathlib import Path
from cryptography.hazmat.primitives import serialization as s
from cryptography.hazmat.primitives.asymmetric.ed25519 import Ed25519PrivateKey
k = Ed25519PrivateKey.generate()
Path(sys.argv[1]).write_bytes(k.public_key().public_bytes(s.Encoding.OpenSSH, s.PublicFormat.OpenSSH) + b' kjs-managed-ed25519\n')
sys.stdout.buffer.write(k.private_bytes(s.Encoding.PEM, s.PrivateFormat.OpenSSH, s.NoEncryption()))
PY
        { cat "$b/old.keys" && printf '\n' && cat "$b/new.pub"; } > "$b/test.keys" || return 1
        awk '!($1=="ssh-ed25519" && NF==3 && $3=="kjs-managed-ed25519")' "$b/old.keys" > "$b/final.keys" && cat "$b/new.pub" >> "$b/final.keys" || return 1
        if [[ -e $b/absent ]]; then keyfile read >/dev/null; [[ $? == 3 ]] || return 1; else keyfile read | cmp -s - "$b/old.keys" || return 1; fi
        keychange=1; keyfile write < "$b/test.keys" || return 1
    fi
    apply_mode() {
        local phase=$1 testcfg=$b/candidate check rule disable
        local -a rules=()
        if [[ $mode == key ]]; then
            local paths=".ssh/authorized_keys$oldpaths"
            if [[ $phase == test && " $eff " == *'/etc/ssh/kjs-keys/%u.pub'* ]]; then paths+=' /etc/ssh/kjs-keys/%u.pub'; fi
            rules+=('PubkeyAuthentication yes' "AuthorizedKeysFile $paths"); disable=PasswordAuthentication
        else
            rules+=('PasswordAuthentication yes'); disable=PubkeyAuthentication
            [[ $user != root ]] || rules+=('PermitRootLogin yes')
        fi
        [[ $phase != final ]] || rules+=("$disable no" 'KbdInteractiveAuthentication no')
        # Keep previous managed settings as fallbacks during the test phase.
        { cat "$b/base" && printf '\n%s\nMatch User %s\n' "$begin" "$user" && printf '    %s\n' "${rules[@]}" &&
          { [[ $phase != test ]] || awk -v a="$begin" -v z="$end" '$0==z {p=0} p && /^    / {print} $0==a {p=1}' "$b/sshd_config"; } && echo "$end"; } > "$testcfg" || return 1
        sshd -t -f "$testcfg" && check=$(sshd -T -f "$testcfg" -C "$ctx") || return 1
        if [[ $user == root ]] && grep -Eq '^permitrootlogin (no|forced-commands-only)$' <<< "$check"; then echo '拒绝应用：目标配置不允许常规 root 登录。'; return 1; fi
        for rule in "${rules[@]}"; do grep -Fxiq -- "$rule" <<< "$check" || { echo "现有策略冲突：$rule；未强制覆盖。"; return 1; }; done
        changed=1; replace_source "$conf" "$testcfg" "$b/sshd_config" && systemctl reload "$svc"
    }
    apply_mode test || return 1
    if [[ $mode == key ]]; then echo "请在客户端设置 chmod 600 ${laddr//:/_}_ssh.key，再用新终端测试："; echo "ssh -p $lport -o ControlPath=none -o IdentitiesOnly=yes -o PreferredAuthentications=publickey -i ${laddr//:/_}_ssh.key $user@服务器"
    else echo "请在新终端测试：ssh -p $lport -o ControlPath=none -o PreferredAuthentications=password -o PubkeyAuthentication=no $user@服务器"; fi
    confirm '若新连接已成功，请输入 y 关闭旧方式；其他输入恢复原配置。' || return 1
    apply_mode final || return 1
    if [[ $mode == key ]]; then
        keyfile read | cmp -s - "$b/test.keys" && keyfile write < "$b/final.keys" || return 1
        installed=final; echo "公钥已保存：$home/.ssh/authorized_keys"
    fi
    committed=1; echo "已切换 $user 的 SSH 登录方式。"
)

f2b_ready() {
    local tries=${1:-1} state
    while ((tries-- > 0)); do
        fail2ban-client ping >/dev/null 2>&1 && return 0
        ((tries == 0)) || sleep 0.5
    done
    state=$(systemctl is-active fail2ban 2>/dev/null) || :
    printf '%s\n' "无法连接 Fail2ban 控制套接字（服务状态：${state:-未知}）。" \
        '检查配置：sudo fail2ban-client -t' '查看启动日志：sudo journalctl -u fail2ban -b -n 50 --no-pager' >&2
    return 1
}

f2b_install() (
    local cfg=/etc/fail2ban/jail.local old=/etc/fail2ban/jail.d/99-kjs.local
    local b j path changed=0 restore_action=stop
    . /etc/os-release || return 1
    [[ $ID == debian || $ID == ubuntu ]] && [[ $EUID == 0 && -d /run/systemd/system ]] || { echo '需要 Debian/Ubuntu、systemd 和 root 权限。'; return 1; }
    lock_task fail2ban || { echo '另一个安装正在进行。'; return 1; }
    check_jails() {
        local path first
        for path in "${cfg%/*}" "${old%/*}"; do
            [[ ! -L $path && ( ! -e $path || -d $path ) ]] || { echo "不使用异常配置目录：$path"; return 1; }
        done
        for path in "$cfg" "$old"; do
            [[ -e $path || -L $path ]] || continue
            [[ ! -L $path && -f $path ]] && IFS= read -r first < "$path" && [[ $first == '# kjs-fail2ban' ]] || { echo "不覆盖非工具箱配置：$path"; return 1; }
        done
        return 0
    }
    check_jails || return 1
    confirm '安装 Fail2ban？同一 IP 在 1 小时内 SSH 认证失败 3 次将永久封禁所有端口。请保留备用控制台。' || return 0
    apt-get install -y fail2ban python3-systemd || return 1
    b=$(backup) || return 1
    check_jails || return 1
    for path in "$cfg" "$old"; do
        [[ ! -f $path ]] || cp --preserve=all -- "$path" "$b/${path##*/}" || return 1
    done
    {
        echo '# kjs-fail2ban' || return 1
        for j in sshd recidive; do
            printf '[%s]\nenabled = true\nfindtime = 3600\nmaxretry = 3\nbantime = -1\n' "$j" || return 1
            if [[ $j == sshd ]]; then printf '%s\n' 'backend = systemd' 'banaction = %(banaction_allports)s'; else echo 'backend = polling'; fi || return 1
        done
    } > "$b/jail" || return 1
    systemctl is-active --quiet fail2ban && restore_action=restart
    restore_jail() {
        trap - EXIT; trap '' HUP INT TERM
        ((changed)) || return 0
        local path orig failed=0
        for path in "$cfg" "$old"; do
            orig=$b/${path##*/}
            if [[ -f $orig ]]; then replace_source "$path" "$orig"; else rm -f -- "$path"; fi || { echo "恢复失败：$path；备份：$b" >&2; failed=1; }
        done
        ((failed == 0)) || return 1
        systemctl "$restore_action" fail2ban || echo '请检查 fail2ban 服务。' >&2
        echo '已撤销本次 jail 配置，已安装的软件包保留。'
    }
    on_rollback restore_jail
    changed=1
    replace_source "$cfg" "$b/jail" || return 1
    [[ ! -f $b/${old##*/} ]] || rm -- "$old" || return 1
    fail2ban-client -t && systemctl start fail2ban && f2b_ready 21 && fail2ban-client reload || return 1
    for j in sshd recidive; do
        fail2ban-client status "$j" && [[ $(fail2ban-client get "$j" findtime) == 3600 && $(fail2ban-client get "$j" maxretry) == 3 && $(fail2ban-client get "$j" bantime) == -1 ]] || { echo "$j 未应用预期策略，请检查已有配置。"; return 1; }
    done
    systemctl enable fail2ban || return 1
    changed=0; echo 'Fail2ban 已启用。sshd 统计 SSH 失败，recidive 统计重复封禁。'
)

f2b_manage() {
    local j ip rc=0
    ((EUID == 0)) && command -v fail2ban-client >/dev/null || { echo '请先安装 Fail2ban，再用 sudo kjs 操作。'; return 1; }
    f2b_ready || return 1
    if [[ $1 != status ]]; then
        read -r -p '输入要解封的 IP（IPv4 或 IPv6）：' ip || return 1
        [[ $ip != *%* ]] && ip=$(python3 -Ic 'import ipaddress,sys; print(ipaddress.ip_address(sys.argv[1]))' "$ip" 2>/dev/null) || { echo '请输入单个有效 IP，不接受域名或网段。'; return 1; }
        confirm "从 sshd 和 recidive 解封 $ip？" || return 0
    fi
    for j in sshd recidive; do
        if [[ $1 == status ]]; then fail2ban-client status "$j"
        else printf '%s 解封条数：' "$j"; fail2ban-client set "$j" unbanip "$ip"; fi || rc=1
    done
    return "$rc"
}

mount_disk() (
    local dev name target fs serial uuid points b created=0 table=/etc/fstab
    (( EUID == 0 )) || { echo '请用 sudo kjs 挂载数据盘。'; return 1; }
    lsblk -p -o NAME,TYPE,SIZE,FSTYPE,MOUNTPOINTS || return 1
    read -r -p '输入数据设备路径（例如 /dev/vdb1，回车取消）：' dev || return 1
    [[ -n $dev ]] || return 0
    [[ $dev == /dev/* && -b $dev ]] && dev=$(readlink -f -- "$dev") || { echo '不是有效的块设备。'; return 1; }
    lock_task mount || { echo '另一个挂载操作正在进行。'; return 1; }
    inspect_disk() {
        local kind
        kind=$(lsblk -nr -o TYPE -- "$dev") && [[ $kind == disk || $kind == part ]] &&
            blkid -p -s TYPE -o value -- "$dev"
    }
    fs=$(inspect_disk) || { echo '设备正在使用、有子设备或无可识别的文件系统。'; return 1; }
    case $fs in ext2|ext3|ext4|xfs|vfat|exfat) ;; *) echo "不支持挂载此类型：$fs"; return 1;; esac
    serial=$(lsblk -dnro MAJ:MIN -- "$dev") || return 1
    uuid=$(blkid -p -s UUID -o value -- "$dev") && [[ $uuid =~ ^[[:xdigit:]-]+$ ]] &&
        [[ $(blkid -c /dev/null -t "UUID=$uuid" -o device) == "$dev" ]] || { echo '无法确认唯一的文件系统 UUID。'; return 1; }
    points=$(lsblk -nr -o MOUNTPOINTS -- "$dev") || return 1
    if [[ -z $points ]]; then
        read -r -p "挂载位置 [/mnt/${dev##*/}]（目录名、/mnt/目录名 或 /www）：" name || return 1
        name=${name:-${dev##*/}}
    else
        name=$points
    fi
    if [[ $name == /www ]]; then target=/www
    elif [[ $name =~ ^(/mnt/)?([a-zA-Z0-9_-][a-zA-Z0-9_.-]*)$ && -d /mnt && ! -L /mnt ]]; then target=/mnt/${BASH_REMATCH[2]}
    else echo '仅支持 /www 或 /mnt 下的单个目录。'; return 1; fi
    available_target() {
        local entry
        [[ ! -L $target ]] || return 1
        [[ ! -e $target ]] || { [[ -d $target ]] && ! mountpoint -q -- "$target" &&
            entry=$(find "$target" -mindepth 1 -maxdepth 1 -printf x -quit) && [[ -z $entry ]]; }
    }
    if [[ -z $points ]] && ! available_target; then echo "$target 不可用：需要不存在或未挂载的空目录，不会覆盖原有文件。"; return 1; fi
    [[ -f $table && ! -L $table ]] || { echo 'fstab 不可用。'; return 1; }
    if findmnt --fstab --evaluate --source "$dev" >/dev/null || findmnt --fstab --mountpoint "$target" >/dev/null; then
        echo 'fstab 中已有该设备或目录的配置，未重复写入。'; return 1
    fi
    confirm "将 $dev 挂载到 $target，并将 UUID=$uuid 写入 /etc/fstab 以便开机自动挂载？" || return 0
    [[ $(inspect_disk) == "$fs" && $(blkid -p -s UUID -o value -- "$dev") == "$uuid" && $(lsblk -dnro MAJ:MIN -- "$dev") == "$serial" ]] || { echo '设备状态已变化，已取消。'; return 1; }
    b=$(backup) && cp --preserve=all -- "$table" "$b/fstab" && cp -- "$b/fstab" "$b/candidate" || return 1
    printf '\nUUID=%s %s %s nosuid,nodev,nofail 0 0\n' "$uuid" "$target" "$fs" >> "$b/candidate" || return 1
    if [[ -z $points ]]; then
        points=$(lsblk -nr -o MOUNTPOINTS -- "$dev") && [[ -z $points ]] && available_target || { echo '设备或目录状态已变化，已取消。'; return 1; }
        if [[ ! -d $target ]]; then mkdir -m 755 -- "$target" || return 1; created=1; fi
        mount -t "$fs" -o nosuid,nodev -- "$dev" "$target" || { ((created)) && rmdir -- "$target"; return 1; }
    fi
    [[ $(findmnt -nro MAJ:MIN --mountpoint "$target") == "$serial" ]] &&
        findmnt --verify --tab-file "$b/candidate" && [[ ! -L $table ]] && cmp -s "$table" "$b/fstab" &&
        replace_source "$table" "$b/candidate" "$b/fstab" || { echo '未保存开机配置，当前挂载保持不变。'; return 1; }
    [[ ! -d /run/systemd/system ]] || systemctl daemon-reload || echo '请执行 systemctl daemon-reload 重新加载配置。' >&2
    echo "已配置开机自动挂载：UUID=$uuid → $target；原配置备份：$b/fstab"
)

server_ops() (
    local unit
    case $1 in
        1) [[ ! -r /etc/os-release ]] || . /etc/os-release
           printf '系统：%s\n内核和架构：' "${PRETTY_NAME:-Linux}"; uname -rm
           uptime; free -h; df -h -x tmpfs -x devtmpfs ;;
        2) command -v ss >/dev/null || { echo '查看监听端口需要 iproute2（ss）。'; return 1; }
           ((EUID == 0)) || echo '提示：普通账号可能看不到其他用户的进程信息。'
           ss -lntup ;;
        3) systemctl --no-pager --failed --type=service ;;
        4) read -r -p '输入服务名（例如 ssh 或 fail2ban，回车取消）：' unit || return 1
           [[ -n $unit ]] || return 0
           [[ $unit =~ ^[a-zA-Z0-9_][a-zA-Z0-9_.@:-]*$ ]] || { echo '无效服务名。'; return 1; }
           [[ $unit == *.service ]] || unit+=.service
           journalctl --no-pager -b -n 50 -u "$unit" ;;
        5) command -v apt-get >/dev/null || { echo '本机未安装 APT。'; return 1; }
           ((EUID == 0)) || { echo '请用 sudo kjs 刷新软件包索引。'; return 1; }
           confirm '刷新 APT 索引（不升级软件包）？' || return 0
           apt_refresh ;;
        6) mount_disk ;;
    esac
)

render_trixie() {
    local records=-0777 # Deb822 fields can span multiple lines.
    [[ $2 != list ]] || records=-012
    REPOS=$repos FORMAT=$2 perl "$records" -pe '
        BEGIN { for (split /\n/, $ENV{REPOS}) { $deb{$1}=1 if /^Debian (\S+?)\/?$/ } }
        sub uri { my $u=shift; $u =~ s{/$}{}; die "未知或第三方仓库，请先核对并禁用：$u\n" unless $deb{$u} }
        sub suite { my $s=shift; $s =~ s/^(bookworm|trixie)(?=$|-(updates|security|backports)$)/trixie/ or die "不支持的发行版：$s\n"; $s }
        if ($ENV{FORMAT} eq "list") {
            next if /^\s*(?:#|$)/;
            s{^(\h*deb(?:-src)?\h+(?:\[[^\]]+\]\h+)?(\S+)\h+)(\S+)}{uri($2); $1.suite($3)}e or die "不支持的 list 格式\n";
        } else {
            my @p=split /(^\h*\r?\n)/m, $_,-1;
            for (@p) { next if /^Enabled:\h*(?:no|false|off|0)\h*\r?$/im || !/^\h*[^#\s]/m;
                /^URIs:\h*([^\r\n]*(?:\r?\n\h+[^\r\n]*)*)/im or die "缺少 URIs\n"; uri($_) for split " ",$1;
                s{^(Suites:)([^\r\n]*(?:\r?\n\h+[^\r\n]*)*)}{my ($k,$v)=($1,$2); $v =~ s/(\S+)/suite($1)/ge; $k.$v}ime or die "缺少 Suites\n";
            } $_=join "",@p;
        }' -- "$1"
}

install_kjs() (
    local dest=/usr/local/bin/kjs self tmp download=''
    if [[ -f ${BASH_SOURCE[0]} ]]; then
        self=$(readlink -f -- "${BASH_SOURCE[0]}") || return 1
    else
        # Process substitution is a consumed pipe, not a reusable script file.
        download=$(mktemp) || return 1
        trap 'rm -f -- "$download"' EXIT
        curl -fsSL --proto '=https' --proto-redir '=https' https://raw.githubusercontent.com/Keyboardgo/linux/main/linux.sh -o "$download" &&
            grep -Fqx '# kjs-linux-toolbox' "$download" && bash -n "$download" || { echo '未取得有效的工具箱脚本，未安装。' >&2; return 1; }
        self=$download
    fi
    if [[ $self == "$dest" ]]; then
        [[ ${1:-} != --install ]] || { echo '请对上传的新版 linux.sh 执行 --install，而不是对已安装的 kjs 执行。' >&2; return 1; }
        return 0
    fi
    if (( EUID != 0 )); then
        echo '安装 kjs 到 /usr/local/bin 需要 sudo 授权。' >&2
        sudo -- bash "$self" --install; return $?
    fi
    if [[ -L $dest || -e $dest ]] && ! { [[ -f $dest && ! -L $dest ]] && grep -Fqx '# kjs-linux-toolbox' "$dest"; }; then echo "$dest 已被其他文件占用，未覆盖。"; return 1; fi
    install -d /usr/local/bin && tmp=$(mktemp /usr/local/bin/.kjs.XXXXXXXX) || return 1
    trap 'rm -f -- "$tmp"; [[ -z $download ]] || rm -f -- "$download"' EXIT
    install -m 755 -- "$self" "$tmp" && bash -n "$tmp" && cmp -s -- "$self" "$tmp" && mv -fT -- "$tmp" "$dest" &&
        cmp -s -- "$self" "$dest" && echo '已安装 kjs，以后输入 kjs 即可打开菜单。'
)

clean_system() (
    local failed=0 ran=0
    (( EUID == 0 )) || { echo '请用 sudo kjs 执行系统清理。'; return 1; }
    if command -v apt-get >/dev/null; then
        echo 'APT 自动卸载预览：请核对不再被依赖的软件包。'
        apt-get -s autoremove || { echo '无法预览卸载计划，已停止，未清理。' >&2; return 1; }
    fi
    confirm '按 APT 判断卸载多余依赖、清空下载缓存、清理过期临时文件、按 logrotate 策略轮转日志，并删除超过 30 天的归档 journal？删除后无法撤销。' || { echo '已取消，未清理。'; return 0; }
    clean_step() {
        local label=$1; shift
        command -v "$1" >/dev/null || { echo "跳过$label：未安装 $1。"; return; }
        ran=1
        if "$@"; then echo "$label：完成。"; else echo "$label：失败。" >&2; failed=1; fi
    }
    clean_step '卸载无用依赖' apt-get -y autoremove
    clean_step 'APT 缓存清理' apt-get clean
    clean_step '临时文件清理' systemd-tmpfiles --clean --prefix=/tmp --prefix=/var/tmp
    [[ ! -f /etc/logrotate.conf ]] || clean_step '传统日志轮转' logrotate /etc/logrotate.conf
    clean_step '旧系统日志清理' journalctl --vacuum-time=30d
    (( ran && !failed ))
)

main() {
    local n page=main
    install_kjs || echo 'kjs 入口未更新，仍可通过本脚本打开菜单。' >&2
    while :; do
        case $page in main) printf '\nLinux 工具箱 | kjs\n1. 系统换源\n2. SSH 模式\n3. Fail2ban\n4. 服务器运维\n5、系统升级\n6、系统清理垃圾\n0. 退出\n';;
            ops) printf '\n服务器运维\n1. 系统、负载、内存和磁盘概览\n2. 查看本机监听端口及进程\n3. 查看失败的 systemd 服务\n4. 查看服务日志（本次启动，最近 50 条）\n5. 刷新 APT 索引\n6. 挂载数据盘\n0. 返回\n';;
            repo) printf '\n系统换源\n1. 阿里源\n2. 官方源\n0. 返回\n';;
            ssh) printf '\nSSH 模式\n1. 开启密钥登录，关闭密码登录\n2. 关闭密钥登录，开启密码登录\n3. 修改 SSH 端口\n0. 返回\n';;
            f2b) printf '\nFail2ban\n1. 安装 Fail2ban\n2. 配置 Fail2ban\n0. 返回\n';;
            jail) printf '\n配置 Fail2ban\n1. 查看封禁状态\n2. 按 IP 解封\n0. 返回\n';; esac
        read -r -p '请选择：' n || break
        case $page:$n in main:1) page=repo;; main:2) page=ssh;; main:3) page=f2b;; main:0) break;; jail:0) page=f2b;; *:0) page=main;;
            main:4) page=ops;; main:5) sources trixie;; main:6) clean_system;; ops:[1-6]) server_ops "$n";;
            ssh:1) ssh_mode key;; ssh:2) ssh_mode password;; ssh:3) ssh_port;;
            f2b:1) f2b_install;; f2b:2) page=jail;; jail:1) f2b_manage status;; jail:2) f2b_manage unban;;
            repo:1) sources ali;; repo:2) sources official;; *) echo '无效选项。';; esac
    done
}
if [[ ${BASH_SOURCE[0]} == "$0" ]]; then
    if [[ ${1:-} == --install ]]; then install_kjs --install; else main; fi
fi
