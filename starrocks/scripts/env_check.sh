#!/usr/bin/env bash
# StarRocks 基础环境巡检。单文件，采集节点不需要安装本脚本。
if [ -z "$BASH_VERSION" ]; then exec bash "$0" "$@"; fi
export LC_ALL=C
set -o pipefail

usage() {
    cat <<'HELP'
用法
  bash env_check.sh -l '192.168.1.11,192.168.1.12'
  bash env_check.sh -h 192.168.1.11 -P 9030 -u audit --ask-password
  -l LIST      指定 SSH 目标，逗号、空格、分号分隔。无需数据库账号
  -h FE -P PORT -u USER -p PASSWORD    FE 默认 127.0.0.1:9030，数据库用户默认 root
  --ask-password     交互输入数据库密码，避免将明文写入命令行
  --ssh-user USER    默认当前 Linux 用户，需免密并预先信任各目标主机密钥
  --ssh-port PORT    默认使用 SSH 配置
  --identity FILE    SSH 私钥路径
  --min-jdk N        指定 FE 最低 JDK 主版本，缺省仅记录实际运行版本
  --color MODE       auto（默认，终端彩色）、always（含管道）、never（纯文本）
  --no-color         等同 --color never。auto 模式遵循 NO_COLOR 和 TERM=dumb
  --help             显示帮助

颜色：通过绿色，不符合红色，建议黄色，持久化建议蓝色，未采集紫色，失败粗红色。
使用 tee 时如需保留颜色，可加 --color always，日志也会包含 ANSI 控制码。
默认仅检查。自动模式通过 mysql 查询 FE、BE、CN。两种模式均检查运行中进程。
CPU 指令集只记录。持久化检查核对配置文件，不推断重启后的最终加载顺序。
退出码 0 正常或仅有建议，1 有不符合项，2 参数错误、采集不完整或操作失败。

以下选项会改变目标节点，日常巡检请勿使用
  -o update    远端备份后仅调高不足的 sysctl 下限，复查运行值和配置文件。
               账号限制、SELinux、THP、内存提交和网络策略留给管理员复核。
  --init-deploy --nodes LIST --manager-node SOURCE --new-user USER
               --new-user-password PASSWORD -u LOGIN -p PASSWORD
               为指定用户初始化节点互信，需要 sshpass。已有账号保留密码，不授予免密 sudo。
HELP
}

# BEGIN NODE
export LC_ALL=C
export PATH="$PATH:/usr/sbin:/sbin"
set -o pipefail
info() { printf '[仅记录] %s\n' "$*"; }
pass() { printf '[通过] %s%s\n' "$1" "${2:+  $2}"; }
skip() { printf '[跳过] %s\n' "$1"; }
gap()  { printf '[未采集] %s\n' "$1"; }
issue() {
    printf '[不符合] %s  当前 %s，要求 %s。原因：%s\n' "$1" "$2" "$3" "$4"
}
advise() {
    printf '[建议优化] %s  当前 %s，建议 %s。原因：%s\n' "$1" "$2" "$3" "$4"
}
run_limited() {
    if command -v timeout >/dev/null 2>&1; then
        timeout -k 2 6 "$@"
    else
        "$@"
    fi
}

check_min() {
    local name=$1 value=$2 minimum=$3 reason=$4
    if [[ $value == unlimited ]]; then
        pass "$name" "$value"
    elif [[ ! $value =~ ^[0-9]+$ ]]; then
        gap "$name"
    elif (( 10#$value < minimum )); then
        "${5:-issue}" "$name" "$value" "≥ $minimum" "$reason"
    else
        pass "$name" "$value"
    fi
}

check_equal() {
    if [[ -z $2 ]]; then gap "$1"
    elif [[ $2 == "$3" ]]; then pass "$1" "$2"
    else "${5:-issue}" "$1" "$2" "$3" "$4"; fi
}

check_swap() {
    local swap=$1 devices=$2
    if [[ ! $swap =~ ^[0-9]+$ || ! $devices =~ ^[0-9]+$ ]]; then
        gap '无法读取 SwapTotal 或 /proc/swaps'
    elif (( (swap == 0) != (devices == 0) )); then
        gap 'SwapTotal 与 /proc/swaps 不一致，请复核'
    elif (( swap == 0 )); then
        pass 'Swap 已关闭'
        pass vm.swappiness '未启用 Swap，无需调整'
    else
        issue 'Swap 容量' "$swap KiB" '0 KiB' 'Swap 已启用，内存不足时换页可能拖慢查询和心跳。'
        check_sysctl vm.swappiness equal 0 '启用 Swap 时，较高的换出倾向可能引起查询延迟抖动。' advise
    fi
}

check_thp() {
    local key raw mode
    for key in enabled defrag; do
        if ! read -r raw 2>/dev/null < "$1/$key" || [[ $raw != *'['*']'* ]]; then
            gap "THP $key"
            continue
        fi
        mode=${raw#*\[}
        mode=${mode%%\]*}
        if [[ $key == enabled && $mode == never ]]; then
            pass 'THP enabled' never
            skip 'THP defrag（透明大页已关闭）'
            return
        fi
        check_equal "THP $key" "$mode" madvise '按应用请求使用大页和整理内存，可减少主动整理带来的抖动。' advise
    done
}

record_cpu_features() {
    local arch=$1 cpuinfo=$2 pattern feature result
    case $arch in
        x86_64|i?86) pattern=avx2; feature=AVX2 ;;
        aarch64|arm*) pattern='asimd|neon'; feature='ASIMD/NEON' ;;
        *) printf '[仅记录] CPU %s 指令集  未定义该架构的识别规则\n' "$arch"; return ;;
    esac
    result=$(awk -v f="$pattern" '/^(flags|Features)[[:space:]]*:/ {
        total++
        if ($0 ~ ("[[:space:]](" f ")([[:space:]]|$)")) found++
    } END {
        if (total) printf "%d/%d 条特性记录包含该指令集", found, total
    }' "$cpuinfo" 2>/dev/null) || result=''
    printf '[仅记录] CPU %s 指令集 %s  %s\n' "$arch" "$feature" "${result:-未采集到 CPU 特性信息}"
}


