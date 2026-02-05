#!/usr/bin/env bash
set -euo pipefail

# MySQL 8.0 user SQL generator
# - Only prints SQL; does not execute.
# - Uses role templates to build GRANT statements.
# - Uses openssl to generate random passwords.
# - Pipeline-style staged processing for configuration.

declare -A CONFIG=(
  [client_host]="" # MySQL host matcher (set via param or prompt)
  [user]=""
  [role]=""
  [dbs]=""
  [tables]=""
  [procs]=""
  [password_len]="16"
  [grant_option]="0"
  [flush]="1"
  [output]="-"
)

GRANTS=()
EXTRA_GRANTS=()
PASSWORD=""
declare -a __out=()

ROLES_ORDER=(dev_engineer test_engineer app_service ops_monitor readonly_analyst backup_service dba_admin)
declare -A ROLE_DESC=(
  [dev_engineer]="开发库完整DDL/DML"
  [test_engineer]="测试库全库权限"
  [app_service]="业务表CRUD+指定存储过程"
  [ops_monitor]="生产库只读+监控SP"
  [readonly_analyst]="脱敏视图/表只读"
  [backup_service]="备份最小权限"
  [dba_admin]="全库权限(仅DBA)"
)

prompt_var() {
  local key="$1" question="$2" default="$3" required="${4:-0}"
  local val
  [[ -n "${CONFIG[$key]}" ]] && return
  while true; do
    read -r -p "$question [${default:-可空}]: " val
    val="${val:-$default}"
    if [[ -z "$val" && "$required" == "1" ]]; then
      echo "此项必填，请重新输入。"
      continue
    fi
    CONFIG[$key]="$val"
    break
  done
}

prompt_yes_no() {
  local key="$1" question="$2" default="$3"
  local val
  [[ -n "${CONFIG[$key]}" ]] && return
  while true; do
    read -r -p "$question [${default}]: " val
    val="${val:-$default}"
    case "$val" in
      y|Y) CONFIG[$key]="1"; break ;;
      n|N) CONFIG[$key]="0"; break ;;
      *) echo "请输入 y 或 n";;
    esac
  done
}

