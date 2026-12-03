#!/usr/bin/env bash
# vgpu_pf_patch_fleet.sh (v2, API only)
# Finds vGPU hosts that need the August 2026 "Patch vGPU pf9-ostackhost-neutron Config" step
# and runs the official ubuntu22_vgpu_configure.sh for each of them.
#
# Run only after the DU and the target hosts are upgraded to 2026.8.
#
# Per host (resmgr API + Placement, no SSH):
#   PF            = gpu_info entry with is_virtualfunction == true
#                   fallback 1: only PFs listed, count == total_gpu_count, all end in :00.0
#                   fallback 2: cards listed but none flagged -> bus of the Placement vGPU RPs,
#                               must be a card listed in gpu_info and carry max_instances RPs per card
#   mdev_config   = resmgr pf9-ostackhost-neutron role
#   vGPU RPs      = Placement providers named <hostname>_pci_*
#
#   PATCH    mdev_config set, no pf_address, one profile, PF found
#   SKIP     already PF-aware, or no profile assigned and 0 vGPU RPs
#   STOP     vGPU RPs exist but mdev_config is empty (configured outside resmgr)
#   MANUAL   anything the official script cannot express or the data does not support
#
# Usage:
#   export AUTH_TOKEN=$(openstack token issue -f value -c id)
#   ./vgpu_pf_patch_fleet.sh <du-fqdn> [--hosts <uuid,uuid,...>] [--apply] [--orig <path>]
#
#   default    dry run over every host with pf9-ostackhost-neutron
#   --hosts    limit to these host UUIDs
#   --apply    run the official script for every PATCH host
#   --orig     path to ubuntu22_vgpu_configure.sh (default: next to this script)
#   --no-placement  continue if Placement cannot be queried (STOP detection off)
#
# Requires: curl, jq, openstack CLI authenticated to the region (for Placement).
set -euo pipefail

usage() { sed -n '2,33p' "$0"; exit 1; }
FQDN="${1:-}"; [[ -z "$FQDN" || "$FQDN" == -* ]] && usage; shift
APPLY=0; NOPL=0; HOSTS=""; ORIG="$(cd "$(dirname "$0")" && pwd)/ubuntu22_vgpu_configure.sh"
while [[ $# -gt 0 ]]; do
  case "$1" in
    --apply) APPLY=1 ;;
    --hosts) HOSTS="$2"; shift ;;
    --orig)  ORIG="$2"; shift ;;
    --no-placement) NOPL=1 ;;
    *) usage ;;
  esac; shift
done
: "${AUTH_TOKEN:?export AUTH_TOKEN first}"
[[ $APPLY -eq 1 && ! -x "$ORIG" ]] && { echo "official script not found or not executable: $ORIG"; exit 1; }

API="https://${FQDN}/resmgr/v1"; ROLE="pf9-ostackhost-neutron"
OUT="vgpu_pf_patch_${FQDN}_$(date +%Y%m%d-%H%M%S)"; mkdir -p "$OUT"
REPORT="$OUT/report.tsv"; printf 'host_id\thostname\tmodel\tpf\tmdev_config\tvgpu_rps\taction\tdetail\n' > "$REPORT"
api() { curl -sk -H "X-Auth-Token: $AUTH_TOKEN" "$@"; }