map_floor() {
    local mem=$1 threshold=262144
    [[ $mem =~ ^[0-9]+$ ]] || return 1
    if ((mem >= 1000)); then threshold=8388608
    elif ((mem >= 500)); then threshold=4194304
    elif ((mem >= 240)); then threshold=2097152
    elif ((mem >= 120)); then threshold=1048576
    elif ((mem >= 60)); then threshold=524288
    fi
    echo "$threshold"
}

# 只读配置，不 source 或 eval 目标机的配置文件。保留来源以便识别重复设置。
persisted() {
    local key=$1
    shift
    awk -v key="$key" '
        {sub(/[;#].*/, ""); gsub(/[[:space:]]/, ""); sub(/^-/, ""); gsub(/\//, ".", $0)}
        index($0,key "=")==1 {print substr($0,length(key)+2), FILENAME ":" FNR}
    ' "$@"
}

check_sysctl() {
    local key=$1 op=$2 required=$3 reason=$4 value lines configured origin
    local -a files=()
    if ! read -r value 2>/dev/null < "/proc/sys/${key//./\/}" || [[ ! $value =~ ^[0-9]+$ ]]; then
        gap "$key 无法获取当前值"
        return
    fi
    if [[ $op == info ]]; then
        info "$key=$value，$reason"
    elif [[ $key == vm.overcommit_memory && $value == 2 ]]; then
        issue "$key" 2 1 '严格提交模式下大额预留可能失败，需复核 CommitLimit。'
    else
        "check_$op" "$key" "$value" "$required" "$reason" "${5:-issue}"
    fi
    for origin in /etc/sysctl.conf /etc/sysctl.d/*.conf; do
        if [[ $origin != /etc/sysctl.conf && $origin -ef /etc/sysctl.conf ]]; then continue; fi
        [[ -f $origin ]] && files+=("$origin")
    done
    if (( ! ${#files[@]} )); then
        info "$key 未找到本地持久化配置文件"
    elif ! lines=$(persisted "$key" "${files[@]}" 2>/dev/null); then
        gap "$key 持久化配置不可读"
    elif [[ -z $lines ]]; then
        info "$key 未在 /etc/sysctl.conf、/etc/sysctl.d 中显式配置"
    else
        while read -r configured origin; do
            if [[ $op == info ]]; then
                info "$key 持久化 $origin=$configured"
            elif [[ $configured != "$value" ]]; then
                advise "$key 持久化 $origin" "$configured" "核对运行值 $value" '配置与当前生效值不同，需确认覆盖顺序。'
            else
                pass "$key 持久化 $origin" "$value"
            fi
        done <<< "$lines"
    fi
}

check_environment() {
    local selinux policy allocated unused maximum arch count os
    os=$(awk -F= '/^PRETTY_NAME=/{print $2;exit}' /etc/os-release 2>/dev/null)
    arch=$(uname -m)
    count=$(getconf _NPROCESSORS_ONLN 2>/dev/null)
    info "系统 ${os:-未知}，内核 $(uname -r)，架构 $arch，逻辑 CPU ${count:-未知}，内存 ${memory_gib:-未知} GiB"
    record_cpu_features "$arch" /proc/cpuinfo
    check_swap "$(awk '/^SwapTotal:/ {print $2; exit}' /proc/meminfo 2>/dev/null)" \
        "$(awk 'END{if(NR)print NR-1}' /proc/swaps 2>/dev/null)"
    check_sysctl vm.overcommit_memory equal 1 '内核会估算可用内存，可能拒绝较大的虚拟内存预留请求。' advise
    check_sysctl net.core.somaxconn min 1024 '连接队列过小，突发连接可能排队或超时。'
    check_sysctl net.ipv4.tcp_abort_on_overflow info '' '由客户端重试策略决定，不作合规判定'
    check_sysctl kernel.pid_max min 200000 '高并发时进程和线程共用编号空间，耗尽后无法创建新线程。' advise
    check_sysctl kernel.threads-max min 120000 '整机线程上限较低，并发任务增加时可能无法创建线程。' advise
    check_sysctl fs.nr_open min 655350 '该上限会限制单进程可设置的 nofile 硬限制。' advise
    if read -r allocated unused maximum 2>/dev/null < /proc/sys/fs/file-nr &&
       [[ $allocated =~ ^[0-9]+$ && $maximum =~ ^[1-9][0-9]*$ ]]; then
        if (( allocated >= maximum )); then
            issue fs.file-max "已分配 $allocated / $maximum" '整机有剩余文件句柄' '整机文件句柄耗尽可能使新文件打开失败。'
        else
            pass 'fs.file-max 尚未耗尽' "已分配 $allocated / $maximum"
        fi
    else gap 'fs.file-max 和 file-nr'; fi
    if [[ -n $map_target ]]; then
        check_sysctl vm.max_map_count min "$map_target" '按内存分档的映射数量参考值，需结合实际映射数判断。' advise
    else
        gap '无法读取总内存，不能计算 vm.max_map_count 档位'
    fi
    check_thp /sys/kernel/mm/transparent_hugepage
    selinux=$(run_limited getenforce 2>/dev/null)
    case $selinux in
        Disabled|Permissive) pass SELinux "$selinux" ;;
        Enforcing) advise SELinux "$selinux" '核对服务权限' '需要结合拒绝日志确认策略是否影响部署。' ;;
        *) gap 'SELinux 状态不可用' ;;
    esac
    if [[ -r /etc/selinux/config ]]; then
        policy=$(awk -F= '/^[ \t]*SELINUX[ \t]*=/{gsub(/[ \t]/,"",$2); print tolower($2); exit}' /etc/selinux/config)
        if [[ -z $policy ]]; then gap '未读到 SELinux 持久化模式'
        elif [[ -n $selinux && $policy != "$(echo "$selinux" | tr A-Z a-z)" ]]; then
            advise SELinux持久化 "$policy" "核对 $selinux" '运行状态与配置文件不同。'
        else info "SELinux 配置 $policy"; fi
    elif [[ -e /etc/selinux/config ]]; then gap '/etc/selinux/config 不可读'; fi
}

# 每种限制合并软硬值。只有 BE/CN 的 nofile 软限制使用默认启动检查值。
check_limit_pair() {
    local label=$1 key=$2 soft=$3 hard=$4 name="$1 $2" current="软限制 $3，硬限制 $4"
    if [[ ! $soft =~ ^([0-9]+|unlimited)$ || ! $hard =~ ^([0-9]+|unlimited)$ ]]; then
        gap "$name 软硬限制不完整"
        return
    fi
    case $key in
        nofile)
            if [[ $label == BE\ * || $label == CN\ * ]] && [[ $soft != unlimited ]] && (( soft < 60000 )); then
                issue "$name" "$current" '软限制 ≥ 60000（默认启动检查值）' '重启时可能无法通过文件描述符检查，请核实实际 min_file_descriptor_number 配置。'
                return
            fi
            if limit_below "$soft" 655350 || limit_below "$hard" 655350; then
                advise "$name" "$current" '软硬限制均 ≥ 655350' '高并发时数据文件、日志和网络连接会占用文件句柄，需为峰值预留余量。'
                return
            fi ;;
        nproc)
            if limit_below "$soft" 65535 || limit_below "$hard" 65535; then
                advise "$name" "$current" '软硬限制均 ≥ 65535' "同一用户的进程共享线程配额，峰值时可能无法创建线程。"
                return
            fi ;;
        stack)
            name+='（字节）'
            if [[ $soft == unlimited ]]; then
                advise "$name" "$current" '软限制显式设置为 8388608（8 MiB）' '未指定栈大小的新线程可能回退到较小的架构默认栈。'
                return
            elif limit_below "$soft" 8388608 || limit_below "$hard" 8388608; then
                advise "$name" "$current" '软硬限制至少 8388608（8 MiB）' '默认线程栈较小时，深层调用更容易耗尽栈空间。'
                return
            fi ;;
        memlock|as)
            name+='（字节）'
            if [[ $soft != unlimited || $hard != unlimited ]]; then
                if [[ $key == memlock ]]; then
                    advise "$name" "$current" '核对锁定内存需求，参考值 unlimited' '可锁定内存受限时，代码段可能无法常驻内存，可核对 mlock 失败日志。'
                else
                    advise "$name" "$current" '核对地址空间需求，参考值 unlimited' '虚拟地址空间受限时，大额内存预留可能失败。'
                fi
                return
            fi ;;
    esac
    pass "$name" "$current"
}

limit_below() {
    [[ $1 != unlimited ]] && (( 10#$1 < $2 ))
}

# /proc/PID/limits 同时提供软硬限制。栈和锁定内存的单位为字节。
check_limits() {
    local label=$1 pid=$2 values key soft hard wanted
    if ! values=$(awk '
        /^Max open files /     {print "nofile", $4, $5}
        /^Max processes /      {print "nproc", $3, $4}
        /^Max stack size /     {print "stack", $4, $5}
        /^Max locked memory /  {print "memlock", $4, $5}
        /^Max address space /  {print "as", $4, $5}
    ' "/proc/$pid/limits" 2>/dev/null) || [[ -z $values ]]; then
        gap "$label 进程限制不可读"
        return
    fi
    for wanted in nofile nproc stack memlock as; do
        grep -q "^$wanted " <<< "$values" || gap "$label $wanted 缺失"
    done
    while read -r key soft hard; do
        check_limit_pair "$label" "$key" "$soft" "$hard"
    done <<< "$values"
}

# FE 使用实际 Java 可执行文件定位版本，SSH 会话的 JAVA_HOME 可能与服务不同。
check_fe_java() {
    local pid=$1 exe home version
    if ! exe=$(readlink "/proc/$pid/exe" 2>/dev/null) || [[ $exe != */bin/java ]]; then
        gap "FE PID=$pid 无法读取运行中的 Java 路径"
        return
    fi
    home=${exe%/bin/java}
    if [[ $home == */jre && -r ${home%/jre}/release ]]; then home=${home%/jre}; fi
    version=$(awk -F'"' '/^JAVA_VERSION=/ {sub(/^1\./,"",$2); split($2,v,/[^0-9]/); print v[1]; exit}' "$home/release" 2>/dev/null)
    if [[ ! $version =~ ^[0-9]+$ ]]; then gap "FE PID=$pid 运行 JDK 版本不可读"
    elif [[ -z $min_jdk ]]; then info "FE PID=$pid 运行 JDK $version ($exe)"
    else check_min "FE PID=$pid Java 主版本" "$version" "$min_jdk" '低于指定的最低 JDK 版本。'; fi
    local heap
    heap=$(tr '\0' '\n' < "/proc/$pid/cmdline" | awk '/^-Xmx[0-9]+[kKmMgGtT]?$/{v=$0} END{print v}')
    info "FE PID=$pid JVM ${heap:-未显式设置 Xmx}"
}

detect_processes() {
    # start_backend.sh 的 CN 参数为 --cn。仅传递 PID 和角色，不输出完整命令行。
    run_limited ps -eww -o pid=,comm=,args= 2>/dev/null | awk '
        $2=="starrocks_be" && $4!="meta_tool" {
            print $1, ($0 ~ /[[:space:]]--cn([[:space:]]|$)/ ? "CN" : "BE")
        }
        $2=="java" && /[[:space:]]com\.starrocks\.StarRocksFE([[:space:]]|$)/ {print $1, "FE"}
    '
}

check_host() {
    local host offset sync
    host=$(uname -n)
    if ! command -v getent >/dev/null; then gap '缺少 getent，无法检查主机名解析'
    elif run_limited getent hosts "$host" >/dev/null 2>&1; then pass '本机主机名解析' "$host"
    else issue '本机主机名解析' "$host 无法解析" '能解析' '按主机名访问时可能找不到本节点。'; fi
    offset=$(date +%z)
    check_equal '时区 UTC 偏移' "$offset" "$source_offset" '节点与巡检发起机的当前时区偏移不同，日志时间可能不一致。'
    if sync=$(run_limited chronyc -n tracking 2>/dev/null) && [[ $sync == *'Leap status'* ]]; then
        if [[ $sync == *'Not synchronised'* || $sync == *'Not synchronized'* ]]; then
            issue 'Chrony' '未同步' '已同步' '节点时钟偏差可能影响分布式事务及日志排查。'
        else pass 'Chrony 时钟同步'; fi
    elif command -v ntpstat >/dev/null; then
        run_limited ntpstat >/dev/null 2>&1
        case $? in
            0) pass 'NTP 时钟同步' ;;
            1) issue NTP '未同步' '已同步' '节点时钟偏差可能影响分布式事务及日志排查。' ;;
            *) gap '无法确认 NTP 同步状态' ;;
        esac
    elif run_limited ntpq -pn 2>/dev/null | grep -E '^[*o]' >/dev/null; then
        pass 'NTP 时钟同步'
    else gap '无法通过 chronyc、ntpstat 或 ntpq 确认时钟同步'; fi

}


