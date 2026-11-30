#!/usr/bin/env bash
# lib_files.sh: file store archives that come with some database dumps.
#
# Most dumps arrive alone, so their upgrades run without stored files and with the upgrade's file
# store check off. Some customers also send their file store (uploaded documents) as a zip. For those,
# the zip is unpacked into the bundle before the upgrade and the check is on for that run only, so the
# upgrade steps that read stored files work on real ones. FILE_STORE_ARCHIVES maps a database id to a
# glob for its archive. UPGRADE_FILES=0 runs every database without files.
declare -A FILE_STORE_ARCHIVES=( [customer-b]="customer-b_files_*.zip" )

# file_store_archive_for <id>: the newest matching archive in the current dir, or nothing.
file_store_archive_for() {
  local pat="${FILE_STORE_ARCHIVES[$1]:-}"
  [[ -n "$pat" && "${UPGRADE_FILES:-1}" == "1" ]] || return 0
  compgen -G "$pat" | sort | tail -n 1
}

# unpack_file_store <archive> <dir>: a single non-numeric top folder (the archive's own name) is
# dropped, so the tenant id folders land directly in <dir>.
unpack_file_store() {
  local zip="$1" dest="$2" tmp="$2.unpack" src
  rm -rf "$tmp" && mkdir -p "$tmp" "$dest" || return 1
  unzip -q "$zip" -d "$tmp" || { rm -rf "$tmp"; return 1; }
  src="$tmp"
  local -a top=("$tmp"/*)
  if (( ${#top[@]} == 1 )) && [[ -d "${top[0]}" && ! "$(basename "${top[0]}")" =~ ^[0-9]+$ ]]; then
    src="${top[0]}"
  fi
  mv "$src"/* "$dest"/ && rm -rf "$tmp"
}