# Hosts
ALL=$(api "$API/hosts")
jq -e 'type=="array"' >/dev/null 2>&1 <<<"$ALL" || { echo "resmgr /hosts did not return a list (token/FQDN?)"; echo "$ALL" | head -5; exit 1; }
SEL=$(jq -c --arg r "$ROLE" --arg hs "$HOSTS" '
  ($hs | split(",") | map(select(length>0))) as $want
  | [.[] | select((.roles // []) | index($r))
         | select(($want|length)==0 or (.id as $i | $want | index($i)))
         | { id, hn: .info.hostname,
             model: ([.extensions.gpu_info.data.gpu_pci[]?.Model] | unique | join("/")),
             gpu_count: (.info.gpu_info.total_gpu_count // null),
             pci: [.extensions.gpu_info.data.gpu_pci[]? | {a: .pcd_bus_id, vf: .is_virtualfunction}] }
         | ([.pci[] | select(.vf==true) | .a]) as $t
         | ([.pci[] | select(.vf!=true) | .a]) as $f
         | if ($t|length) > 0 then . + {pfs: $t, pfsrc: "flag=true (VFs listed)"}
           elif ($f|length) > 0 and ($f|length) == (.gpu_count // -1) and all($f[]; endswith(":00.0"))
             then . + {pfs: $f, pfsrc: "only PFs listed"}
           else . + {pfs: [], pfsrc: "undetermined"} end
         | .pci_all = [.pci[].a]
         | del(.pci)]' <<<"$ALL")
echo "Hosts with $ROLE: $(jq length <<<"$SEL")"

# Placement (one call); must belong to this region
echo "openstack CLI: ${OS_AUTH_URL:-<OS_AUTH_URL not set>}"
if openstack --os-placement-api-version 1.14 resource provider list -f json > "$OUT/placement_rps.json" 2>"$OUT/placement.err"; then
  PLACEMENT=1
else
  if [[ $NOPL -eq 0 ]]; then
    echo "Placement query failed: $(head -1 "$OUT/placement.err")"
    echo "Fix the openstack CLI auth for this region, or rerun with --no-placement (STOP detection off)."
    exit 1
  fi
  PLACEMENT=0; echo "WARN: Placement not checked (--no-placement). Hosts configured outside resmgr will not be detected."
fi

if [[ $PLACEMENT -eq 1 ]]; then
  seen=$(jq -n --slurpfile rp "$OUT/placement_rps.json" --argjson sel "$SEL" '[$sel[].hn] as $h | [$rp[0][].name] as $n | [$h[] | select(. as $x | $n | index($x))] | length')
  if [[ $(jq length <<<"$SEL") -gt 0 && "$seen" -eq 0 ]]; then
    echo "Placement has none of this region's hosts. The openstack CLI points at another region."
    echo "Set OS_* for $FQDN (OS_AUTH_URL above) and rerun."
    exit 1
  fi
fi

rep() { # id hn model pf mc rps action detail
  printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "$@" >> "$REPORT"
}

PLAN="$OUT/patch_hosts.tsv"; : > "$PLAN"
while read -r h; do
  id=$(jq -r .id <<<"$h"); hn=$(jq -r .hn <<<"$h"); model=$(jq -r .model <<<"$h")
  pfs=$(jq -r '.pfs | join(",")' <<<"$h"); npf=$(jq '.pfs | length' <<<"$h"); gc=$(jq -r '.gpu_count // "?"' <<<"$h"); pfsrc=$(jq -r .pfsrc <<<"$h")

  role=$(api "$API/hosts/$id/roles/$ROLE"); echo "$role" > "$OUT/${hn}.before.json"
  if [[ $PLACEMENT -eq 1 ]]; then
    rps=$(jq --arg h "$hn" '[.[] | select((.name|startswith($h)) and (.name|test("_pci_")))] | length' "$OUT/placement_rps.json")
  else rps="n/a"; fi

  raw=$(jq -c '.mdev_config' <<<"$role")
  cfg=$(jq -c '.mdev_config | if type=="string" then (if .=="" then [] else fromjson end) elif .==null then [] else . end' <<<"$role" 2>/dev/null || echo '"BAD"')
  if [[ "$cfg" == '"BAD"' ]]; then rep "$id" "$hn" "$model" "$pfs" "$raw" "$rps" MANUAL "mdev_config is not valid JSON"; continue; fi
  if ! jq -e 'type=="array" and all(.[]; type=="object")' >/dev/null <<<"$cfg"; then
    rep "$id" "$hn" "$model" "$pfs" "$raw" "$rps" MANUAL "mdev_config is $(jq -r 'type' <<<"$cfg"), not a list of objects; official script cannot parse it"; continue
  fi
  ncfg=$(jq length <<<"$cfg"); mc=$(jq -c . <<<"$cfg")

  # not a GPU host at all
  [[ $npf -eq 0 && $ncfg -eq 0 ]] && continue

  emt=$(jq -r '.enabled_mdev_types // "" | if type=="array" then join(",") else tostring end' <<<"$role")
  if [[ $ncfg -eq 0 && -n "$emt" ]]; then
    rep "$id" "$hn" "$model" "$pfs" "[] (enabled_mdev_types=$emt)" "$rps" MANUAL "legacy config: profile only in enabled_mdev_types, no mdev_config; official script cannot patch"
    continue
  fi
  if [[ $ncfg -eq 0 ]]; then
    if [[ "$rps" == "n/a" ]]; then rep "$id" "$hn" "$model" "$pfs" "[]" "$rps" SKIP "no vGPU profile in resmgr (Placement not checked)"
    elif [[ $rps -gt 0 ]]; then    rep "$id" "$hn" "$model" "$pfs" "[]" "$rps" STOP "vGPU RPs exist but mdev_config empty: configured outside resmgr"
    else                           rep "$id" "$hn" "$model" "$pfs" "[]" "$rps" SKIP "no vGPU profile assigned"; fi
    continue
  fi
  if jq -e 'all(.[]; has("pf_address"))' >/dev/null <<<"$cfg"; then rep "$id" "$hn" "$model" "$pfs" "$mc" "$rps" SKIP "already PF-aware"; continue; fi
  if jq -e 'any(.[]; has("pf_address"))' >/dev/null <<<"$cfg"; then rep "$id" "$hn" "$model" "$pfs" "$mc" "$rps" MANUAL "some entries have pf_address, some do not"; continue; fi
  # Fallback: gpu_info lists the cards but flags none of them (and total_gpu_count can be wrong).
  # Take the PF from the bus in the Placement vGPU RP names (<hostname>_pci_<dom>_<bus>_<dev>_<fn>),
  # and accept it only if that address is also one of the cards listed in gpu_info.
  ppf="[]"
  if [[ $npf -eq 0 && $PLACEMENT -eq 1 ]]; then
    ppf=$(jq -c --arg p "${hn}_pci_" '[.[].name | select(startswith($p)) | ltrimstr($p) | split("_") | select(length==4)
            | "\(.[0]):\(.[1]):00.0"] | group_by(.) | map({pf: .[0], n: length})' "$OUT/placement_rps.json")
    if [[ $(jq length <<<"$ppf") -gt 0 ]] && jq -e --argjson l "$(jq -c '.pci_all' <<<"$h")" 'all(.[]; .pf as $p | $l | index($p))' >/dev/null <<<"$ppf"; then
      pfs=$(jq -r 'map(.pf) | join(",")' <<<"$ppf"); npf=$(jq length <<<"$ppf")
      pfsrc="Placement RP bus ($(jq -r 'map("\(.pf)=\(.n) RPs") | join(", ")' <<<"$ppf")), gpu_info unflagged"
    elif [[ $(jq length <<<"$ppf") -gt 0 ]]; then
      pfsrc="$pfsrc; Placement RP bus $(jq -r 'map(.pf) | join(",")' <<<"$ppf") not among gpu_info cards"
    fi
  fi
  if [[ $npf -eq 0 ]]; then rep "$id" "$hn" "$model" "-" "$mc" "$rps" MANUAL "PF not determinable from gpu_info or Placement ($pfsrc)"; continue; fi
  # total_gpu_count is not trusted when the PF came from Placement (it was wrong on the hosts this fallback is for)
  if [[ "$pfsrc" != Placement* && "$gc" != "?" && "$gc" != "$npf" ]]; then rep "$id" "$hn" "$model" "$pfs" "$mc" "$rps" MANUAL "PF count $npf != total_gpu_count $gc"; continue; fi
  if [[ $(jq '[.[].name] | unique | length' <<<"$cfg") -ne 1 ]]; then rep "$id" "$hn" "$model" "$pfs" "$mc" "$rps" MANUAL "more than one profile, official script uses only the first"; continue; fi
  if [[ "$rps" != "n/a" && $rps -eq 0 ]]; then rep "$id" "$hn" "$model" "$pfs" "$mc" "$rps" MANUAL "mdev_config set but 0 vGPU RPs in Placement"; continue; fi

  name=$(jq -r '.[0].name' <<<"$cfg"); max=$(jq -r '.[0].max_instances' <<<"$cfg")
  # Placement-derived PF: every card must carry exactly max_instances vGPU RPs
  if [[ "$pfsrc" == Placement* ]] && ! jq -e --arg m "$max" 'all(.[]; (.n|tostring) == $m)' >/dev/null <<<"$ppf"; then
    rep "$id" "$hn" "$model" "$pfs" "$mc" "$rps" MANUAL "RPs per card ($(jq -r 'map("\(.pf)=\(.n)") | join(",")' <<<"$ppf")) != max_instances $max"; continue
  fi
  jq -n --arg n "$name" --arg m "$max" --arg p "$pfs" '[$p | split(",")[] | {name:$n, max_instances:$m, pf_address:.}]' > "$OUT/${hn}.proposed.json"
  rep "$id" "$hn" "$model" "$pfs" "$mc" "$rps" PATCH "pf from $pfsrc -> $(jq -c . "$OUT/${hn}.proposed.json")"
  printf '%s\t%s\t%s\n' "$id" "$hn" "$pfs" >> "$PLAN"
done < <(jq -c '.[]' <<<"$SEL")

# Summary
echo
awk -F'\t' 'NR>1{printf "%-8s %-36s %-26s %-6s %s\n", $7, $2, $4, $6, $3}' "$REPORT" | sort | \
  awk 'BEGIN{printf "%-8s %-36s %-26s %-6s %s\n","ACTION","HOST","PF","RPS","MODEL"} {print}'
echo
echo "Summary: $(awk -F'\t' 'NR>1{print $7}' "$REPORT" | sort | uniq -c | awk '{printf "%s=%s ", $2, $1}')"
awk -F'\t' 'NR>1 && ($7=="STOP" || $7=="MANUAL"){print "  " $7 " " $2 ": " $8}' "$REPORT"
echo "Report: $REPORT"

N=$(grep -c . "$PLAN" || true)
[[ $N -eq 0 ]] && { echo "No hosts to patch."; exit 0; }

if [[ $APPLY -eq 0 ]]; then
  echo; echo "Dry run. Commands --apply would run:"
  while IFS=$'\t' read -r id hn pfs; do
    echo "  ./ubuntu22_vgpu_configure.sh $FQDN \"\$AUTH_TOKEN\" $id \"$pfs\"    # $hn"
  done < "$PLAN"
  exit 0
fi

echo; echo "Applying to $N host(s) with $ORIG"
while IFS=$'\t' read -r id hn pfs; do
  if echo yes | "$ORIG" "$FQDN" "$AUTH_TOKEN" "$id" "$pfs" > "$OUT/${hn}.patch.log" 2>&1; then
    after=$(api "$API/hosts/$id/roles/$ROLE"); echo "$after" > "$OUT/${hn}.after.json"
    got=$(jq -c '.mdev_config | if type=="string" then fromjson else . end' <<<"$after")
    want=$(jq -c . "$OUT/${hn}.proposed.json")
    if [[ "$(jq -S . <<<"$got")" == "$(jq -S . <<<"$want")" ]]; then
      echo "  PATCHED $hn  $got"
    else
      echo "  CHECK   $hn  after: $got  expected: $want"
    fi
  else
    echo "  FAILED  $hn  see $OUT/${hn}.patch.log"
  fi
done < "$PLAN"
echo "Logs and before/after JSON: $OUT/"