check_limit_files() {
    local owner=$1 f entries
    local -a files=()
    for f in /etc/security/limits.conf /etc/security/limits.d/*.conf; do
        [[ -f $f ]] && files+=("$f")
    done
    if (( ! ${#files[@]} )); then gap "$owner limits 持久化配置不可用"; return; fi
    if ! entries=$(awk -v user="$owner" -v groups="$(id -Gn "$owner" 2>/dev/null)" '
        BEGIN{n=split(groups,g," ");for(i=1;i<=n;i++) member["@" g[i]]=1}
        ($1==user || (user!="root" && ($1=="*" || $1 in member))) &&
        $2~/^(hard|soft|-)$/ && $3~/^(nofile|nproc|stack|memlock|as)$/ {
            print $1,$2,$3,$4,FILENAME ":" FNR
        }' "${files[@]}" 2>/dev/null); then
        gap "$owner limits 配置不可读"; return
    fi
    if [[ -z $entries ]]; then info "$owner 未匹配到显式 limits 配置，实际值见进程限制"; return; fi
    local domain kind key value source floor
    while read -r domain kind key value source; do
        case $key in
            nofile) floor=655350 ;;
            nproc) floor=65535 ;;
            stack) floor=8192 ;;
            *) floor=0 ;;
        esac
        if [[ $value =~ ^[0-9]+$ ]] && (( value < floor )); then
            advise "$owner 持久化 $domain $kind $key ($source)" "$value" "≥ $floor" '检查配置优先级，重新登录后限制可能变化。'
        else info "$owner 持久化 $domain $kind $key=$value ($source)"; fi
    done <<< "$entries"
}

check_directory() {
    local label=$1 path=$2 owner=$3 stats fs total free inodes available used mount target
    if [[ $path != /* || $path == *'$'* || $path == *[[:cntrl:]]* ]]; then
        gap "$label 无法解析目录"; return
    fi
    if [[ ! -d $path ]]; then gap "$label $path 不存在或不可访问"; return; fi
    if [[ $label != 根目录 ]]; then
        if [[ $owner == "$(id -un)" ]]; then
            if [[ -r $path && -w $path && -x $path ]]; then pass "$label $path 权限" "$owner"
            else issue "$label $path 权限" "$owner" '可读写且能进入' '服务可能无法访问目录。'; fi
        elif ((EUID==0)) && command -v runuser >/dev/null; then
            if run_limited runuser -u "$owner" -- test -r "$path" &&
               run_limited runuser -u "$owner" -- test -w "$path" &&
               run_limited runuser -u "$owner" -- test -x "$path"; then pass "$label $path 权限" "$owner"
            else gap "$label $path 无法确认 $owner 的读写权限"; fi
        else gap "$label $path 无法以服务账号 $owner 检查权限"; fi
    fi
    if mount=$(run_limited findmnt -n -o OPTIONS -T "$path" 2>/dev/null) && [[ -n $mount ]]; then
        if [[ ,$mount, == *,ro,* ]]; then issue "$label $path" 只读 '可写挂载' '只读挂载无法写入业务文件。'; fi
    else gap "$label $path 挂载状态不可用"; fi
    if ! stats=$(run_limited df -PTk -- "$path" 2>/dev/null | awk 'NR==2 {print $2,$3,$5,$7}'); then
        gap "$path 无法读取磁盘信息"; return
    fi
    read -r fs total free target <<< "$stats"
    if [[ ! $total =~ ^[1-9][0-9]*$ || ! $free =~ ^-?[0-9]+$ ]]; then gap "$path 容量"; return; fi
    used=$(awk -v t="$total" -v a="$free" 'BEGIN {printf "%.2f%%",(1-a/t)*100}')
    info "$label $path 挂载 $target ($fs)，剩余 $free KiB，使用率 $used"
    if ((free<=0)); then issue "$path" "$free KiB" '剩余空间大于零' '无法继续写入。'
    elif ((free*10<total || free<10485760)); then
        advise "$label $path" "$used，剩余 $free KiB" '使用率 ≤ 90% 且剩余 ≥ 10 GiB' '为元数据、日志或数据合并保留空间。'
    else pass "$label 空间" "$used"; fi
    stats=$(run_limited df -Pi -- "$path" 2>/dev/null | awk 'NR==2 {print $2,$4}') || stats=
    read -r inodes available <<< "$stats"
    if [[ ! $inodes =~ ^[1-9][0-9]*$ || ! $available =~ ^[0-9]+$ ]]; then gap "$path inode 不可用"
    elif ((available==0)); then issue "$path inode" 0 '有剩余' '无法创建新文件。'
    elif ((available*10<inodes)); then advise "$path inode" "$available/$inodes" '剩余 ≥ 10%' '文件数接近上限。'
    else pass "$path 剩余 inode" "$available/$inodes"; fi
}

config_value() {
    awk -v key="$2" -v fallback="$3" '
        BEGIN{v=fallback}
        $0 ~ "^[[:space:]]*"key"[[:space:]]*=" {
            sub(/^[^=]*=[[:space:]]*/,""); sub(/[[:space:]]*#.*/,"")
            sub(/[[:space:]]+$/,""); gsub(/^"|"$/,""); v=$0
        }
        END{print v}' "$1"
}

