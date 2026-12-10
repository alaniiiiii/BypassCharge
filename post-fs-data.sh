MODDIR=${0%/*}
# 兼容 KernelSU / APatch：无 magisk 命令或版本号非数字时跳过检测
MAGISK_VER=$(magisk -V 2>/dev/null)
case "$MAGISK_VER" in
  ''|*[!0-9]*) : ;;
  *) [ "$MAGISK_VER" -lt 20400 ] && touch "$MODDIR/disable" ;;
esac
