#!/usr/bin/env bash
# disk-usage.sh — аудит дисковой системы (Debian 12 / Ubuntu 20+).
# Только чтение: ничего не устанавливает, не скачивает и не меняет в системе.
# Требования: bash 4+, coreutils (df, du, timeout, numfmt, mktemp), util-linux (findmnt, lsblk).
# Опционально: lsof, mdadm, lvm2, btrfs-progs, smartmontools, docker, snapd, flatpak.
set -euo pipefail
# C-локаль: стабильные колонки и сортировка; заголовки таблиц — ASCII (printf в bash считает ширину в байтах)
export LC_ALL=C

# ------------------------------------------------------------------ параметры
TOPN=20
MIN_FILE_SIZE_MB=100
QUICK_MODE=false
DEEP_MODE=false
WITH_SMART=false
EXCLUDE_PSEUDO=true
OUTPUT_FORMAT="txt"     # txt | json | csv
OUTPUT_FILE=""
ONLY_MOUNTS=""

usage() {
  cat <<EOF
Использование: $0 [ОПЦИИ]

Опции:
  --quick              Быстрый режим: без поиска крупных файлов
  --deep               Глубокий режим: обход каталогов на 2 уровня и увеличенные таймауты
  --topn N             Сколько строк показывать в топах (по умолчанию: $TOPN)
  --min N              Минимальный размер файла в МиБ (по умолчанию: $MIN_FILE_SIZE_MB)
  --with-smart         SMART-диагностика (нужен root и smartctl)
  --include-pseudo     Показать псевдо-ФС (tmpfs, proc и т.д.)
  --only MOUNTS        Только указанные точки монтирования, через запятую: "/,/home"
  --json [FILE]        JSON в stdout или в файл (с FILE текстовый отчёт идёт в stdout, файл — только JSON)
  --csv [FILE]         CSV по файловым системам в stdout или в файл
  --txt [FILE]         Текстовый отчёт в stdout; с FILE — полный отчёт сохраняется в файл и печатается
  -h, --help           Показать эту справку

Примеры:
  $0
  $0 --quick --only "/"
  $0 --topn 10 --min 50
  $0 --deep --with-smart --json report.json
EOF
}

die_arg() { echo "disk-usage: $*" >&2; echo "Подсказка: $0 --help" >&2; exit 2; }

while (($#)); do
  case "$1" in
    --quick)          QUICK_MODE=true; shift ;;
    --deep)           DEEP_MODE=true; shift ;;
    --topn)
      (($# >= 2)) || die_arg "--topn требует число"
      [[ "$2" =~ ^[1-9][0-9]*$ ]] || die_arg "--topn: нужно положительное целое, получено '$2'"
      TOPN="$2"; shift 2 ;;
    --min)
      (($# >= 2)) || die_arg "--min требует число"
      [[ "$2" =~ ^[0-9]+$ ]] || die_arg "--min: нужно целое >= 0 (в МиБ), получено '$2'"
      MIN_FILE_SIZE_MB="$2"; shift 2 ;;
    --with-smart)     WITH_SMART=true; shift ;;
    --include-pseudo) EXCLUDE_PSEUDO=false; shift ;;
    --only)
      (($# >= 2)) || die_arg "--only требует список точек монтирования"
      [[ -n "$2" ]] || die_arg "--only: пустой список"
      ONLY_MOUNTS="$2"; shift 2 ;;
    --json|--csv|--txt)
      OUTPUT_FORMAT="${1#--}"; shift
      if (($#)) && [[ "$1" != -* ]]; then OUTPUT_FILE="$1"; shift; else OUTPUT_FILE=""; fi ;;
    -h|--help)        usage; exit 0 ;;
    --)               shift; break ;;
    *)                die_arg "неизвестная опция: $1" ;;
  esac