check_paths() {
    local role=$1 pid=$2 owner=$3 home conf dir logs path
    local -a paths=()
    home=$(tr '\0' '\n' 2>/dev/null < "/proc/$pid/environ" | awk '/^STARROCKS_HOME=/{sub(/^[^=]*=/,"");print;exit}')
    if [[ -z $home && $role != FE ]]; then
        home=$(readlink "/proc/$pid/exe" 2>/dev/null)
        home=${home%/lib/starrocks_be}
    fi
    [[ -n $home ]] || home=$(readlink "/proc/$pid/cwd" 2>/dev/null)
    conf="$home/conf/$(echo "$role" | tr A-Z a-z).conf"
    if [[ $home != /* || ! -r $conf ]]; then gap "$role PID=$pid 无法读取实例配置文件 $conf"; return; fi
    info "$role PID=$pid 配置 $conf"
    logs=$(config_value "$conf" sys_log_dir "$home/log") || { gap "$role 日志配置不可读"; return; }
    logs=${logs//'${STARROCKS_HOME}'/"$home"}
    check_directory "$role 日志" "$logs" "$owner"
    case $role in
        FE) dir=$(config_value "$conf" meta_dir "$home/meta") || dir='' ;;
        BE) dir=$(config_value "$conf" storage_root_path "$home/storage") || dir='' ;;
        CN) return 0 ;;
    esac
    dir=${dir//'${STARROCKS_HOME}'/"$home"}
    if [[ -z $dir ]]; then gap "$role PID=$pid 目录配置为空"; return; fi
    IFS=';' read -r -a paths <<< "$dir"
    for path in "${paths[@]}"; do
        path=$(printf '%s' "${path%%,*}" | sed 's/^[[:space:]]*//;s/[[:space:]]*$//')
        check_directory "$role 存储" "$path" "$owner"
    done
}

check_processes() {
    local expected=$1 processes role owner pid count seen=' ' users=" $(id -un) "
    if ! processes=$(detect_processes); then gap 'ps 无法枚举服务进程'; return; fi
    if [[ -z $processes ]]; then
        if [[ -n $expected ]]; then gap "未发现预期进程 $expected，请核对服务状态和权限"
        else gap '未发现 FE/BE/CN 进程，无法检查实际进程限制'; fi
        return
    fi
    while read -r pid role; do
        seen+="$role "
        owner=$(stat -c %U "/proc/$pid" 2>/dev/null)
        if [[ -z $owner || $owner == UNKNOWN ]]; then gap "$role PID=$pid 运行用户不可读"; continue; fi
        info "$role PID=$pid 运行用户 $owner"
        if [[ $users != *" $owner "* ]]; then check_limit_files "$owner"; users+="$owner "; fi
        check_limits "$role PID=$pid" "$pid"
        if count=$(wc -l 2>/dev/null < "/proc/$pid/maps") && [[ $count =~ ^[1-9][0-9]*$ ]]; then
            info "$role PID=$pid VMA 数量 $count"
        else gap "$role PID=$pid 映射区域不可读"; fi
        if [[ $role == FE ]]; then check_fe_java "$pid"; fi
        check_paths "$role" "$pid" "$owner"
    done <<< "$processes"
    for role in $expected; do
        [[ $seen == *" $role "* ]] || gap "未发现预期 $role 进程，请核对服务状态和权限"
    done
}

check_events() {
    local events disks
    if disks=$(run_limited lsblk -dn -o TYPE,ROTA 2>/dev/null |
        awk '$1=="disk"{n++; if ($2==1) r++; else if($2==0) s++} END{if(n) print "块设备",n,"旋转",r+0,"非旋转",s+0}'); then
        info "${disks:-无可识别的块设备}（虚拟机属性仅供参考）"
    else gap 'lsblk 不可用'; fi
    if ! events=$(run_limited dmesg 2>/dev/null | awk '
        {msg=tolower($0)}
        msg~/out of memory|oom-kill|killed process [0-9]+/ {oom++}
        msg~/dram ecc error detected|uncorrected ecc/ {ecc++}
        msg~/i\/o error.*dev[ ,]|buffer i\/o error on/ {disk++}
        END {if(NR) print oom+0,ecc+0,disk+0}
    ') || [[ -z $events ]]; then gap '内核日志不可读或为空，无法确认 OOM、ECC、磁盘错误'; return; fi
    local oom ecc disk
    read -r oom ecc disk <<< "$events"
    if ((oom)); then advise OOM "$oom 条匹配日志" '核对发生时间和进程' '内存不足可能终止进程。'
    else pass '当前内核日志无 OOM 匹配'; fi
    if ((ecc)); then advise ECC "$ecc 条匹配日志" '检查宿主机硬件' '日志中存在内存错误。'
    else info '当前内核日志未匹配 ECC 事件'; fi
    if ((disk)); then issue 磁盘I/O "$disk 条匹配日志" '无块设备错误' '存储链路或设备可能异常。'
    else pass '当前内核日志无磁盘 I/O 错误匹配'; fi
}

# 仅针对下限参数。高于参考值的运行值、已有更高持久化值均不向下覆盖。
update_floors() {
    local directory=$1 target=$1/99-starrocks-env-check.conf key floor old lines entry origin
    local primary=${2:-/etc/sysctl.conf}
    local backup staged observed pair
    local -a sources=() plan=()
    [[ $map_target =~ ^[1-9][0-9]*$ && -d $directory && ! -L $target ]] || return 1
    for origin in "$primary" "$directory"/*.conf; do
        [[ -f $origin ]] && sources+=("$origin")
    done
    for pair in net.core.somaxconn=1024 kernel.pid_max=200000 kernel.threads-max=120000 \
                fs.nr_open=655350 vm.max_map_count="$map_target"; do
        key=${pair%=*}; floor=${pair#*=}
        old=$(sysctl -n "$key") || return 1
        [[ $old =~ ^[0-9]+$ ]] || return 1
        ((old<floor)) || continue
        if ((${#sources[@]})); then
            lines=$(persisted "$key" "${sources[@]}") || return 1
            while read -r entry origin; do
                [[ -n $entry ]] || continue
                if [[ ! $entry =~ ^[0-9]+$ ]] || ((10#$entry>floor)); then
                    gap "$key 在 $origin 有更高或无法解析的配置，停止更新"
                    return 1
                fi
            done <<< "$lines"
        fi
        plan+=("$key=$floor")
    done
    if (( ! ${#plan[@]} )); then info '无需调高内核参数'; return 0; fi
    backup=$(mktemp -d "$directory/.starrocks-backup.XXXXXXXX") || return 1
    info "远端备份 $backup"
    if [[ -e $target ]]; then
        [[ -f $target ]] && cp -p -- "$target" "$backup/previous.conf" || return 1
    else
        touch "$backup/previously-absent" || return 1
    fi
    staged="$backup/new.conf"
    if [[ -f $target ]]; then
        awk -v keys=" ${plan[*]} " '
            {k=$0;sub(/=.*/,"",k);gsub(/[[:space:]]/,"",k)}
            !k || !index(keys," " k "=") {print}' "$target" > "$staged" || return 1
    fi
    for pair in "${plan[@]}"; do
        key=${pair%=*}
        old=$(sysctl -n "$key") || return 1
        [[ $old =~ ^[0-9]+$ ]] && ((old<${pair#*=})) || return 1
        printf '%s=%s\n' "$key" "$old" >> "$backup/runtime.conf" || return 1
        printf '\n%s\n' "$pair" >> "$staged" || return 1
    done
    chmod 644 "$staged" && mv -f -- "$staged" "$target" || return 1
    for pair in "${plan[@]}"; do
        key=${pair%=*}
        sysctl -q -w "$pair" && observed=$(sysctl -n "$key") &&
            [[ $observed == "${pair#*=}" ]] && grep -Fxq "$pair" "$target" || {
                gap "$key 写入或复核失败，可能已部分修改，请检查备份 $backup"; return 1
            }
        pass "已调高并复核 $pair"
    done
}

inspect_node() {
    local mode=$1 source_offset=$2 expected=$3 min_jdk=$4 memory_gib map_target
    printf '__SR_READY__\n'
    if [[ $(uname -s) != Linux ]] || ! command -v awk >/dev/null; then
        gap '需要 Linux、Bash 和 awk'; return 2
    fi
    memory_gib=$(awk '/^MemTotal:/ && $2>0{print int($2/1048576)}' /proc/meminfo 2>/dev/null)
    map_target=$(map_floor "$memory_gib")
    if [[ $mode == update ]]; then
        if (( EUID != 0 )); then gap '更新需要目标节点 root 权限'; return 2; fi
        update_floors /etc/sysctl.d || { gap '更新未完成，请核对远端备份和参数'; return 2; }
    fi
    info "主机 $(uname -n)，用户 $(id -un)，时间 $(date '+%F %T %z')"
    check_environment
    check_host
    info "SSH JAVA_HOME=${JAVA_HOME:-未设置}"
    check_limits 'SSH 会话' "$$"
    check_limit_files "$(id -un)"
    check_directory 根目录 / "$(id -un)"
    check_processes "$expected"
    check_events
    printf '__SR_DONE__\n'
}
# END NODE

valid_host() {
    [[ $1 =~ ^[a-zA-Z0-9][a-zA-Z0-9._-]*$ ]] || return 1
    if [[ $1 =~ ^[0-9.]+$ ]]; then
        awk -F. 'NF!=4{exit 1}{for(i=1;i<=4;i++)if($i!~/^[0-9]+$/ || $i>255) exit 1}' <<< "$1"
    fi
}

valid_port() { [[ $1 =~ ^[1-9][0-9]{0,4}$ ]] && (( $1 <= 65535 )); }

add_node() {
    local host=$1 role=$2 i
    valid_host "$host" || { printf '无效节点地址 %s\n' "$host" >&2; return 1; }
    for ((i=0;i<${#nodes[@]};i++)); do
        if [[ ${nodes[i]} == "$host" ]]; then
            if [[ -n $role && " ${roles[i]} " != *" $role "* ]]; then roles[i]+=" $role"; fi
            return 0
        fi
    done
    nodes+=("$host")
    roles+=("$role")
}

parse_list() {
    local list=${1//,/ } host
    local -a hosts=()
    [[ $list != *[[:cntrl:]]* ]] || return 1
    read -r -a hosts <<< "${list//;/ }"
    ((${#hosts[@]})) || return 1
    for host in "${hosts[@]}"; do add_node "$host" '' || return 1; done
}

sql() {
    MYSQL_PWD="$db_password" run_limited mysql --connect-timeout=5 -B -h "$fe" -P "$port" \
        -u "$db_user" -e "$1" </dev/null
}

parse_addresses() {
    # 空结果集可能没有表头。非空时按字段名提取，避免 Name 列被当作 IP。
    awk -F '\t' '
        NR==1 && !NF {next}
        NR==1 {
            for(i=1;i<=NF;i++) {
                if(tolower($i)=="host") host=i
                if(tolower($i)=="ip") ip=i
            }
            col=ip?ip:host
            if(!col) exit 1
            next
        }
        {if(!col || !$col || $col=="NULL")exit 1;print $col}'
}

discover() {
    local kind statement data addresses host
    for kind in FE BE CN; do
        case $kind in
            FE) statement='SHOW FRONTENDS' ;;
            BE) statement='SHOW BACKENDS' ;;
            CN) statement='SHOW COMPUTE NODES' ;;
        esac
        if ! data=$(sql "$statement") || ! addresses=$(parse_addresses <<< "$data"); then
            report 集群 "[未采集] $statement 失败，请检查账号、权限、版本和列名"
            continue
        fi
        if [[ -z $addresses ]]; then
            if [[ $kind == FE ]]; then report 集群 '[未采集] FE 列表为空'; fi
            continue
        fi
        while read -r host; do
            add_node "$host" "$kind" || report 集群 "[未采集] $kind 地址无效"
        done <<< "$addresses"
    done
}

cluster_variables() {
    local data key val
    if data=$(sql 'SELECT current_version()') && [[ $data == *$'\n'* ]]; then
        report 集群 "[仅记录] StarRocks 版本 ${data#*$'\n'}"
    else report 集群 '[未采集] 未取得 StarRocks 版本'; fi
    if data=$(sql "SHOW VARIABLES WHERE Variable_name IN ('enable_pipeline_engine','pipeline_dop','parallel_fragment_exec_instance_num','enable_profile','is_report_success')") &&
            [[ $data == *$'\n'* ]]; then
        while IFS=$'\t' read -r key val; do
            case $key in
                enable_pipeline_engine|pipeline_dop|parallel_fragment_exec_instance_num|enable_profile|is_report_success)
                    report 集群 "[仅记录] $key=$val" ;;
            esac
        done <<< "$data"
    else report 集群 '[未采集] 查询集群变量失败或无匹配项'; fi
}


# 初始化与巡检完全分离。目标机密钥需预先核实，密码经 stdin 传给 chpasswd。
init_ssh() {
    local node=$1
    shift
    SSHPASS="$db_password" sshpass -e ssh -o StrictHostKeyChecking=yes -o ConnectTimeout=8 \
        -o ForwardAgent=no "$db_user@$node" "$@"
}

init_deploy_env() {
    local host pub
    if [[ ! $new_user =~ ^[a-z_][a-z0-9_-]*$ || $new_user == root ||
          ! $db_user =~ ^[a-z_][a-z0-9_-]*$ || -z $new_password || $new_password == *[[:cntrl:]]* ||
          -z $db_password ]] || ! valid_host "$origin" || ! parse_list "$init_nodes" ||
          [[ " ${nodes[*]} " != *" $origin "* ]] || ! command -v sshpass >/dev/null; then
        echo '初始化需要 sshpass、合法的非 root 新账号、登录凭据及包含发起机的节点列表' >&2
        return 2
    fi
    for host in "${nodes[@]}"; do
        printf '初始化用户 %s@%s\n' "$new_user" "$host"
        printf '%s:%s\n' "$new_user" "$new_password" | init_ssh "$host" \
            "if id '$new_user' >/dev/null 2>&1; then test \"\$(id -u '$new_user')\" -ne 0; else useradd -m -s /bin/bash '$new_user' && chpasswd; fi" || return 2
    done
    pub=$(init_ssh "$origin" "runuser -u $new_user -- bash -c 'set -e; umask 077; cd ~; mkdir -p .ssh; if ! test -e .ssh/id_rsa; then ssh-keygen -q -t rsa -N \"\" -f .ssh/id_rsa; fi; cat .ssh/id_rsa.pub'" </dev/null) || return 2
    [[ $pub == 'ssh-rsa '* && $pub != *[[:cntrl:]]* ]] || return 2
    for host in "${nodes[@]}"; do
        printf '%s\n' "$pub" | init_ssh "$host" "runuser -u $new_user -- bash -c 'set -e; umask 077; cd ~; mkdir -p .ssh; chmod 700 .ssh; touch .ssh/authorized_keys; chmod 600 .ssh/authorized_keys; read -r key; grep -Fqx -- \"\$key\" .ssh/authorized_keys || echo \"\$key\" >> .ssh/authorized_keys'" || return 2
        init_ssh "$origin" "runuser -u $new_user -- ssh -o BatchMode=yes -o ConnectTimeout=5 -o StrictHostKeyChecking=accept-new $new_user@$host true" </dev/null || return 2
        report "$host" "[通过] SSH 免密 $origin → $host"
    done
}

# 仅在发起端输出时加颜色，SSH 协议、统计和汇总数组始终使用原始文本。
print_result() {
    local kind=$1 line=$2 style=''
    if [[ ${use_color:-0} == 1 ]]; then
        case $kind in
            标题) style='1;36' ;;
            通过) style=32 ;;
            不符合要求) style=31 ;;
            建议优化)
                if [[ $line == *持久化* ]]; then style=34; else style=33; fi ;;
            未采集) style=35 ;;
            连接或执行失败) style='1;31' ;;
            仅记录) style=39 ;;
            跳过) style=90 ;;
        esac
    fi
    if [[ -n $style ]]; then
        printf '\033[%sm%s\033[0m\n' "$style" "$line"
    else
        printf '%s\n' "$line"
    fi
}

