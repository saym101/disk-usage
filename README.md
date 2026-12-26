# 💾 Disk Space Analyzer

Аудитор дисковой системы для Debian 12 / Ubuntu 20+ (Bash 4+, x86_64/arm64).
Только чтение: скрипт ничего не устанавливает, не скачивает и не меняет в системе.

![License](https://img.shields.io/badge/license-MIT-blue.svg)
![Bash](https://img.shields.io/badge/bash-4.0%2B-green.svg)
![Platform](https://img.shields.io/badge/platform-Debian%20%7C%20Ubuntu-orange.svg)

## 🎯 Возможности

- **Файловые системы** — занятое место, inodes, типы, источники; псевдо-ФС (tmpfs, proc и т.д.) исключаются по умолчанию
- **Дерево монтирований** (`findmnt`) и **топология устройств** — от диска до точки монтирования
- **Физические диски** — модель, серийный номер, WWN, тип (SSD/HDD), HCTL/PCI
- **RAID / LVM / Btrfs** — статус массивов и томов (если установлены соответствующие утилиты)
- **Сетевые и внешние монтирования** — NFS, CIFS, FUSE, overlay, squashfs
- **Крупные каталоги и файлы** — топ по каждой ФС (глубина и таймауты настраиваются)
- **Журналы, кеши, контейнеры** — systemd-journal, типичные каталоги кешей, Docker, Snap, Flatpak
- **Удалённые, но открытые файлы** — через `lsof +L1`
- **Swap и tmpfs**
- **SMART-диагностика** — опционально (`--with-smart`, нужен root и `smartctl`)
- **Оповещения** — заполнение диска и inodes ≥80% (предупреждение) и ≥90% (критично)
- **Экспорт** — реальные JSON, CSV и полный текстовый отчёт
- **Только чтение** и безопасные таймауты на все внешние команды

## 📦 Установка

```bash
curl -fsSLO https://raw.githubusercontent.com/saym101/disk-usage/main/disk-usage.sh
chmod +x disk-usage.sh
sudo ./disk-usage.sh
```

### Зависимости

**Обязательные** (есть в базовой системе): `bash` 4+, `coreutils` (`df`, `du`, `sort`, `timeout`, `numfmt`, `mktemp`), `util-linux` (`findmnt`, `lsblk`), `awk`, `sed`, `grep`.

**Опциональные** — без них соответствующие разделы просто пропускаются (скрипт ничего сам не ставит, только сообщает в stderr, чего не хватает):

```bash
apt-get install -y lsof mdadm lvm2 btrfs-progs smartmontools docker.io snapd flatpak
```

## 🚀 Использование

```bash
# Стандартный анализ
./disk-usage.sh

# Быстрый режим (без поиска крупных файлов)
./disk-usage.sh --quick

# Глубокий анализ: обход каталогов на 2 уровня, увеличенные таймауты, SMART
sudo ./disk-usage.sh --deep --with-smart

# Топ-10, файлы от 50 МиБ, только корень и /home
./disk-usage.sh --topn 10 --min 50 --only "/,/home"

# Экспорт
./disk-usage.sh --quick --json report.json
./disk-usage.sh --quick --json > report.json      # в stdout — только JSON
./disk-usage.sh --csv data.csv
./disk-usage.sh --txt analysis.txt                # полный отчёт в файл (и на экран)

# Посмотреть псевдо-ФС (tmpfs, proc и т.д.)
./disk-usage.sh --include-pseudo
```

### Параметры

| Опция | Описание | По умолчанию |
|-------|----------|--------------|
| `--quick` | Пропустить поиск крупных файлов | выкл. |
| `--deep` | Глубина обхода каталогов 2 (вместо 1), таймауты 120/240 с (вместо 60/120) | выкл. |
| `--topn N` | Сколько строк показывать в топах (целое > 0) | 20 |
| `--min N` | Минимальный размер файла в МиБ (целое ≥ 0) | 100 |
| `--with-smart` | SMART-диагностика (нужен root и `smartctl`) | выкл. |
| `--include-pseudo` | Показать tmpfs, proc и т.д. | выкл. |
| `--only "MOUNTS"` | Только указанные точки монтирования через запятую | все |
| `--json [FILE]` | JSON в stdout или в FILE | — |
| `--csv [FILE]` | CSV по файловым системам в stdout или в FILE | — |
| `--txt [FILE]` | Текстовый отчёт в stdout; с FILE — сохранить полный отчёт в файл | — |
| `-h, --help` | Справка | — |

### Экспорт

- **JSON**: `timestamp`, `hostname`, `mode`, `options`, `filesystems` (mount, fstype, source, total/used/avail в KiB, use_pct, inode_use_pct), `large_directories`, `large_files`, `alerts`.
  С `--json FILE` в stdout печатается обычный текстовый отчёт, а в файл пишется только JSON. Без FILE в stdout идёт только JSON.
- **CSV**: `Timestamp,Host,Mount,Source,FSType,TotalKB,UsedKB,AvailKB,UsePct,InodeUsePct` (строки по всем выбранным ФС).
- **TXT**: полный текстовый отчёт.
- Файлы экспорта создаются с правами `0600` (могут содержать пути, серийники и `/etc/fstab`).

## 🎨 Пример вывода

```
━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━
  1. Сводка по файловым системам
━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━

MOUNT POINT              FSTYPE          TOTAL       USED      AVAIL   USE%  INODES% SOURCE
──────────────────────────────────────────────────────────────────────────────────────────────────────────────
/                        ext4           50.0GiB    35.2GiB    12.1GiB    74%      45% /dev/sda1
/home                    ext4          500.0GiB   420.0GiB    80.0GiB    84%      62% /dev/sdb1
/backups                 ext4         1000.0GiB   856.3GiB   143.7GiB    86%      71% /dev/sdc1

...
━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━
  14. Оповещения / предупреждения
━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━

- [ВНИМАНИЕ] /backups заполнен на 86%
- [ВНИМАНИЕ] /home заполнен на 84%
```

## 🔧 Решение проблем

**Скрипт не запускается:**
```bash
chmod +x disk-usage.sh
head -1 disk-usage.sh   # должно быть #!/usr/bin/env bash
bash -n disk-usage.sh   # проверка синтаксиса
```

**Нет данных в разделах (SMART, lsof, Docker, LVM и т.д.):**
```bash
sudo ./disk-usage.sh --with-smart   # полный вывод lsof и SMART — от root
# в stderr скрипт пишет, каких опциональных утилит не хватает
```

**Медленно или висит на сетевой ФС:**
```bash
./disk-usage.sh --quick --only "/"
./disk-usage.sh --quick --only "/" --topn 10
```

**Нужно ограничить анализ конкретными разделами:**
```bash
./disk-usage.sh --only "/,/home" --topn 10 --min 50
```
`--only` принимает точные точки монтирования (см. `MOUNT POINT` в сводке).

## 📝 Системные требования

- **ОС:** Debian 12, Ubuntu 20.04+ или совместимые (Linux, Bash 4+)
- **Права:** обычный пользователь (root — для SMART и полного `lsof`)
- **Обязательные утилиты:** `coreutils`, `util-linux`, `awk`, `sed`, `grep`
- **Опциональные:** `lsof`, `mdadm`, `lvm2`, `btrfs-progs`, `smartmontools`, `docker.io`, `snapd`, `flatpak`

## ⚠️ Замечания

- Для полного вывода `lsof` и `--with-smart` нужен root; под обычным пользователем видны только свои процессы.
- Сетевые ФС (NFS/CIFS/FUSE) исключаются из тяжёлых сканов (`du`/`find`), чтобы не вешать сервер; в сводке и разделе сетевых монтирований они остаются.
- Все внешние команды ограничены таймаутами; при таймауте выводится предупреждение, отчёт продолжается.
- `--only` принимает точные точки монтирования (`/`, `/home`, `/var/lib/...`), а не произвольные каталоги.
- Вывод содержит чувствительные данные (серийники/WWN, пути, `/etc/fstab`, который может содержать пароли CIFS) — не публикуйте отчёт без чистки.
- Скрипт работает в C-локали, чтобы не зависеть от локали системы; заголовки таблиц — на английском.

## 📄 Лицензия

MIT — свободное использование и модификация.
