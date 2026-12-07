#!/usr/bin/env bash
# =============================================================================
# select-ksud.sh — Sélection de la source ksud avec GATE UAPI BLOQUANT + pin.
# Remplace le fallback « UAPI inconnue => ✅ compatible » (faux positif).
#
# Env (optionnel) :
#   ROOT_DIR         racine workspace CI (défaut: pwd)
#   KERNEL_DIR       arbre noyau (défaut: auto-détection */drivers/kernelsu)
#   KSU_DRIVER_DIR   checkout KernelSU-Next du driver (2e source pour l'UAPI)
#   KSUD_PIN_SHA     commit/ref ksud imposé (prioritaire sur le fichier pin)
#   KSUD_PIN_FILE    défaut: $ROOT_DIR/config/ksud-pin.txt (1 ligne = SHA/ref)
#   KSUD_REQUIRE_PIN 1 => pas de pin = échec (builds de release)
#   KSUD_TOLERATED   macros ksud-only tolérées (défaut: KSU_IOCTL_CHECK_FASTBOOTD,
#                    ajoutée côté dev le 2026-12-06, ksud gère ENOTTY proprement)
#
# Sorties :
#   output/ksud-uapi-gate.txt  rapport complet (artifact CI)
#   output/ksud-source.env     KSUD_SRC_DIR / KSUD_SHA / KSUD_UAPI / DRIVER_UAPI
#   ksud-src                   lien vers le checkout retenu (compat ancien pipeline)
# Retour : 0 = gate OK ; 1 = aucune source compatible → build interrompu.
# NOTE : clone COMPLET (pas de --depth) : build.rs calcule version_code via
#        `git rev-list --count HEAD` et version_name via `git describe`.
# =============================================================================
set -euo pipefail
export LC_ALL=C

ROOT_DIR="${ROOT_DIR:-$(pwd)}"
OUT_DIR="$ROOT_DIR/output"
mkdir -p "$OUT_DIR"
REPORT="$OUT_DIR/ksud-uapi-gate.txt"
: > "$REPORT"

OFFICIAL_URL="https://github.com/KernelSU-Next/KernelSU-Next.git"
SIDEX15_URL="https://github.com/sidex15/KernelSU-Next.git"
PERSHOOT_URL="https://github.com/pershoot/KernelSU-Next.git"
KSUD_TOLERATED="${KSUD_TOLERATED:-KSU_IOCTL_CHECK_FASTBOOTD}"
KSUD_PIN_FILE="${KSUD_PIN_FILE:-$ROOT_DIR/config/ksud-pin.txt}"
KSUD_REQUIRE_PIN="${KSUD_REQUIRE_PIN:-0}"
KERNEL_DIR="${KERNEL_DIR:-}"
KSU_DRIVER_DIR="${KSU_DRIVER_DIR:-}"
CHOSEN_UAPI=""

log(){ echo "$@" | tee -a "$REPORT"; }
die(){ log "❌ $*"; exit 1; }

# --- Extraction UAPI : accepte #define (legacy) ET static const __u32/u32 (dev)
extract_uapi_version(){
  [ -f "$1" ] || return 0
  sed -nE \
    -e 's/^[[:space:]]*#[[:space:]]*define[[:space:]]+KERNEL_SU_UAPI_VERSION[[:space:]]+([0-9]+).*/\1/p' \
    -e 's/^[[:space:]]*static[[:space:]]+const[[:space:]]+(__u32|u32)[[:space:]]+KERNEL_SU_UAPI_VERSION[[:space:]]*=[[:space:]]*([0-9]+).*/\2/p' \
    "$1" | head -n1
}

# --- Trouve LE supercall.h qui définit la constante (pas les headers internes)
find_uapi_header(){
  local root="$1" f
  [ -n "$root" ] && [ -d "$root" ] || return 0
  if [ -n "$(extract_uapi_version "$root/uapi/supercall.h")" ]; then
    echo "$root/uapi/supercall.h"; return 0
  fi
  while IFS= read -r f; do
    if [ -n "$(extract_uapi_version "$f")" ]; then echo "$f"; return 0; fi
  done < <(find "$root" -name supercall.h -not -path '*/.git/*' 2>/dev/null | sort)
}

