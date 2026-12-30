#!/usr/bin/env bash
# Offline tests. No SSH, database, /etc or kernel changes.
set -eo pipefail
base=$(cd "$(dirname "$0")/.." && pwd)
source "$base/env_check.sh"
work=$(mktemp -d)
trap 'rm -rf -- "$work"' EXIT
trap 'echo "env_check failed at line $LINENO" >&2' ERR

[[ $(map_floor 59) == 262144 ]]
[[ $(map_floor 60) == 524288 ]]
[[ $(map_floor 120) == 1048576 ]]
[[ $(map_floor 240) == 2097152 ]]
[[ $(map_floor 500) == 4194304 ]]
[[ $(map_floor 1000) == 8388608 ]]
[[ $(check_limit_pair 'CN PID=1' nofile 59999 unlimited) == '[不符合]'* ]]
[[ $(check_limit_pair 'BE PID=2' nofile 60000 655350) == '[建议优化]'* ]]
[[ $(check_limit_pair 'FE PID=3' nofile unlimited unlimited) == '[通过]'* ]]
[[ $(check_limit_pair 'FE PID=4' nproc 65535 65535) == '[通过]'* ]]
[[ $(check_limit_pair 'FE PID=5' stack unlimited unlimited) == '[建议优化]'* ]]
[[ $(check_limit_pair 'FE PID=6' memlock 1024 8192) == '[建议优化]'* ]]
[[ $(check_limit_pair 'FE PID=7' as 0 '') == '[未采集]'* ]]
[[ $(check_swap 0 0) == '[通过]'* ]]
[[ $(check_swap 0 1) == '[未采集]'* ]]
[[ $(check_sysctl() { :; }; check_swap 4096 1) == '[不符合]'* ]]
printf 'flags : sse\n' > "$work/cpu"
[[ $(record_cpu_features x86_64 "$work/cpu") == '[仅记录]'*'0/1'* ]]
[[ $(parse_addresses <<< $'Id\tName\tIP\n1\talias\t192.0.2.1') == 192.0.2.1 ]]
[[ $(parse_addresses <<< $'Host\tPort\ncn.example\t9050') == cn.example ]]
if parse_addresses <<< $'Id\tName\n1\talias'; then exit 1; fi

(
    run_limited() {
        printf '%s\n' '1 java java com.starrocks.StarRocksFE' \
          '2 starrocks_be /lib/starrocks_be' '3 starrocks_be /lib/starrocks_be --cn' \
          '4 starrocks_be /lib/starrocks_be meta_tool' '5 starrocks_be /lib/starrocks_be'
    }
    [[ $(detect_processes) == $'1 FE\n2 BE\n3 CN\n5 BE' ]]
    run_limited() { return 1; }
    [[ $(check_events) == *'[未采集]'* ]]
    run_limited() {
        case "$1 $2" in
            'findmnt -n') echo ro ;;
            'df -PTk') printf 'header\ndev xfs 20000000 11000000 9000000 55%% /\n' ;;
            'df -Pi') printf 'header\ndev 200 200 0 100%% /\n' ;;
        esac
    }
    out=$(check_directory 根目录 "$work" test)
    [[ $out == *只读* && $out == *'10 GiB'* && $out == *'inode'*'无法创建'* ]]
)

# Mock sysctl with files. Exercise write, backup, readback, idempotence and failure.
(
    mkdir "$work/conf"
    target="$work/conf/99-starrocks-env-check.conf"
    echo 'kernel.pid_max=10000' > "$target"
    echo 'kernel.threads-max=140000' >> "$target"
    cp "$target" "$work/before"
    map_target=262144
    echo 10000 > "$work/kernel.pid_max"
    sysctl() {
        if [[ $1 == -n ]]; then
            if [[ -f $work/$2 ]]; then cat "$work/$2"; else echo 9999999; fi
        else
            [[ $1 == -q && $2 == -w && $3 == kernel.pid_max=200000 ]] || return 1
            [[ -z $fail_write ]] || return 1
            echo 200000 > "$work/kernel.pid_max"
        fi
    }
    update_floors "$work/conf" "$work/sysctl.conf" > "$work/log"
    cmp "$work/before" "$work"/conf/.starrocks-backup.*/previous.conf
    grep -q '^kernel.pid_max=10000$' "$work"/conf/.starrocks-backup.*/runtime.conf
    grep -q '^kernel.threads-max=140000$' "$target"
    [[ $(update_floors "$work/conf" "$work/sysctl.conf") == *无需调高* ]]
    echo 10000 > "$work/kernel.pid_max"
    echo 'kernel.pid_max = 900000' > "$work/sysctl.conf"
    if update_floors "$work/conf" "$work/sysctl.conf" > "$work/log"; then exit 1; fi
    grep -q '停止更新' "$work/log"
    : > "$work/sysctl.conf"
    fail_write=yes
    if update_floors "$work/conf" "$work/sysctl.conf" > "$work/log"; then exit 1; fi
    grep -q '写入或复核失败' "$work/log"
)