done
(($# == 0)) || die_arg "лишние аргументы: $*"

if [[ "$WITH_SMART" == true && $EUID -ne 0 ]]; then
  echo "disk-usage: для --with-smart нужны права root" >&2
  exit 1
fi

# ------------------------------------------------------------------ зависимости
REQUIRED_TOOLS="df findmnt lsblk du sort awk sed grep timeout numfmt mktemp head wc hostname date"
missing_required=()
for t in $REQUIRED_TOOLS; do command -v "$t" >/dev/null 2>&1 || missing_required+=("$t"); done
if ((${#missing_required[@]})); then
  echo "disk-usage: не найдены обязательные утилиты: ${missing_required[*]}" >&2
  echo "Установите: apt-get install -y coreutils util-linux gawk" >&2
  exit 1
fi

OPTIONAL_MAP=(lsof:lsof mdadm:mdadm pvs:lvm2 vgs:lvm2 lvs:lvm2 btrfs:btrfs-progs
              smartctl:smartmontools docker:docker.io snap:snapd flatpak:flatpak)
missing_opt=()
missing_pkgs=()
for entry in "${OPTIONAL_MAP[@]}"; do
  t=${entry%%:*}; pkg=${entry#*:}
  if ! command -v "$t" >/dev/null 2>&1; then
    missing_opt+=("$t"); [[ " ${missing_pkgs[*]} " == *" $pkg "* ]] || missing_pkgs+=("$pkg")
  fi
done
if ((${#missing_opt[@]})); then
  echo "disk-usage: не найдены опциональные утилиты: ${missing_opt[*]} (пакеты: ${missing_pkgs[*]}) — соответствующие разделы будут пропущены" >&2
fi

# ------------------------------------------------------------------ цвета и режим
if [[ -t 1 && -z "${NO_COLOR:-}" && -z "$OUTPUT_FILE" ]]; then
  RED=$'\033[0;31m'; GREEN=$'\033[0;32m'; YELLOW=$'\033[1;33m'
  BLUE=$'\033[0;34m'; CYAN=$'\033[0;36m'; BOLD=$'\033[1m'; NC=$'\033[0m'
else
  RED=""; GREEN=""; YELLOW=""; BLUE=""; CYAN=""; BOLD=""; NC=""
fi

if [[ "$DEEP_MODE" == true ]]; then
  DIR_DEPTH=2; T_DIR=120; T_FILES=240
else
  DIR_DEPTH=1; T_DIR=60;  T_FILES=120
fi
T_DF=15          # таймаут на df/findmnt (зависшие NFS)
T_CMD=20         # таймаут на lsof/docker/snap/smartctl

PSEUDO_RE='^(tmpfs|devtmpfs|proc|sysfs|devpts|securityfs|cgroup|cgroup2|pstore|bpf|tracefs|debugfs|hugetlbfs|mqueue|configfs|fusectl|fuse\.lxcfs|autofs|binfmt_misc|rpc_pipefs|nsfs|efivarfs|selinuxfs)$'
NET_RE='^(nfs|nfs4|cifs|smb3|sshfs|fuse\.sshfs|9p|fuse\.curlftpfs)$'

WORKDIR=$(mktemp -d "${TMPDIR:-/tmp}/disk-usage.XXXXXX")
trap 'rm -rf "$WORKDIR"' EXIT

print_header() {
  printf '\n%s%s━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━%s\n' "$CYAN" "$BOLD" "$NC"
  printf '%s%s  %s%s\n' "$CYAN" "$BOLD" "$1" "$NC"
  printf '%s%s━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━%s\n\n' "$CYAN" "$BOLD" "$NC"
}
print_subheader() { printf '%s%s▶ %s%s\n' "$BLUE" "$BOLD" "$1" "$NC"; }
warn() { printf '%s!! %s%s\n' "$YELLOW" "$*" "$NC" >&2; }

format_kb() {
  local kb="${1:-0}"
  numfmt --to=iec-i --suffix=B --format='%.1f' "$((kb * 1024))" 2>/dev/null || printf '%sKiB' "$kb"
}
format_bytes() {
  local b="${1:-0}"
  numfmt --to=iec-i --suffix=B --format='%.1f' "$b" 2>/dev/null || printf '%sB' "$b"
}

only_match() {
  local mnt="$1" IFS=',' item
  [[ -z "$ONLY_MOUNTS" ]] && return 0
  for item in $ONLY_MOUNTS; do
    [[ -n "$item" && "$mnt" == "$item" ]] && return 0
  done
  return 1
}

# ------------------------------------------------------------------ сбор данных о ФС
declare -A INODES=()
collect_filesystems() {
  : > "$WORKDIR/fs.tsv"
  : > "$WORKDIR/alerts.tsv"

  local df_out="$WORKDIR/df.txt"
  local rc=0
  timeout "$T_DF" df -TkP > "$df_out" 2>"$WORKDIR/df.err" || rc=$?
  if ((rc == 124)); then warn "df не ответил за ${T_DF}с (зависшее сетевое монтирование?)"; fi
  if [[ ! -s "$df_out" ]]; then
    cat "$WORKDIR/df.err" >&2 || true
    echo "disk-usage: не удалось получить список файловых систем" >&2
    exit 1
  fi

  local inode_out="$WORKDIR/df_inodes.txt"
  timeout "$T_DF" df -iPk > "$inode_out" 2>/dev/null || true
  local i_fs i_total i_used i_free i_pct i_mount
  while IFS= read -r line; do
    [[ -z "$line" || "$line" == Filesystem* ]] && continue
    read -r i_fs i_total i_used i_free i_pct i_mount <<< "$line" || continue
    [[ -n "${i_mount:-}" ]] || continue
    INODES["$i_mount"]="${i_pct}|${i_used}|${i_total}"
  done < "$inode_out"

  local line fs fstype total used avail pct mount rest
  local first=1 use_num use_disp ipct iuse itotal inode_info
  while IFS= read -r line; do
    [[ -z "$line" ]] && continue
    if ((first)); then first=0; [[ "$line" == Filesystem* ]] && continue; fi
    read -r fs fstype total used avail pct mount <<< "$line" || continue
    [[ -n "${mount:-}" && "$total" =~ ^[0-9]+$ && "$used" =~ ^[0-9]+$ && "$avail" =~ ^[0-9]+$ ]] || continue

    if [[ "$EXCLUDE_PSEUDO" == true && "$fstype" =~ $PSEUDO_RE ]]; then continue; fi
    only_match "$mount" || continue

    use_disp="$pct"
    use_num="${pct%\%}"
    [[ "$use_num" =~ ^[0-9]+$ ]] || use_num=""

    inode_info="${INODES[$mount]:-}"
    if [[ -n "$inode_info" ]]; then
      ipct=${inode_info%%|*}; rest=${inode_info#*|}
      iuse=${rest%%|*}; itotal=${rest##*|}
    else
      ipct="-"; iuse=""; itotal=""
    fi
    local iuse_num="${ipct%\%}"
    [[ "$iuse_num" =~ ^[0-9]+$ ]] || iuse_num=""

    printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' \
      "$mount" "$fstype" "$fs" "$total" "$used" "$avail" "$use_disp" "$use_num" "$ipct" "$iuse_num" "$iuse" >> "$WORKDIR/fs.tsv"
  done < "$df_out"

  if [[ -n "$ONLY_MOUNTS" && ! -s "$WORKDIR/fs.tsv" ]]; then
    echo "disk-usage: по --only '$ONLY_MOUNTS' ничего не найдено (проверьте точки монтирования)" >&2
    exit 1
  fi
}

# ------------------------------------------------------------------ разделы отчёта
show_filesystem_summary() {
  print_header "1. Сводка по файловым системам"
  printf '%-24s %-10s %10s %10s %10s %6s %8s %s\n' \
    "MOUNT POINT" "FSTYPE" "TOTAL" "USED" "AVAIL" "USE%" "INODES%" "SOURCE"
  printf '%s\n' "──────────────────────────────────────────────────────────────────────────────────────────────────────────────"
  local mount fstype fs total used avail use_disp use_num ipct iuse_num iuse
  local color
  while IFS=$'\t' read -r mount fstype fs total used avail use_disp use_num ipct iuse_num iuse; do
    color=""
    if [[ -n "$use_num" ]]; then
      if ((use_num >= 90)); then color="$RED"; elif ((use_num >= 80)); then color="$YELLOW"; fi
    fi
    printf '%s%-24s %-10s %10s %10s %10s %6s %8s %s%s\n' "$color" \
      "$mount" "$fstype" "$(format_kb "$total")" "$(format_kb "$used")" "$(format_kb "$avail")" \
      "$use_disp" "$ipct" "$fs" "$NC"
  done < "$WORKDIR/fs.tsv"
}

show_mount_tree() {
  print_header "2. Карта монтирований (дерево)"
  local out="$WORKDIR/findmnt.txt" rc=0
  if [[ "$EXCLUDE_PSEUDO" == true ]]; then
    timeout "$T_DF" findmnt -D -t ext4,xfs,btrfs,nfs,nfs4,cifs,fuse,exfat,vfat,ntfs,overlay,erofs \
      > "$out" 2>/dev/null || rc=$?
  else
    timeout "$T_DF" findmnt -D > "$out" 2>/dev/null || rc=$?
  fi
  if ((rc == 124)); then warn "findmnt не ответил за ${T_DF}с"
  elif ((rc != 0)); then warn "findmnt завершился с ошибкой (код $rc)"; fi
  [[ -s "$out" ]] && cat "$out" || echo "Нет данных"
}

show_device_topology() {
  print_header "3. Топология устройств (цепочка зависимостей)"
  local mount fstype source total used avail use_disp use_num ipct iuse_num iuse
  while IFS=$'\t' read -r mount fstype source total used avail use_disp use_num ipct iuse_num iuse; do
    printf '%s%s%s → %s%s%s @ %s%s%s\n' "$BOLD" "$mount" "$NC" "$GREEN" "$fstype" "$NC" "$YELLOW" "$source" "$NC"
    if [[ "$source" == /dev/* ]] && command -v lsblk >/dev/null 2>&1; then
      timeout 5 lsblk -no NAME,TYPE,SIZE,FSTYPE,MOUNTPOINT -- "$source" 2>/dev/null | sed 's/^/  /' || true
    fi
    echo
  done < "$WORKDIR/fs.tsv"
}

lsblk_field() {
  local line="$1" key="$2"
  if [[ "$line" =~ ${key}=\"([^\"]*)\" ]]; then printf '%s' "${BASH_REMATCH[1]}"; else printf '%s' "-"; fi
}

show_physical_disks() {
  print_header "4. Идентификация физических дисков"
  local out="$WORKDIR/lsblk.txt"
  timeout 10 lsblk -dnP -o NAME,SIZE,MODEL,SERIAL,WWN,ROTA,HCTL > "$out" 2>/dev/null || true
  if [[ ! -s "$out" ]]; then echo "Нет данных"; return; fi
  printf '%-10s %10s %-28s %-20s %-20s %6s %s\n' "DEVICE" "SIZE" "MODEL" "SERIAL" "WWN" "TYPE" "HCTL/PCI"
  printf '%s\n' "──────────────────────────────────────────────────────────────────────────────────────────────────────────"
  local line name size model serial wwn rota hctl dtype
  while IFS= read -r line; do
    [[ -z "$line" ]] && continue
    name=$(lsblk_field "$line" NAME)
    [[ "$name" =~ ^(loop|ram|zram) ]] && continue
    size=$(lsblk_field "$line" SIZE); model=$(lsblk_field "$line" MODEL)
    serial=$(lsblk_field "$line" SERIAL); wwn=$(lsblk_field "$line" WWN)
    rota=$(lsblk_field "$line" ROTA); hctl=$(lsblk_field "$line" HCTL)
    case "$rota" in 0) dtype="SSD" ;; 1) dtype="HDD" ;; *) dtype="-" ;; esac
    printf '%-10s %10s %-28s %-20s %-20s %6s %s\n' "/dev/$name" "$size" "$model" "$serial" "$wwn" "$dtype" "$hctl"
  done < "$out"
}

show_raid_lvm_btrfs() {
  print_header "5. RAID / LVM / Btrfs — статус"
  if command -v mdadm >/dev/null 2>&1 && [[ -r /proc/mdstat ]]; then
    print_subheader "MD RAID"
    cat /proc/mdstat
    local arrays="$WORKDIR/mdarrays.txt"
    timeout 10 mdadm --detail --scan 2>/dev/null > "$arrays" || true
    local array
    if [[ -s "$arrays" ]]; then
      while read -r _ array _; do
        [[ -n "${array:-}" && "$array" == /dev/* ]] || continue
        printf '%sДетали: %s%s\n' "$YELLOW" "$array" "$NC"
        timeout 10 mdadm --detail "$array" 2>/dev/null | awk '/State|Active Devices|Failed|Spare/' || true
      done < "$arrays"
    else
      echo "RAID-массивы не найдены"
    fi
    echo
  fi

  if command -v pvs >/dev/null 2>&1; then
    print_subheader "LVM"
    local lvm_out="$WORKDIR/lvm.txt" found=0
    timeout 10 pvs -o pv_name,vg_name,pv_size,pv_free,pv_used --units g > "$lvm_out" 2>/dev/null || true
    if [[ -s "$lvm_out" ]]; then cat "$lvm_out"; found=1; fi
    timeout 10 vgs -o vg_name,pv_count,lv_count,vg_size,vg_free --units g > "$lvm_out" 2>/dev/null || true
    if [[ -s "$lvm_out" ]]; then cat "$lvm_out"; found=1; fi
    timeout 10 lvs -o lv_name,vg_name,lv_size,data_percent,metadata_percent,lv_attr --units g > "$lvm_out" 2>/dev/null || true
    if [[ -s "$lvm_out" ]]; then cat "$lvm_out"; found=1; fi
    ((found == 0)) && echo "LVM не обнаружен"
    echo
  fi

  if command -v btrfs >/dev/null 2>&1; then
    print_subheader "Btrfs"
    local btrfs_out="$WORKDIR/btrfs.txt"
    timeout 10 btrfs filesystem show > "$btrfs_out" 2>/dev/null || true
    if [[ -s "$btrfs_out" ]]; then
      cat "$btrfs_out"; echo
      local mount fstype rest
      while IFS=$'\t' read -r mount fstype rest; do
        [[ "$fstype" == "btrfs" ]] || continue
        printf '%sИспользование: %s%s\n' "$YELLOW" "$mount" "$NC"
        timeout 10 btrfs filesystem usage "$mount" 2>/dev/null || true
        echo
      done < "$WORKDIR/fs.tsv"
    else
      echo "Btrfs ФС не найдены"
    fi
    echo
  fi
}

show_network_mounts() {
  print_header "6. Сетевые и внешние монтирования"
  local raw="$WORKDIR/mounts.txt" filtered="$WORKDIR/netmounts.txt"
  timeout "$T_DF" findmnt -rn -o TARGET,SOURCE,FSTYPE,OPTIONS > "$raw" 2>/dev/null || true
  awk -F' ' '$3 ~ /^(nfs|nfs4|cifs|smb3|fuse.*|overlay|squashfs)$/ && $3 != "fusectl" && $3 != "fuse.lxcfs" {print}' "$raw" > "$filtered" || true
  if [[ ! -s "$filtered" ]]; then
    echo "Сетевые/внешние монтирования не найдены"
    return
  fi
  local mnt src fstype opts line
  while IFS= read -r line; do
    read -r mnt src fstype opts <<< "$line" || continue
    printf '%s%s%s ← %s%s%s от %s%s%s\n' "$BOLD" "$mnt" "$NC" "$GREEN" "$fstype" "$NC" "$YELLOW" "$src" "$NC"
    printf '  Опции: %s\n\n' "${opts:--}"
  done < "$filtered"
}

show_large_directories() {
  print_header "7. Крупные каталоги (топ-$TOPN на ФС, глубина $DIR_DEPTH)"
  local mount fstype source total used avail use_disp use_num ipct iuse_num iuse
  local tmp="$WORKDIR/du_raw.txt" sorted="$WORKDIR/du_sorted.txt" top="$WORKDIR/du_top.txt"
  local rc size_kb path
  : > "$WORKDIR/dirs.tsv"
  while IFS=$'\t' read -r mount fstype source total used avail use_disp use_num ipct iuse_num iuse; do
    printf '%s%s▶ Монтирование: %s (устройство: %s)%s\n' "$BLUE" "$BOLD" "$mount" "$source" "$NC"
    if [[ "$fstype" =~ $NET_RE ]]; then
      echo "  пропуск: сетевая ФС"; echo
      continue
    fi
    rc=0
    timeout "$T_DIR" du -x -k -d "$DIR_DEPTH" -- "$mount" 2>/dev/null \
      | awk -F'\t' -v OFS='\t' '{size=$1; $1=""; sub(/^[ \t]+/,""); print size, $0}' > "$tmp" || rc=$?
    if ((rc == 124)); then
      echo "  ${YELLOW}таймаут ${T_DIR}с — показаны неполные данные${NC}"
    fi
    if [[ ! -s "$tmp" ]]; then
      echo "  нет данных"; echo
      continue
    fi
    sort -t$'\t' -k1,1nr "$tmp" -o "$sorted" || cp "$tmp" "$sorted"
    head -n "$TOPN" "$sorted" > "$top" || true
    printf '  %-78s %12s\n' "DIRECTORY" "SIZE"
    echo "  ───────────────────────────────────────────────────────────────────────────────────────────"
    while IFS=$'\t' read -r size_kb path; do
      [[ -n "${path:-}" ]] || continue
      printf '  %-78s %12s\n' "$path" "$(format_kb "$size_kb")"
      printf '%s\t%s\t%s\n' "$mount" "$size_kb" "$path" >> "$WORKDIR/dirs.tsv"
    done < "$top"
    echo
  done < "$WORKDIR/fs.tsv"
}

show_large_files() {
  if [[ "$QUICK_MODE" == true ]]; then
    echo -e "${YELLOW}Поиск крупных файлов пропущен (--quick)${NC}\n"
    return
  fi
  print_header "8. Крупные файлы (≥ ${MIN_FILE_SIZE_MB} МиБ)"
  local mount fstype source total used avail use_disp use_num ipct iuse_num iuse
  local tmp="$WORKDIR/find_raw.txt" sorted="$WORKDIR/find_sorted.txt" top="$WORKDIR/find_top.txt"
  local rc=0
  : > "$WORKDIR/files.tsv"
  local found=0
  while IFS=$'\t' read -r mount fstype source total used avail use_disp use_num ipct iuse_num iuse; do
    if [[ "$fstype" =~ $NET_RE ]]; then continue; fi
    rc=0
    timeout "$T_FILES" find "$mount" -xdev -type f -size "+${MIN_FILE_SIZE_MB}M" -printf '%s\t%p\n' \
      > "$tmp" 2>/dev/null || rc=$?
    if ((rc == 124)); then warn "поиск крупных файлов на $mount прерван по таймауту ${T_FILES}с"
    elif ((rc != 0 && rc != 1)); then warn "find на $mount завершился с кодом $rc"; fi
    [[ -s "$tmp" ]] || continue
    sort -t$'\t' -k1,1nr "$tmp" -o "$sorted" || cp "$tmp" "$sorted"
    head -n "$TOPN" "$sorted" > "$top" || true
    if ((found == 0)); then
      printf '%-12s %-10s %s\n' "SIZE" "DEVICE" "PATH"
      echo "──────────────────────────────────────────────────────────────────────────────────────────────"
    fi
    local size_b path
    while IFS=$'\t' read -r size_b path; do
      [[ -n "${path:-}" ]] || continue
      found=1
      printf '%-12s %-10s %s\n' "$(format_bytes "$size_b")" "$source" "$path"
      printf '%s\t%s\t%s\t%s\n' "$mount" "$size_b" "$path" "$source" >> "$WORKDIR/files.tsv"
    done < "$top"
  done < "$WORKDIR/fs.tsv"
  ((found == 0)) && echo "Файлов размером ≥ ${MIN_FILE_SIZE_MB} МиБ не найдено"
  echo
}

show_logs_and_caches() {
  print_header "9. Журналы и кеши"
  if command -v journalctl >/dev/null 2>&1; then
    print_subheader "Журналы systemd"
    timeout 10 journalctl --disk-usage 2>/dev/null || echo "Недоступно (нужен root?)"
    echo
  fi
  print_subheader "Типичные каталоги кешей"
  local dirs=("/var/log" "/var/cache/apt/archives" "/var/tmp" "/tmp"
              "/var/lib/apt/lists" "/var/lib/docker" "/var/lib/snapd/snaps" "/root/.cache")
  local d size
  for d in "${dirs[@]}"; do
    [[ -d "$d" ]] || continue
    size=$(timeout 15 du -sh -- "$d" 2>/dev/null | awk '{print $1}' || true)
    printf '  %-40s %s\n' "$d" "${size:-?}"
  done
  shopt -s nullglob
  for d in /home/*/.cache; do
    [[ -d "$d" ]] || continue
    size=$(timeout 15 du -sh -- "$d" 2>/dev/null | awk '{print $1}' || true)
    printf '  %-40s %s\n' "$d" "${size:-?}"
  done
  shopt -u nullglob
  echo
}

show_containers() {
  print_header "10. Контейнеры, snap, flatpak"
  if command -v docker >/dev/null 2>&1; then
    print_subheader "Docker"
    timeout "$T_CMD" docker system df 2>/dev/null || echo "Docker недоступен (не запущен или нет прав)"
    echo
  fi
  if command -v snap >/dev/null 2>&1; then
    print_subheader "Snap"
    timeout "$T_CMD" snap list 2>/dev/null || echo "Snap недоступен"
    echo
  fi
  if command -v flatpak >/dev/null 2>&1; then
    print_subheader "Flatpak"
    timeout "$T_CMD" flatpak list 2>/dev/null || echo "Flatpak не настроен"
    echo
  fi
}

show_deleted_files() {
  print_header "11. Удалённые, но открытые файлы (leaked disk usage)"
  if ! command -v lsof >/dev/null 2>&1; then
    echo "lsof не установлен — пропущено"; echo; return
  fi
  local out="$WORKDIR/lsof.txt"
  timeout "$T_CMD" lsof -nP +L1 > "$out" 2>/dev/null || true
  if [[ -s "$out" ]]; then
    cat "$out"
    [[ $EUID -ne 0 ]] && echo "(запуск не от root: видны только свои процессы)"
  else
    echo "Нет открытых удалённых файлов"
  fi
  echo
}

show_swap_tmpfs() {
  print_header "12. Swap и tmpfs"
  print_subheader "Swap"
  local out="$WORKDIR/swapon.txt"
  timeout 10 swapon --show --bytes > "$out" 2>/dev/null || true
  if [[ -s "$out" ]]; then cat "$out"; else echo "Swap не используется"; fi
  echo
  print_subheader "tmpfs / shm"
  local dfh="$WORKDIR/dfh.txt"
  timeout "$T_DF" df -hTP > "$dfh" 2>/dev/null || true
  awk 'NR==1 || $2 ~ /^(tmpfs|devtmpfs)$/ {print}' "$dfh" | sed 's/  */ /g'
  echo
}

show_smart() {
  if [[ "$WITH_SMART" != true ]]; then
    echo -e "${YELLOW}SMART не запрошен (--with-smart) — пропуск.${NC}\n"
    return
  fi
  print_header "13. SMART статус дисков"
  if ! command -v smartctl >/dev/null 2>&1; then
    echo "smartctl не установлен — пропуск."; echo; return
  fi
  local out="$WORKDIR/smart_scan.txt" dev
  timeout "$T_CMD" smartctl --scan > "$out" 2>/dev/null || true
  if [[ ! -s "$out" ]]; then echo "Устройства для SMART не найдены"; echo; return; fi
  while read -r dev _; do
    [[ -n "${dev:-}" ]] || continue
    printf '%s%s▶ %s%s\n' "$BLUE" "$BOLD" "$dev" "$NC"
    timeout "$T_CMD" smartctl -H -A "$dev" 2>/dev/null || echo "Не удалось прочитать SMART"
    echo
  done < "$out"
}

show_alerts() {
  print_header "14. Оповещения / предупреждения"
  local mount fstype fs total used avail use_disp use_num ipct iuse_num iuse
  local count=0
  : > "$WORKDIR/alerts.tsv"
  while IFS=$'\t' read -r mount fstype fs total used avail use_disp use_num ipct iuse_num iuse; do
    if [[ -n "$use_num" ]]; then
      if ((use_num >= 90)); then
        printf 'КРИТИЧНО\t%s заполнен на %s\n' "$mount" "$use_disp" >> "$WORKDIR/alerts.tsv"; count=$((count + 1))
      elif ((use_num >= 80)); then
        printf 'ВНИМАНИЕ\t%s заполнен на %s\n' "$mount" "$use_disp" >> "$WORKDIR/alerts.tsv"; count=$((count + 1))
      fi
    fi
    if [[ -n "$iuse_num" ]]; then
      if ((iuse_num >= 90)); then
        printf 'КРИТИЧНО\t%s: inodes заняты на %s\n' "$mount" "$ipct" >> "$WORKDIR/alerts.tsv"; count=$((count + 1))
      elif ((iuse_num >= 80)); then
        printf 'ВНИМАНИЕ\t%s: inodes заняты на %s\n' "$mount" "$ipct" >> "$WORKDIR/alerts.tsv"; count=$((count + 1))
      fi
    fi
  done < "$WORKDIR/fs.tsv"
  if ((count == 0)); then
    echo "Нет предупреждений."
  else
    local sev msg
    while IFS=$'\t' read -r sev msg; do
      printf -- '- [%s] %s\n' "$sev" "$msg"
    done < "$WORKDIR/alerts.tsv"
  fi
  echo
}

show_fstab() {
  print_header "15. /etc/fstab"
  if [[ -r /etc/fstab ]]; then
    echo "(может содержать учётные данные — не публикуйте без чистки)"
    awk 'NF && $1 !~ /^#/ {print}' /etc/fstab
  else
    echo "Файл /etc/fstab недоступен"
  fi
  echo
}

show_totals() {
  print_header "ИТОГИ"
  local mount fstype source total used avail rest
  local total_all=0 used_all=0 avail_all=0
  declare -A seen=()
  while IFS=$'\t' read -r mount fstype source total used avail rest; do
    [[ "$total" =~ ^[0-9]+$ ]] || continue
    # одинаковые ФС, смонтированные несколько раз (bind/дубли), считаем один раз
    local key="${source}|${fstype}|${total}"
    [[ -n "${seen[$key]:-}" ]] && continue
    seen[$key]=1
    total_all=$((total_all + total)); used_all=$((used_all + used)); avail_all=$((avail_all + avail))
  done < "$WORKDIR/fs.tsv"
  printf '%sОбщая ёмкость:%s   %s\n' "$BOLD" "$NC" "$(format_kb "$total_all")"
  printf '%sИспользовано:%s     %s\n' "$BOLD" "$NC" "$(format_kb "$used_all")"
  printf '%sДоступно:%s         %s\n' "$BOLD" "$NC" "$(format_kb "$avail_all")"
  if ((total_all > 0)); then
    printf '%sПроцент использования:%s %d%%\n' "$BOLD" "$NC" "$((used_all * 100 / total_all))"
  fi
  echo
}

run_report() {
  printf '%s%s\n' "$BOLD" "$CYAN"
  cat <<'EOF'
╔══════════════════════════════════════════════════════════════════╗
║         DISK SPACE ANALYZER — Анализ дисковой системы            ║
║                    Debian 12 / Ubuntu 20+                        ║
╚══════════════════════════════════════════════════════════════════╝
EOF
  printf '%s\n' "$NC"
  printf 'Запуск: %s\n' "$(date '+%Y-%m-%d %H:%M:%S')"
  printf 'Режим: %s%s%s\n' "$BOLD" "$MODE_STR" "$NC"
  echo
  show_filesystem_summary
  show_mount_tree
  show_device_topology
  show_physical_disks
  show_raid_lvm_btrfs
  show_network_mounts
  show_large_directories
  show_large_files
  show_logs_and_caches
  show_containers
  show_deleted_files
  show_swap_tmpfs
  show_smart
  show_alerts
  show_fstab
  show_totals
  printf '%s%s✓ Анализ завершён: %s%s\n\n' "$GREEN" "$BOLD" "$(date '+%Y-%m-%d %H:%M:%S')" "$NC"
}

# ------------------------------------------------------------------ экспорт
json_esc() {
  local s="${1-}"
  s=${s//\\/\\\\}
  s=${s//\"/\\\"}
  s=${s//$'\t'/\\t}
  s=${s//$'\r'/\\r}
  s=${s//$'\n'/\\n}
  printf '%s' "$s"
}

csv_esc() {
  local s="${1-}"
  if [[ "$s" == *[,\"$'\n']* ]]; then
    s=${s//\"/\"\"}
    printf '"%s"' "$s"
  else
    printf '%s' "$s"
  fi
}

export_json() {
  local first ts host mode_json q d
  ts=$(date -Iseconds)
  host=$(hostname 2>/dev/null || echo unknown)
  if [[ "$QUICK_MODE" == true ]]; then q=true; else q=false; fi
  if [[ "$DEEP_MODE" == true ]]; then d=true; else d=false; fi

  printf '{\n'
  printf '  "timestamp": "%s",\n' "$(json_esc "$ts")"
  printf '  "hostname": "%s",\n' "$(json_esc "$host")"
  printf '  "mode": "%s",\n' "$(json_esc "$MODE_STR")"
  printf '  "options": {"topn": %s, "min_file_size_mb": %s, "quick": %s, "deep": %s},\n' \
    "$TOPN" "$MIN_FILE_SIZE_MB" "$q" "$d"

  printf '  "filesystems": [\n'
  first=1
  local mount fstype source total used avail use_disp use_num ipct iuse_num iuse
  while IFS=$'\t' read -r mount fstype source total used avail use_disp use_num ipct iuse_num iuse; do
    ((first)) || printf ',\n'; first=0
    printf '    {"mount": "%s", "fstype": "%s", "source": "%s", "total_kb": %s, "used_kb": %s, "avail_kb": %s, "use_pct": "%s", "inode_use_pct": "%s"}' \
      "$(json_esc "$mount")" "$(json_esc "$fstype")" "$(json_esc "$source")" "$total" "$used" "$avail" \
      "$(json_esc "$use_disp")" "$(json_esc "$ipct")"
  done < "$WORKDIR/fs.tsv"
  printf '\n  ],\n'

  printf '  "large_directories": [\n'
  first=1
  local size_kb path
  if [[ -s "$WORKDIR/dirs.tsv" ]]; then
    while IFS=$'\t' read -r mount size_kb path; do
      ((first)) || printf ',\n'; first=0
      printf '    {"mount": "%s", "size_kb": %s, "path": "%s"}' \
        "$(json_esc "$mount")" "$size_kb" "$(json_esc "$path")"
    done < "$WORKDIR/dirs.tsv"
  fi
  printf '\n  ],\n'

  printf '  "large_files": [\n'
  first=1
  local size_b device
  if [[ -s "$WORKDIR/files.tsv" ]]; then
    while IFS=$'\t' read -r mount size_b path device; do
      ((first)) || printf ',\n'; first=0
      printf '    {"mount": "%s", "size_bytes": %s, "path": "%s", "device": "%s"}' \
        "$(json_esc "$mount")" "$size_b" "$(json_esc "$path")" "$(json_esc "$device")"
    done < "$WORKDIR/files.tsv"
  fi
  printf '\n  ],\n'

  printf '  "alerts": [\n'
  first=1
  local sev msg
  if [[ -s "$WORKDIR/alerts.tsv" ]]; then
    while IFS=$'\t' read -r sev msg; do
      ((first)) || printf ',\n'; first=0
      printf '    {"severity": "%s", "message": "%s"}' "$(json_esc "$sev")" "$(json_esc "$msg")"
    done < "$WORKDIR/alerts.tsv"
  fi
  printf '\n  ]\n'
  printf '}\n'
}

export_csv() {
  local ts host
  ts=$(date -Iseconds); host=$(hostname 2>/dev/null || echo unknown)
  printf 'Timestamp,Host,Mount,Source,FSType,TotalKB,UsedKB,AvailKB,UsePct,InodeUsePct\n'
  local mount fstype source total used avail use_disp use_num ipct iuse_num iuse
  while IFS=$'\t' read -r mount fstype source total used avail use_disp use_num ipct iuse_num iuse; do
    printf '%s,%s,%s,%s,%s,%s,%s,%s,%s,%s\n' \
      "$(csv_esc "$ts")" "$(csv_esc "$host")" "$(csv_esc "$mount")" "$(csv_esc "$source")" \
      "$(csv_esc "$fstype")" "$total" "$used" "$avail" "$(csv_esc "$use_disp")" "$(csv_esc "$ipct")"
  done < "$WORKDIR/fs.tsv"
}

# ------------------------------------------------------------------ main
if [[ "$QUICK_MODE" == true ]]; then
  MODE_STR="БЫСТРЫЙ"
elif [[ "$DEEP_MODE" == true ]]; then
  MODE_STR="ГЛУБОКИЙ"
else
  MODE_STR="СТАНДАРТНЫЙ"
fi

collect_filesystems

case "$OUTPUT_FORMAT" in
  txt)
    if [[ -n "$OUTPUT_FILE" ]]; then
      ( umask 077; run_report > "$OUTPUT_FILE" )
      cat "$OUTPUT_FILE"
      echo "Текстовый отчёт сохранён: $OUTPUT_FILE" >&2
    else
      run_report
    fi
    ;;
  json)
    if [[ -n "$OUTPUT_FILE" ]]; then
      run_report
      ( umask 077; export_json > "$OUTPUT_FILE" )
      echo "JSON-отчёт сохранён: $OUTPUT_FILE" >&2
    else
      run_report > /dev/null
      export_json
    fi
    ;;
  csv)
    if [[ -n "$OUTPUT_FILE" ]]; then
      run_report
      ( umask 077; export_csv > "$OUTPUT_FILE" )
      echo "CSV-отчёт сохранён: $OUTPUT_FILE" >&2
    else
      run_report > /dev/null
      export_csv
    fi
    ;;
esac

exit 0