# --- Surface protocole normalisée (indépendante du style #define/static const)
norm_surface(){
  sed -E \
    -e 's@/\*.*\*/[[:space:]]*$@@' \
    -e 's/;[[:space:]]*$//' \
    -e 's/^[[:space:]]*static[[:space:]]+const[[:space:]]+(__u32|__u8)[[:space:]]+([A-Za-z0-9_]+)[[:space:]]*=[[:space:]]*/#define \2 /' \
    -e 's/[[:space:]]+/ /g' -e 's/ $//' \
    "$1" \
  | { grep -E '^#define (KSU_IOCTL_|KSU_INSTALL_MAGIC|KSU_GET_INFO_FLAG_|KSU_FEATURE_FLAG_|KSU_MARK_|KSU_UMOUNT_|EVENT_|CHANGE_|GET_SULOG_)' || true; } \
  | sort
}

profile_ver(){
  [ -f "$1" ] || return 0
  sed -nE 's/^#define[[:space:]]+KSU_APP_PROFILE_VER[[:space:]]+([0-9]+).*/\1/p' "$1" | head -n1
}

# --- Gate d'un candidat : version + surface + app_profile. 0 = compatible.
try_candidate(){
  local label="$1" dir="$2" hdr ver pv drv_pv extra bad name line
  hdr="$(find_uapi_header "$dir")"
  if [ -z "$hdr" ]; then log "  [$label] ❌ supercall.h avec KERNEL_SU_UAPI_VERSION introuvable"; return 1; fi
  ver="$(extract_uapi_version "$hdr")"
  if [ "$ver" != "$DRIVER_UAPI" ]; then
    log "  [$label] ❌ UAPI ksud='${ver:-illisible}' ≠ driver=$DRIVER_UAPI ($hdr)"; return 1
  fi
  norm_surface "$DRV_HDR" > "$OUT_DIR/.drv.norm"
  norm_surface "$hdr"     > "$OUT_DIR/.ksud.norm"
  extra="$(comm -13 "$OUT_DIR/.drv.norm" "$OUT_DIR/.ksud.norm" || true)"
  bad=""
  while IFS= read -r line; do
    [ -n "$line" ] || continue
    name="$(echo "$line" | awk '{print $2}')"
    case " $KSUD_TOLERATED " in
      *" $name "*) log "  [$label] ⚠️ delta toléré (ksud-only) : $line" ;;
      *) bad="${bad}    $line"$'\n' ;;
    esac
  done <<< "$extra"
  if [ -n "$bad" ]; then
    log "  [$label] ❌ macros ksud-only NON tolérées (protocole divergent) :"
    printf '%s' "$bad" | tee -a "$REPORT"
    return 1
  fi
  drv_pv="$(profile_ver "$(dirname "$DRV_HDR")/app_profile.h")"
  pv="$(profile_ver "$(dirname "$hdr")/app_profile.h")"
  if [ -z "$drv_pv" ] || [ -z "$pv" ]; then
    log "  [$label] ⚠️ KSU_APP_PROFILE_VER introuvable (driver='$drv_pv' ksud='$pv') — vérifiez uapi/app_profile.h"
  elif [ "$drv_pv" != "$pv" ]; then
    log "  [$label] ❌ app_profile v$pv ≠ driver v$drv_pv"; return 1
  fi
  log "  [$label] ✅ UAPI $ver = driver ; surface protocole OK ; app_profile v${pv:-?}"
  CHOSEN_UAPI="$ver"
  return 0
}

checkout_ref(){
  local dir="$1" ref="$2"
  git -C "$dir" checkout --quiet --detach "$ref" >>"$REPORT" 2>&1 && return 0
  git -C "$dir" fetch --quiet origin "$ref" >>"$REPORT" 2>&1 || return 1
  git -C "$dir" checkout --quiet --detach FETCH_HEAD >>"$REPORT" 2>&1
}