# Run both entry paths without a network. The shared FE/BE host is visited once.
mysql() { return 1; }
sql() {
    case $1 in
        'SHOW FRONTENDS') printf 'Id\tName\tIP\n1\talias\tdb01\n' ;;
        'SHOW BACKENDS') printf 'BackendId\tIP\n2\tdb01\n' ;;
        'SHOW COMPUTE NODES') printf 'ComputeNodeId\tHost\n3\tcn01\n' ;;
        'SELECT '*) printf 'version\n3.5\n' ;;
        *) printf 'Variable_name\tValue\npipeline_dop\t0\n' ;;
    esac
}
ssh() {
    local payload
    payload=$(cat)
    [[ $payload == *'inspect_node()'* ]] || return 2
    if [[ $* == *'@down '* ]]; then return 255; fi
    echo '__SR_READY__'
    if [[ $* == *'@bad '* ]]; then issue demo 0 1 low; fi
    if [[ $* == *'@colors '* ]]; then
        info 'CPU'
        advise THP always madvise test
        advise 'nofile 持久化' 1024 655350 test
        gap dmesg
    fi
    if [[ $* != *'@cut '* ]]; then echo '__SR_DONE__'; fi
}
check_status() {
    local expected=$1 status=0
    shift
    main "$@" > "$work/out" 2>&1 || status=$?
    if [[ $expected != "$status" ]]; then cat "$work/out"; return 1; fi
}
check_status 0 -hfe01 -P9030 -uroot
grep -q '角色 FE BE' "$work/out"
grep -q '角色 CN' "$work/out"
grep -q '完成节点 2/2' "$work/out"
check_status 0 -l 'db01,db01;db02'
grep -q '完成节点 2/2' "$work/out"
check_status 1 -l bad
check_status 2 -l 'down,cut,bad'
grep -q '连接或执行失败（2 项）' "$work/out"
# 管道默认输出纯文本。着色不改变原始字段、统计或退出码。
check_status 2 -l 'colors,bad,down'
if grep -q $'\033' "$work/out"; then exit 1; fi
cp "$work/out" "$work/plain"
check_status 2 --color always -l 'colors,bad,down'
for pair in '1;36:===== 巡检汇总' '32:[通过]' '39:[仅记录]' '31:[不符合]' \
            '33:[建议优化] THP' '34:[建议优化] nofile 持久化' '35:[未采集]' \
            '1;31:[失败]' '31:不符合要求（1 项）' '34:  colors | nofile 持久化' \
            '33:建议优化（2 项）' '35:未采集（1 项）' '1;31:连接或执行失败（1 项）'; do
    grep -Fq $'\033['"${pair%%:*}m${pair#*:}" "$work/out"
done
sed $'s/\033\\[[0-9;]*m//g' "$work/out" | cmp - "$work/plain"
check_status 2 --color=always --no-color -l 'colors,bad,down'
cmp "$work/plain" "$work/out"
check_status 2 --color unknown -l db01
grep -q 'auto、always、never' "$work/out"
check_status 2 -l 'ok,invalid!'
check_status 2 -o typo
check_status 2 --init-deploy --nodes db01
init_deploy_env() { [[ $db_user == ops && $origin == db01 && $init_nodes == db01 ]]; }
check_status 0 --init-deploy -u ops --nodes db01 --manager-node db01
echo 'env_check offline tests passed'