report() {
    local line=$2 entry="$1 | ${2#* }" kind=''
    case $line in
        '[通过] '*) kind=通过; ((passed+=1)) ;;
        '[建议优化] '*) kind=建议优化; suggestions+=("$entry") ;;
        '[不符合] '*) kind=不符合要求; failures+=("$entry") ;;
        '[未采集] '*) kind=未采集; gaps+=("$entry") ;;
        '[失败] '*) kind=连接或执行失败; errors+=("$entry") ;;
        '[仅记录] '*) kind=仅记录 ;;
        '[跳过] '*) kind=跳过 ;;
    esac
    print_result "$kind" "$line"
}

inspect_target() {
    local host=$1 expected=$2 line rc=2 ready=0 done_flag=0
    printf '\n'
    print_result 标题 "===== $ssh_user@$host  角色 ${expected:-按进程识别} ====="
    while IFS= read -r line; do
        case $line in
            __SR_READY__) ready=1; report "$host" '[通过] SSH 免密连接' ;;
            __SR_DONE__) done_flag=1 ;;
            __SR_RC__*) rc=${line#__SR_RC__} ;;
            '') ;;
            *) report "$host" "$line" ;;
        esac
    done < <(
        {
            printf '%s\n' "$worker"
            printf 'inspect_node %q %q %q %q\n' "$mode" "$source_offset" "$expected" "$min_jdk"
        } | ssh "${ssh_opts[@]}" "$ssh_user@$host" 'bash -s' 2>&1
        printf '\n__SR_RC__%s\n' "$?"
    )
    if (( !ready )); then
        report "$host" '[失败] SSH 免密或远端启动失败，请核对主机指纹、账号、公钥、网络和 Bash'
    elif [[ $rc != 0 || $done_flag != 1 ]]; then
        report "$host" "[失败] 节点操作未完成，退出码 $rc"
    else
        ((completed+=1))
    fi
}