main(){
  log "=== GATE UAPI ksud ↔ driver — $(date -u +%FT%TZ) ==="

  # 1) UAPI du DRIVER (ce qui a été compilé) — fail-closed si introuvable
  if [ -z "$KERNEL_DIR" ]; then
    KERNEL_DIR="$(find "$ROOT_DIR" -maxdepth 5 -type d -path '*/drivers/kernelsu' \
      -not -path '*/ksud-src/*' -not -path '*/output/*' 2>/dev/null \
      | head -n1 | sed 's#/drivers/kernelsu$##')"
  fi
  DRV_HDR=""
  local r
  for r in "$KERNEL_DIR" "$KSU_DRIVER_DIR"; do
    [ -n "$r" ] || continue
    DRV_HDR="$(find_uapi_header "$r")"
    [ -n "$DRV_HDR" ] && break
  done
  [ -n "$DRV_HDR" ] || die "UAPI driver introuvable (KERNEL_DIR='$KERNEL_DIR', KSU_DRIVER_DIR='$KSU_DRIVER_DIR') — impossible de valider ksud."
  DRIVER_UAPI="$(extract_uapi_version "$DRV_HDR")"
  log "driver : $DRV_HDR"
  log "UAPI driver = $DRIVER_UAPI ; tolérés ksud-only : $KSUD_TOLERATED"

  # 2) Pin (reproductibilité) : un pin qui échoue = arrêt, JAMAIS de fallback
  local PIN="${KSUD_PIN_SHA:-}"
  if [ -z "$PIN" ] && [ -f "$KSUD_PIN_FILE" ]; then
    PIN="$(head -n1 "$KSUD_PIN_FILE" | tr -d '[:space:]')"
  fi
  local -a CANDIDATES
  if [ -n "$PIN" ]; then
    log "pin ksud : $PIN (échec du pin = échec du build)"
    CANDIDATES=("official@pin|$OFFICIAL_URL|$PIN")
  else
    [ "$KSUD_REQUIRE_PIN" != "1" ] || die "KSUD_REQUIRE_PIN=1 mais aucun pin (config/ksud-pin.txt ou KSUD_PIN_SHA)."
    log "⚠️ aucun pin ksud — HEAD flottant ; épinglez le SHA retenu après ce run."
    CANDIDATES=(
      "official@dev|$OFFICIAL_URL|dev"
      "official@v3.4.2|$OFFICIAL_URL|v3.4.2"
      "sidex15@next-susfs|$SIDEX15_URL|next-susfs"
      "pershoot@dev-susfs|$PERSHOOT_URL|dev-susfs"
    )
  fi

  # 3) Candidat 0 : le checkout du driver lui-même (alignement parfait si ksud y est)
  local SRC="" LABEL="" cand label url ref dir i=0
  declare -A CLONED
  if [ -n "$KSU_DRIVER_DIR" ] && [ -d "$KSU_DRIVER_DIR/userspace/ksud" ]; then
    if try_candidate "driver-checkout" "$KSU_DRIVER_DIR"; then
      SRC="$KSU_DRIVER_DIR"; LABEL="driver-checkout (même commit que le driver)"
    fi
  fi

  # 4) Candidats distants
  for cand in "${CANDIDATES[@]}"; do
    [ -z "$SRC" ] || break
    IFS='|' read -r label url ref <<< "$cand"
    dir="${CLONED[$url]:-}"
    if [ -z "$dir" ]; then
      i=$((i+1)); dir="$ROOT_DIR/ksud-cand-$i"
      rm -rf "$dir"
      if ! git clone --quiet "$url" "$dir" >>"$REPORT" 2>&1; then
        log "  [$label] ❌ clone impossible ($url)"; continue
      fi
      CLONED[$url]="$dir"
    fi
    if ! checkout_ref "$dir" "$ref"; then
      log "  [$label] ❌ ref '$ref' introuvable"; continue
    fi
    if [ ! -d "$dir/userspace/ksud" ]; then
      log "  [$label] ❌ userspace/ksud absent à $ref"; continue
    fi
    if try_candidate "$label" "$dir"; then SRC="$dir"; LABEL="$label"; fi
  done

  [ -n "$SRC" ] || die "AUCUNE source ksud compatible avec le driver (UAPI $DRIVER_UAPI) — build interrompu (fail-closed)."

  # 5) Rapport + env + compat ancien pipeline
  local SHA; SHA="$(git -C "$SRC" rev-parse HEAD)"
  log "=== RÉSULTAT ==="
  log "source : $LABEL"
  git -C "$SRC" log -1 --format='commit : %H %cI %s' | tee -a "$REPORT"
  log "UAPI   : ksud=$CHOSEN_UAPI = driver=$DRIVER_UAPI ✅ (vérifiée, pas supposée)"
  cat > "$OUT_DIR/ksud-source.env" <<EOF
export KSUD_SRC_DIR="$SRC"
export KSUD_SHA="$SHA"
export KSUD_UAPI="$CHOSEN_UAPI"
export DRIVER_UAPI="$DRIVER_UAPI"
EOF
  if [ ! -e "$ROOT_DIR/ksud-src" ] || [ -L "$ROOT_DIR/ksud-src" ]; then
    ln -sfn "$SRC" "$ROOT_DIR/ksud-src"
  fi
  if [ -z "$PIN" ]; then
    log "📌 pour figer : mkdir -p config && echo $SHA > config/ksud-pin.txt && git add config/ksud-pin.txt"
  fi
  local d
  for d in "$ROOT_DIR"/ksud-cand-*; do
    [ "$d" = "$SRC" ] || rm -rf "$d"
  done
  log "env : $OUT_DIR/ksud-source.env (à sourcer avant le build ksud)"
  log "=== FIN ==="
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then main "$@"; fi
