# shellcheck shell=bash
# lib/download.sh — resumable download helpers (sourced).
#
# download_ranged URL OUT SIZE CONNS
#   Downloads the [already-present-prefix .. SIZE) tail of OUT using CONNS
#   parallel HTTP range connections.  A partial prefix in OUT.part and a
#   failed run are both resumable: rerun and it continues where it stopped.
#   The caller is responsible for checksum verification.
download_ranged() {
  local url="$1" out="$2" size="$3" conns="${4:-6}"
  local part="$out.part" chunks="$out.chunks"
  local have=0

  [ -f "$part" ] && have="$(file_size "$part")"
  if [ "$have" -gt "$size" ]; then
    die "$part is larger than expected ($have > $size) — remove it and retry"
  fi
  if [ "$have" -eq "$size" ]; then mv -f "$part" "$out"; return 0; fi

  rm -rf "$chunks"; mkdir -p "$chunks"
  local rem=$((size - have))
  local per=$(( (rem + conns - 1) / conns ))
  local pids="" i=0

  while [ "$i" -lt "$conns" ]; do
    local s=$((have + i * per))
    local e=$((s + per - 1))
    [ "$e" -ge "$size" ] && e=$((size - 1))
    if [ "$s" -lt "$size" ]; then
      (
        want=$((e - s + 1)); cf="$chunks/$i"; try=0
        : > "$cf"
        while :; do
          cur="$(file_size "$cf" 2>/dev/null || echo 0)"
          [ "$cur" -eq "$want" ] && exit 0
          # Ask only for the bytes still missing from this chunk.  Output is
          # appended, so a connection dropped halfway resumes from `cur`.
          curl -sS -fL --connect-timeout 20 --speed-time 30 --speed-limit 20480 \
            -r "$((s + cur))-$e" "$url" >> "$cf" || true
          try=$((try + 1))
          if [ "$try" -ge 80 ]; then echo "chunk $i failed after $try tries" >&2; exit 1; fi
          sleep 2
        done
      ) &
      pids="$pids $!"
    fi
    i=$((i + 1))
  done

  local pid failed=0
  for pid in $pids; do wait "$pid" || failed=1; done
  [ "$failed" -eq 0 ] || die "download failed (partial data kept in $part — rerun to resume)"

  i=0
  while [ "$i" -lt "$conns" ]; do
    [ -f "$chunks/$i" ] && cat "$chunks/$i" >> "$part"
    i=$((i + 1))
  done
  rm -rf "$chunks"
  [ "$(file_size "$part")" = "$size" ] || die "size mismatch after download: $(file_size "$part") != $size"
  mv -f "$part" "$out"
}

# download_simple URL OUT
#   Single-connection resumable download for hosts without an expected sha256
#   (used for the Arch Linux ARM cloud image).
download_simple() {
  local url="$1" out="$2" part="$2.part" try=0
  mkdir -p "$(dirname "$out")"
  if [ -s "$out" ]; then return 0; fi
  while [ "$try" -lt 30 ]; do
    if curl -fL -C - --connect-timeout 20 --speed-time 30 --speed-limit 20480 \
         --retry 3 --retry-delay 3 -o "$part" "$url"; then
      mv -f "$part" "$out"
      return 0
    fi
    try=$((try + 1))
    sleep 2
  done
  die "could not download $url"
}

# download_steamos_image
#   Ensures $DATA_DIR/$STEAMOS_IMAGE_NAME is present, complete and matches
#   STEAMOS_IMAGE_SHA256.  Reuses a verified copy without touching the network.
download_steamos_image() {
  local out="$DATA_DIR/$STEAMOS_IMAGE_NAME"
  mkdir -p "$DATA_DIR"

  if [ -f "$out" ] && [ "$(file_size "$out")" = "$STEAMOS_IMAGE_SIZE" ] &&
     [ "$(sha256_file "$out")" = "$STEAMOS_IMAGE_SHA256" ]; then
    log "SteamOS recovery image already downloaded and verified: $out"
    return 0
  fi

  if [ -f "$out" ]; then
    if [ "$(file_size "$out")" = "$STEAMOS_IMAGE_SIZE" ]; then
      die "existing $out has the expected size but the wrong sha256 — delete it and retry"
    fi
    # A previously interrupted "complete" download is really a partial prefix.
    mv -f "$out" "$out.part"
  fi

  log "Downloading $STEAMOS_IMAGE_NAME ($STEAMOS_IMAGE_SIZE bytes) from Valve"
  log "  $STEAMOS_IMAGE_URL"
  download_ranged "$STEAMOS_IMAGE_URL" "$out" "$STEAMOS_IMAGE_SIZE" 6

  local got
  got="$(sha256_file "$out")"
  if [ "$got" != "$STEAMOS_IMAGE_SHA256" ]; then
    mv -f "$out" "$out.part"
    die "sha256 mismatch for $out: got $got, expected $STEAMOS_IMAGE_SHA256 (kept as .part)"
  fi
  printf '%s  %s\n' "$got" "$STEAMOS_IMAGE_NAME" > "$out.sha256"
  log "Downloaded and verified: $out"
  log "  sha256 $got"
}
