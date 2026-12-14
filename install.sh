#!/bin/bash
# install.sh — portal-detector 的安装 / 卸载 / 手动跑一次
#
# 用法：
#   bash install.sh install     渲染 plist 模板并加载 launchd 用户代理
#   bash install.sh uninstall   停止并移除 launchd 用户代理
#   bash install.sh once        手动跑一次探测器并看最近 5 行日志
#
# 不涉及 sudo，全部在用户域（gui/<uid>）内完成。

set -u

LABEL="com.portal-detector"
SCRIPT_DIR=$(cd "$(dirname "$0")" && pwd)
DETECTOR="${SCRIPT_DIR}/portal-detector.sh"
PLIST_TEMPLATE="${SCRIPT_DIR}/${LABEL}.plist.template"

# launchd 用户代理的环境里可能没有 HOME，用 ~ 展开兜底（HOME 在时优先用 HOME）
USER_HOME="${HOME:-$(cd ~ 2>/dev/null && pwd)}"
PLIST_DST="${USER_HOME}/Library/LaunchAgents/${LABEL}.plist"
STATE_DIR="${USER_HOME}/.local/state/portal-detector"
LOG_FILE="${STATE_DIR}/detector.log"

DOMAIN="gui/$(id -u)"

usage() {
  echo "用法: $0 {install|uninstall|once}"
}

do_install() {
  if [ ! -f "$PLIST_TEMPLATE" ]; then
    echo "找不到 plist 模板: ${PLIST_TEMPLATE}"
    exit 1
  fi

  mkdir -p "$STATE_DIR" || { echo "创建状态目录失败: $STATE_DIR"; exit 1; }
  mkdir -p "${USER_HOME}/Library/LaunchAgents" || { echo "创建 LaunchAgents 目录失败"; exit 1; }

  # 渲染占位符：@SCRIPT@=探测器脚本绝对路径（按安装位置，克隆到哪都能装），
  # @HOME@=真实家目录（状态/日志路径）。先写临时文件并校验，再落正式位置。
  local tmp_plist="${PLIST_DST}.tmp.$$"
  sed -e "s|@SCRIPT@|${DETECTOR}|g" -e "s|@HOME@|${USER_HOME}|g" "$PLIST_TEMPLATE" > "$tmp_plist" \
    || { echo "渲染 plist 失败: ${PLIST_TEMPLATE}"; rm -f "$tmp_plist"; exit 1; }
  if ! plutil -lint "$tmp_plist" >/dev/null 2>&1; then
    echo "渲染后的 plist 校验失败: ${tmp_plist}"
    rm -f "$tmp_plist"
    exit 1
  fi
  mv "$tmp_plist" "$PLIST_DST" || { echo "写入 plist 失败: ${PLIST_DST}"; rm -f "$tmp_plist"; exit 1; }

  launchctl bootout "${DOMAIN}/${LABEL}" 2>/dev/null
  sleep 2

  if ! launchctl bootstrap "$DOMAIN" "$PLIST_DST"; then
    echo "launchctl bootstrap 失败: ${DOMAIN} ${PLIST_DST}"
    exit 1
  fi

  launchctl print "${DOMAIN}/${LABEL}" 2>&1 | head -5
}

do_uninstall() {
  launchctl bootout "${DOMAIN}/${LABEL}" 2>/dev/null
  rm -f "$PLIST_DST"
  echo "已卸载 ${LABEL}（launchd 代理已 bootout，plist 已删除）。"
}

do_once() {
  bash "$DETECTOR"
  echo "--- 最近 5 行日志 ---"
  if [ -f "$LOG_FILE" ]; then
    tail -n 5 "$LOG_FILE"
  else
    echo "(日志尚无内容)"
  fi
}

case "${1:-}" in
  install)   do_install ;;
  uninstall) do_uninstall ;;
  once)      do_once ;;
  *)         usage; exit 1 ;;
esac