prompt_role() {
  [[ -n "${CONFIG[role]}" ]] && return
  echo "可选角色模板："
  local i=1 r
  for r in "${ROLES_ORDER[@]}"; do
    echo "  $i) $r - ${ROLE_DESC[$r]}"
    ((i++))
  done
  while true; do
    read -r -p "选择角色编号或名称 [1]: " val
    val="${val:-1}"
    if [[ "$val" =~ ^[0-9]+$ ]]; then
      local idx=$((val-1))
      if (( idx >=0 && idx < ${#ROLES_ORDER[@]} )); then
        CONFIG[role]="${ROLES_ORDER[$idx]}"
        break
      fi
    else
      for r in "${ROLES_ORDER[@]}"; do
        if [[ "$val" == "$r" ]]; then
          CONFIG[role]="$r"
          break
        fi
      done
      [[ -n "${CONFIG[role]}" ]] && break
    fi
    echo "请输入有效的编号或名称。"
  done
}

usage() {
  cat <<'EOF'
MySQL 8.0 用户创建 SQL 生成器（仅输出 SQL，不执行）

用法:
  mysql_user_gen.sh --user <name> --role <template> --db <db1,db2,...> [选项]
  # 如未提供必填参数，将进入引导式交互逐步补全。

必填:
  --user NAME            MySQL 用户名
  --role ROLE            角色模板: dev_engineer|test_engineer|app_service|ops_monitor|readonly_analyst|backup_service|dba_admin
  --db DB1,DB2           目标数据库列表（逗号分隔）

常用可选:
  --client-host HOSTPAT  MySQL 用户主机匹配（来源IP/网段/域名），默认 127.0.0.1
  --tables t1,t2         仅对这些表授权（默认整个库）
  --procs p1,p2          对这些存储过程授权 EXECUTE（部分角色用到）
  --password-len N       openssl 密码字节长度（base64 编码后更长），默认 16
  --with-grant-option    在 GRANT 语句尾部附加 WITH GRANT OPTION
  --no-flush             不输出 FLUSH PRIVILEGES;
  --output PATH          输出到文件（默认 stdout）
  --extra-grant "PRIV ON scope" 追加自定义 GRANT（原样插入）
  --help                 显示帮助

示例:
  # 开发库全量DDL/DML
  ./mysql_user_gen.sh --user dev_u --role dev_engineer --db app_dev

  # 生产读写业务账号，限定表
  ./mysql_user_gen.sh --user app_rw --role app_service --db app_prod --tables orders,users

  # 备份账号，含最小权限
  ./mysql_user_gen.sh --user backup_u --role backup_service --db app_prod
EOF
}

die() { echo "[ERR] $*" >&2; exit 1; }
info() { echo "[INFO] $*" >&2; }

# 颜色支持（仅在终端输出时使用）
is_tty() { [[ -t 1 ]] && [[ "${CONFIG[output]}" == "-" ]]; }
color_reset() { is_tty && printf "\033[0m" || printf ""; }
color_bold() { is_tty && printf "\033[1m" || printf ""; }
color_green() { is_tty && printf "\033[32m" || printf ""; }
color_yellow() { is_tty && printf "\033[33m" || printf ""; }
color_blue() { is_tty && printf "\033[34m" || printf ""; }
color_cyan() { is_tty && printf "\033[36m" || printf ""; }
color_magenta() { is_tty && printf "\033[35m" || printf ""; }
color_red() { is_tty && printf "\033[31m" || printf ""; }

split_csv() {
  local raw="$1"
  __out=()
  [[ -z "$raw" ]] && return 0
  IFS=',' read -ra __out <<<"$raw"
}

stage_parse_args() {
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --client-host) CONFIG[client_host]="${2:-}"; shift 2 ;;
      --user) CONFIG[user]="${2:-}"; shift 2 ;;
      --role) CONFIG[role]="${2:-}"; shift 2 ;;
      --db) CONFIG[dbs]="${2:-}"; shift 2 ;;
      --tables) CONFIG[tables]="${2:-}"; shift 2 ;;
      --procs) CONFIG[procs]="${2:-}"; shift 2 ;;
      --password-len) CONFIG[password_len]="${2:-}"; shift 2 ;;
      --with-grant-option) CONFIG[grant_option]="1"; shift ;;
      --no-flush) CONFIG[flush]="0"; shift ;;
      --output) CONFIG[output]="${2:-}"; shift 2 ;;
      --extra-grant) EXTRA_GRANTS+=("${2:-}"); shift 2 ;;
      --help) usage; exit 0 ;;
      *) die "未知参数: $1" ;;
    esac
  done
}

stage_prompt_missing() {
  echo "[引导] 未提供的参数将通过交互补全。按回车使用默认值。"
  prompt_var client_host "用户 host 匹配(来源IP/网段/域名，默认 127.0.0.1)" "127.0.0.1"
  prompt_var user "用户名" "" 1
  prompt_role
  prompt_var dbs "目标数据库(逗号分隔)" "" 1
  prompt_var tables "限定表(逗号分隔，可空)" ""
  prompt_var procs "存储过程名(逗号分隔，可空)" ""

  # 密码长度需为数字
  if [[ -z "${CONFIG[password_len]}" ]]; then
    while true; do
      read -r -p "密码随机字节长度 [16]: " val
      val="${val:-16}"
      if [[ "$val" =~ ^[0-9]+$ ]]; then
        CONFIG[password_len]="$val"
        break
      fi
      echo "请输入数字。"
    done
  fi

  prompt_yes_no grant_option "GRANT OPTION? (y/n)" "n"
  prompt_yes_no flush "输出 FLUSH PRIVILEGES? (y/n)" "y"
  prompt_var output "输出文件路径(默认stdout)" "${CONFIG[output]}"
}

stage_validate() {
  [[ -z "${CONFIG[user]}" ]] && die "缺少 --user"
  [[ -z "${CONFIG[role]}" ]] && die "缺少 --role"
  [[ -z "${CONFIG[dbs]}" ]] && die "缺少 --db"
  [[ "${CONFIG[password_len]}" =~ ^[0-9]+$ ]] || die "--password-len 需为数字"
}