summary_group() {
    local title=$1 entry
    shift
    printf '\n'
    if (($#)); then
        print_result "$title" "$title（$# 项）"
        for entry in "$@"; do print_result "$title" "  $entry"; done
    else
        print_result 跳过 "$title（0 项）"
    fi
}

summary() {
    printf '\n'
    print_result 标题 '===== 巡检汇总 ====='
    printf '完成节点 %d/%d  通过 %d 项\n' "$completed" "${#nodes[@]}" "$passed"
    summary_group 不符合要求 "${failures[@]}"
    summary_group 建议优化 "${suggestions[@]}"
    summary_group 未采集 "${gaps[@]}"
    summary_group 连接或执行失败 "${errors[@]}"
    if ((${#errors[@]} || ${#gaps[@]})); then return 2; fi
    if ((${#failures[@]})); then return 1; fi
    return 0
}

main() {
    local fe=127.0.0.1 port=9030 db_user=root db_password='' list='' manual=0 mode=check
    local init=0 init_nodes='' new_user=starrocks new_password='' origin='' ask=0
    local ssh_user ssh_port='' identity='' min_jdk='' worker source_offset option value i
    local completed=0 passed=0
    local color_mode=auto use_color=0
    local -a nodes=() roles=() errors=() gaps=() failures=() suggestions=()
    local -a ssh_opts=(-T -o BatchMode=yes -o StrictHostKeyChecking=yes -o ForwardAgent=no
        -o ClearAllForwardings=yes -o ConnectTimeout=8 -o ServerAliveInterval=10 -o ServerAliveCountMax=2)
    ssh_user=$(id -un)
    while (($#)); do
        case $1 in
            --help) usage; return 0 ;;
            --no-color) color_mode=never; shift; continue ;;
            --color=*) color_mode=${1#*=}; shift; continue ;;
            --ask-password) ask=1; shift; continue ;;
            --init-deploy) init=1; shift; continue ;;
            -[hPupol]?*) option=${1:0:2}; value=${1:2}; shift ;;
            *) if (($#<2)); then echo "参数缺少值或无效 $1" >&2; return 2; fi
               option=$1; value=$2; shift 2 ;;
        esac
        case $option in
            -h) fe=$value ;;
            -P) port=$value ;;
            -u) db_user=$value ;;
            -p) db_password=$value ;;
            -o) mode=$value ;;
            -l) manual=1; list=$value ;;
            --ssh-user) ssh_user=$value ;;
            --ssh-port) ssh_port=$value ;;
            --identity) identity=$value ;;
            --min-jdk) min_jdk=$value ;;
            --color) color_mode=$value ;;
            --nodes) init_nodes=$value ;;
            --new-user) new_user=$value ;;
            --new-user-password) new_password=$value ;;
            --manager-node) origin=$value ;;
            *) echo "无效参数 $option，请查看 --help" >&2; return 2 ;;
        esac
    done
    case $color_mode in
        auto) if [[ -t 1 && -z ${NO_COLOR:-} && ${TERM:-} != dumb ]]; then use_color=1; fi ;;
        always) use_color=1 ;;
        never) use_color=0 ;;
        *) echo '--color 仅支持 auto、always、never' >&2; return 2 ;;
    esac
    if [[ $mode != check && $mode != update ]] || ! valid_host "$fe" || ! valid_port "$port" ||
       [[ ! $ssh_user =~ ^[[:alnum:]_][[:alnum:]_.-]*$ ||
          ( -n $min_jdk && ! $min_jdk =~ ^[1-9][0-9]{0,2}$ ) ]]; then
        echo '请核对地址、端口、用户、JDK 和操作参数' >&2; return 2
    fi
    if [[ -n $ssh_port ]]; then valid_port "$ssh_port" || return 2; ssh_opts+=(-p "$ssh_port"); fi
    if [[ -n $identity ]]; then [[ -r $identity ]] || return 2; ssh_opts+=(-i "$identity" -o IdentitiesOnly=yes); fi
    if ((ask)); then
        read -rs -p '密码: ' db_password || return 2
        printf '\n'
    fi
    if ((init)); then
        [[ $mode == check && $manual == 0 ]] || return 2
        init_deploy_env
        return $?
    fi
    if [[ -n $init_nodes$origin$new_password ]]; then echo '缺少 --init-deploy' >&2; return 2; fi
    if ((manual)); then
        parse_list "$list" || { echo '无效节点列表' >&2; return 2; }
    else
        command -v mysql >/dev/null || { echo '缺少 mysql 客户端，可用 -l 指定节点' >&2; return 2; }
        discover
        if (( ! ${#nodes[@]} )); then
            report 集群 '[未采集] 未获取到节点，请核对 FE 登录信息或用 -l 指定节点'
            summary; return 2
        fi
        if [[ $mode == update && ${#gaps[@]} != 0 ]]; then
            report 集群 '[失败] 节点列表不完整，未执行更新'
            summary; return 2
        fi
        cluster_variables
    fi
    source_offset=$(date +%z)
    worker=$(sed -n '/^# BEGIN NODE$/,/^# END NODE$/p' "${BASH_SOURCE[0]}") || return 2
    [[ $worker == *'# END NODE' ]] || { echo '请从脚本文件执行' >&2; return 2; }
    for ((i=0;i<${#nodes[@]};i++)); do inspect_target "${nodes[i]}" "${roles[i]}"; done
    summary
}

if [[ ${BASH_SOURCE[0]} == "$0" ]]; then main "$@"; fi