add_grant() {
  local type="$1" privs="$2" db="$3" name="$4"
  GRANTS+=("${type}|${privs}|${db}|${name}")
}

role_apply_dev_engineer() {
  local db
  split_csv "${CONFIG[dbs]}"
  for db in "${__out[@]}"; do
    add_grant "schema" "SELECT,INSERT,UPDATE,DELETE,CREATE,ALTER,INDEX,REFERENCES,CREATE VIEW,SHOW VIEW,TRIGGER,CREATE ROUTINE,ALTER ROUTINE,EVENT,CREATE TEMPORARY TABLES" "$db" ""
  done
}

role_apply_test_engineer() {
  local db
  split_csv "${CONFIG[dbs]}"
  for db in "${__out[@]}"; do
    add_grant "schema" "ALL PRIVILEGES" "$db" ""
  done
}

role_apply_app_service() {
  local db table
  split_csv "${CONFIG[dbs]}"
  local tables_raw="${CONFIG[tables]}"
  for db in "${__out[@]}"; do
    if [[ -n "$tables_raw" ]]; then
      IFS=',' read -ra tbls <<<"$tables_raw"
      for table in "${tbls[@]}"; do
        add_grant "table" "SELECT,INSERT,UPDATE,DELETE" "$db" "$table"
      done
    else
      add_grant "schema" "SELECT,INSERT,UPDATE,DELETE" "$db" ""
    fi
  done

  if [[ -n "${CONFIG[procs]}" ]]; then
    split_csv "${CONFIG[procs]}"
    for proc in "${__out[@]}"; do
      add_grant "procedure" "EXECUTE" "${CONFIG[dbs]%%,*}" "$proc"
    done
  fi
}

role_apply_ops_monitor() {
  local db
  split_csv "${CONFIG[dbs]}"
  for db in "${__out[@]}"; do
    add_grant "schema" "SELECT" "$db" ""
  done
  if [[ -n "${CONFIG[procs]}" ]]; then
    split_csv "${CONFIG[procs]}"
    for proc in "${__out[@]}"; do
      add_grant "procedure" "EXECUTE" "${CONFIG[dbs]%%,*}" "$proc"
    done
  fi
}

role_apply_readonly_analyst() {
  local db table
  split_csv "${CONFIG[dbs]}"
  local tables_raw="${CONFIG[tables]}"
  for db in "${__out[@]}"; do
    if [[ -n "$tables_raw" ]]; then
      IFS=',' read -ra tbls <<<"$tables_raw"
      for table in "${tbls[@]}"; do
        add_grant "table" "SELECT" "$db" "$table"
      done
    else
      add_grant "schema" "SELECT" "$db" ""
    fi
  done
}

role_apply_backup_service() {
  local db
  split_csv "${CONFIG[dbs]}"
  for db in "${__out[@]}"; do
    add_grant "schema" "SELECT,LOCK TABLES" "$db" ""
  done
  add_grant "global" "RELOAD,REPLICATION CLIENT" "" ""
}

role_apply_dba_admin() {
  add_grant "global" "ALL PRIVILEGES" "" ""
}

stage_apply_template() {
  case "${CONFIG[role]}" in
    dev_engineer) role_apply_dev_engineer ;;
    test_engineer) role_apply_test_engineer ;;
    app_service) role_apply_app_service ;;
    ops_monitor) role_apply_ops_monitor ;;
    readonly_analyst) role_apply_readonly_analyst ;;
    backup_service) role_apply_backup_service ;;
    dba_admin) role_apply_dba_admin ;;
    *) die "未知角色模板: ${CONFIG[role]}" ;;
  esac

  # extra grants (raw)
  if [[ ${EXTRA_GRANTS+x} ]]; then
    for eg in "${EXTRA_GRANTS[@]}"; do
      GRANTS+=("raw|${eg}| | ")
    done
  fi
}

stage_generate_password() {
  if ! command -v openssl >/dev/null 2>&1; then
    die "未找到 openssl，请安装后再试"
  fi
  PASSWORD="$(openssl rand -base64 "${CONFIG[password_len]}")"
}

render_grant() {
  local type="$1" privs="$2" db="$3" name="$4"
  local scope=""
  case "$type" in
    schema) scope="\`${db}\`.*" ;;
    table) scope="\`${db}\`.\`${name}\`" ;;
    procedure) scope="PROCEDURE \`${db}\`.\`${name}\`" ;;
    global) scope="*.*" ;;
    raw) echo "$privs"; return ;;
    *) die "未知授权类型: $type" ;;
  esac

  local with_go=""
  [[ "${CONFIG[grant_option]}" == "1" ]] && with_go=" WITH GRANT OPTION"
  printf "GRANT %s ON %s TO '%s'@'%s'%s;" "$privs" "$scope" "${CONFIG[user]}" "${CONFIG[client_host]}" "$with_go"
}

stage_render_sql() {
  local out="${CONFIG[output]}"
  local target="/dev/stdout"
  [[ "$out" != "-" ]] && target="$out"

  {
    echo
    color_cyan
    color_bold
    printf "╔════════════════════════════════════════════════════════════╗\n"
    printf "║                    用户信息                               ║\n"
    printf "╚════════════════════════════════════════════════════════════╝\n"
    color_reset
    echo
    
    printf "%s%-18s%s %s%s%s\n" "$(color_yellow)" "用户名:" "$(color_reset)" "$(color_green)" "${CONFIG[user]}" "$(color_reset)"
    printf "%s%-18s%s %s%s%s\n" "$(color_yellow)" "客户端匹配:" "$(color_reset)" "$(color_green)" "${CONFIG[client_host]}" "$(color_reset)"
    printf "%s%-18s%s %s%s%s\n" "$(color_yellow)" "角色模板:" "$(color_reset)" "$(color_green)" "${CONFIG[role]}" "$(color_reset)"
    printf "%s%-18s%s %s%s%s\n" "$(color_yellow)" "数据库:" "$(color_reset)" "$(color_green)" "${CONFIG[dbs]}" "$(color_reset)"
    
    if [[ -n "${CONFIG[tables]}" ]]; then
      printf "%s%-18s%s %s%s%s\n" "$(color_yellow)" "限定表:" "$(color_reset)" "$(color_green)" "${CONFIG[tables]}" "$(color_reset)"
    else
      printf "%s%-18s%s %s%s%s\n" "$(color_yellow)" "限定表:" "$(color_reset)" "$(color_cyan)" "(无)" "$(color_reset)"
    fi
    
    if [[ -n "${CONFIG[procs]}" ]]; then
      printf "%s%-18s%s %s%s%s\n" "$(color_yellow)" "存储过程:" "$(color_reset)" "$(color_green)" "${CONFIG[procs]}" "$(color_reset)"
    else
      printf "%s%-18s%s %s%s%s\n" "$(color_yellow)" "存储过程:" "$(color_reset)" "$(color_cyan)" "(无)" "$(color_reset)"
    fi
    
    printf "%s%-18s%s %s%s%s%s\n" "$(color_yellow)" "密码:" "$(color_reset)" "$(color_red)" "$(color_bold)" "$PASSWORD" "$(color_reset)"
    
    echo
    echo
    color_cyan
    color_bold
    printf "╔════════════════════════════════════════════════════════════╗\n"
    printf "║                    SQL 语句                                ║\n"
    printf "╚════════════════════════════════════════════════════════════╝\n"
    color_reset
    echo
    
    color_blue
    printf "CREATE USER IF NOT EXISTS '%s'@'%s' IDENTIFIED BY '%s';\n" "${CONFIG[user]}" "${CONFIG[client_host]}" "$PASSWORD"
    color_reset
    
    local g
    for g in "${GRANTS[@]}"; do
      IFS='|' read -r type privs db name <<<"$g"
      color_blue
      render_grant "$type" "$privs" "$db" "$name"
      color_reset
      echo
    done
    
    if [[ "${CONFIG[flush]}" == "1" ]]; then
      color_blue
      echo "FLUSH PRIVILEGES;"
      color_reset
    fi
    
    echo
  } >"$target"
}

run_pipeline() {
  stage_parse_args "$@"
  stage_prompt_missing
  stage_validate
  stage_apply_template
  stage_generate_password
  stage_render_sql
}

run_pipeline "$@"
