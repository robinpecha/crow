#!/bin/sh
# Temperatures of a server for the Crow plugin "temperatures", in tiers — reads whatever the
# server offers and says what to install for more:
#   1. /sys/class/hwmon without root: CPU, NVMe, GPU, board chips; SATA disks when the
#      drivetemp module is loaded (thermal_zone when there is no hwmon at all)
#   2. nvidia-smi when present, with the card's own slowdown and shutdown limits
#   3. smartctl through `sudo -n` for the disks not covered yet (SATA, SAS), and the SMART
#      details of every disk (lifetime max, minutes over the NVMe limits), with
#      `-n standby` so a sleeping disk is never spun up
# Leaves out readings that can't be real (0 °C and below, 127 °C and above: unconnected inputs)
# and repeats: a board chip's copy of the CPU (TSI, SMBUS master) when the CPU has its own
# sensor; a board input that hasn't moved for 12 h; the other NVMe sensors (when 3 °C or more apart)
# and the cores of an Intel CPU go into the details of the main one.
# Keeps 24 h of samples in ~/.cache/crow-temperatures/history-<part> (one per sensor per 4 min)
# for the sparkline, the 24 h range and the graphs. Nothing is installed on the server.
# Usage: temps.sh table|status|hints|graph [warn °C] [bad °C] [kinds shown, e.g. CPU,NVMe]
#        [part: system|gpu|ssd|hdd|all] [hidden: device/sensor,…] [graphs per row]
export LC_ALL=C   # a decimal point whatever the locale (mawk follows LC_NUMERIC)
mode="${1:-table}"; warn="${2:-80}"; bad="${3:-90}"; show="${4:-}"; part="${5:-all}"; hide="${6:-}"; cols="${7:-2}"
case "$hide" in none|-) hide="" ;; esac   # Crow passes no empty setting, so "none" stands for it
[ "$mode" = status ] || [ "$mode" = hints ] && part=all
cache="${XDG_CACHE_HOME:-$HOME/.cache}/crow-temperatures"

milli() { # milli <file> — its value in thousandths of °C, or nothing
    [ -r "$1" ] && v=$(cat "$1" 2>/dev/null) && case "$v" in ''|*[!0-9-]*) ;; *) echo "$v" ;; esac
}

kind_of() { # kind_of <hwmon name>
    case "$1" in
        k10temp|coretemp|zenpower|cpu_thermal|cpu*) echo CPU ;;
        nvme) echo NVMe ;;
        amdgpu|radeon|nouveau|i915|xe) echo GPU ;;
        iwlwifi*|ath*|mt7*|rtw*) echo Wi-Fi ;;
        nct*|it87*|it8*|f71*|w83*|asus*|acpitz|pch_*|thinkpad|dell_smm|gigabyte*|nzxt*) echo Board ;;
        *) echo Other ;;
    esac
}

disk_kind() { # disk_kind <sdX> — HDD when it spins, SSD when not
    [ "$(cat "/sys/block/$1/queue/rotational" 2>/dev/null)" = 0 ] && echo SSD || echo HDD
}

smart_disks() { # smartctl via sudo -n: a reading for disks hwmon doesn't cover, details for all
    todo=""; all=""
    for b in $(lsblk -d -n -o NAME,TYPE,TRAN 2>/dev/null | awk '$2 == "disk" && $3 ~ /^(sata|sas|ata|scsi)$/ {print $1}'); do
        all="$all $b"
        case "$covered" in *" $b "*) ;; *) todo="$todo $b" ;; esac
    done
    for c in /sys/class/nvme/nvme*; do [ -e "$c" ] && all="$all $(basename "$c")"; done
    [ -n "$all" ] || return 0
    if ! command -v smartctl >/dev/null 2>&1; then echo "#nosmart|$todo|$all"; return 0; fi
    if ! sudo -n smartctl --version >/dev/null 2>&1; then echo "#nosudo|$todo|$all"; return 0; fi
    for b in $all; do   # "disk|model|current|trip|standby|details|over-warning min|over-critical min|kind"
        case "$b" in nvme*) k=NVMe ;; *) k=$(disk_kind "$b") ;; esac
        out=$(sudo -n smartctl -n standby -i -A -l scttemp -j "/dev/$b" 2>/dev/null)
        case "$out" in *STANDBY*) case "$todo" in *" $b"*) printf '%s|||standby||||%s\n' "$b" "$k" ;; esac; continue ;; esac
        echo "$out" | awk -v b="$b" -v k="$k" -v need="$(case "$todo " in *" $b "*) echo 1 ;; esac)" '
            /"model_name"|"scsi_model_name"/ && m == "" { m = $0; sub(/^[^:]*: *"/, "", m); sub(/",*$/, "", m) }
            /"temperature": *\{/ { in_t = 1; next }
            in_t && /\}/ { in_t = 0 }
            in_t && /"current"/ && c == "" { c = $2 + 0 }
            in_t && /"drive_trip"|"op_limit_max"/ && t == "" { t = $2 + 0 }
            in_t && /"lifetime_max"/ && lm == "" { lm = $2 + 0 }
            in_t && /"power_cycle_max"/ && pm == "" { pm = $2 + 0 }
            /"warning_temp_time"/ { wt = $2 + 0; nv = 1 }
            /"critical_comp_time"/ { ct = $2 + 0; nv = 1 }
            END {
                d = ""
                if (lm != "") d = "lifetime max " lm " °C"
                if (pm != "") d = d (d == "" ? "" : " · ") "since power-on " pm " °C"
                printf "%s|%s|%s|%s||%s|%s|%s|%s\n", b, m, (need ? c : ""), t, d, (nv ? wt + 0 : ""), (nv ? ct + 0 : ""), k }'
    done
}

sensors() { # lines: kind|device|sensor|milli|max|crit|details, plus "#…" lines
    covered=" "; board=no; cpu=no
    for n in /sys/class/hwmon/hwmon*/name; do
        case "$(cat "$n" 2>/dev/null)" in k10temp|coretemp|zenpower) cpu=yes ;; esac
    done
    for d in /sys/class/hwmon/hwmon*; do
        [ -d "$d" ] || continue
        chip=$(cat "$d/name" 2>/dev/null || basename "$d"); kind=$(kind_of "$chip"); dev=$chip
        case "$chip" in
            nvme)
                c=$(basename "$(readlink -f "$d/device" 2>/dev/null)")
                dev="$c $(sed 's/ *$//' "/sys/class/nvme/$c/model" 2>/dev/null)"
                for b in /sys/class/nvme/"$c"/nvme*n*; do [ -e "$b" ] && covered="$covered$(basename "$b") "; done ;;
            drivetemp)
                b=$(ls "$d/device/block" 2>/dev/null | head -1); kind=$(disk_kind "$b")
                dev="$b $(sed 's/ *$//' "/sys/block/$b/device/model" 2>/dev/null)"
                covered="$covered$b " ;;
        esac
        [ "$kind" = Board ] && board=yes
        main=""; extra=""; cores=""; first=""
        for t in "$d"/temp*_input; do
            [ -r "$t" ] || continue
            p=${t%_input}; v=$(milli "$t"); [ -n "$v" ] || continue
            [ "$v" -le 0 ] || [ "$v" -ge 127000 ] && continue   # unconnected input, not a reading
            l=$(cat "${p}_label" 2>/dev/null || basename "$p"); [ "$chip" = drivetemp ] && l=Drive
            case "$kind:$l" in Board:TSI*|Board:SMBUSMASTER*) [ "$cpu" = yes ] && continue ;; esac   # the CPU again
            line="$kind|$dev|$l|$v|$(milli "${p}_max")|$(milli "${p}_crit")|"
            case "$chip:$l" in
                nvme:Composite) main=$line ;;
                nvme:*) [ -z "$main" ] && [ -z "$extra" ] && first=$line; extra="$extra$l $v;" ;;
                coretemp:Core*) cores="$cores $v" ;;
                coretemp:*) main=$line ;;
                *) echo "$line" ;;
            esac
        done
        case "$chip" in
            nvme)   # other sensors of the drive only where they differ from the main one
                [ -n "$main" ] || main=${first:-}
                [ -n "$main" ] || continue
                mv=$(echo "$main" | cut -d'|' -f4)
                det=$(echo "$extra" | tr ';' '\n' | awk -v m="$mv" -v ml="$(echo "$main" | cut -d'|' -f3)" '
                    NF { v = $NF; $NF = ""; sub(/ $/, ""); if ($0 != ml && (v - m >= 3000 || m - v >= 3000)) printf "%s%s %.0f °C", (n++ ? " · " : ""), $0, v / 1000 }')
                echo "$main$det" ;;
            coretemp)
                if [ -n "$cores" ]; then
                    det=$(echo "$cores" | awk '{ lo = hi = $1; for (i = 2; i <= NF; i++) { if ($i < lo) lo = $i; if ($i > hi) hi = $i } printf "%d cores %.0f–%.0f °C", NF, lo / 1000, hi / 1000 }')
                    if [ -n "$main" ]; then echo "$main$det"
                    else for v in $cores; do echo "CPU|$dev|Core|$v|||"; done; fi
                elif [ -n "$main" ]; then echo "$main"; fi ;;
        esac
    done
    [ "$board" = yes ] && echo "#board"
    if ! ls /sys/class/hwmon/hwmon*/temp*_input >/dev/null 2>&1; then
        for z in /sys/class/thermal/thermal_zone*; do
            v=$(milli "$z/temp"); [ -n "$v" ] || continue
            [ "$v" -le 0 ] || [ "$v" -ge 127000 ] && continue
            echo "Other|$(cat "$z/type" 2>/dev/null)|$(basename "$z")|$v|||"
        done
    fi
    if { [ "$part" = all ] || [ "$part" = gpu ]; } && command -v nvidia-smi >/dev/null 2>&1; then
        # max = max operating, crit = the power-off limit
        nvidia-smi -q -d TEMPERATURE 2>/dev/null | awk -F: '
            /^GPU / { g++ }
            /GPU Max Operating Temp/ { mo[g] = $2 + 0 } /GPU Slowdown Temp/ { sl[g] = $2 + 0 } /GPU Shu[t]down Temp/ { sh[g] = $2 + 0 }
            END { for (i = 1; i <= g; i++) printf "%d|%s|%s|%s\n", i - 1, mo[i] ? mo[i] * 1000 : "", sh[i] ? sh[i] * 1000 : "", sl[i] ? "slows down from " sl[i] " °C" : "" }' > "${tmpd}/nvlim" 2>/dev/null
        nvidia-smi --query-gpu=index,name,temperature.gpu --format=csv,noheader,nounits 2>/dev/null |
            while IFS=, read -r i n v; do
                v=$(echo "$v" | tr -d ' '); case "$v" in ''|*[!0-9]*) continue ;; esac
                l=$(grep "^$i|" "${tmpd}/nvlim" 2>/dev/null | cut -d'|' -f2-)
                echo "GPU|nvidia$i $(echo "$n" | sed 's/^ *//')|GPU|${v}000|${l:-||}"
            done
    fi
    case "$part" in all|ssd|hdd) ;; *) return 0 ;; esac
    smart_disks 2>/dev/null | awk -F'|' '
        /^#/ { print; next }
        $5 == "standby" { print $9 "|" $1 "|Drive|standby|||"; next }
        $3 != "" { print $9 "|" $1 " " $2 "|Drive|" $3 "000||" ($4 == "" ? "" : $4 "000") "|" $6; next }
        { print "#x|" $1 "|" $6 "|" $7 "|" $8 "|" $9 }'
}

tmpd=$(mktemp -d 2>/dev/null || echo /tmp); trap 'rm -rf "$tmpd"' EXIT
raw=$(sensors)

if [ "$mode" = hints ]; then
    virt=$(systemd-detect-virt 2>/dev/null); [ -n "$virt" ] || virt=none
    {
        l=$(echo "$raw" | sed -n 's/^#nosmart|\([^|]*\)|.*/\1/p' | sed 's/^ *//')
        [ -n "$l" ] && printf '%s\t%s\n' "Disks without temperature: $l" "Add the smartmontools package, then allow passwordless sudo for smartctl for $(id -un)"
        l=$(echo "$raw" | sed -n 's/^#nosudo|\([^|]*\)|.*/\1/p' | sed 's/^ *//')
        [ -n "$l" ] && printf '%s\t%s\n' "Disks without temperature: $l" "Allow passwordless sudo for smartctl, e.g. /etc/sudoers.d/crow-smartctl: $(id -un) ALL=(root) NOPASSWD: /usr/sbin/smartctl"
        if echo "$raw" | grep -q '^#no\(smart\|sudo\)||'; then
            printf '%s\t%s\n' "SMART details of disks" "Lifetime max and minutes over the NVMe limits need smartmontools and passwordless sudo for smartctl ($(id -un) ALL=(root) NOPASSWD: /usr/sbin/smartctl)"
        fi
        if [ "$virt" = none ] && [ ! -d /sys/module/drivetemp ] && lsblk -d -n -o TRAN 2>/dev/null | grep -qx sata \
            && find "/lib/modules/$(uname -r)" -name 'drivetemp.ko*' 2>/dev/null | grep -q .; then
            printf '%s\t%s\n' "SATA disks without root" "Load the drivetemp kernel module as root and add it to /etc/modules-load.d to keep it after reboot"
        fi
        if [ "$virt" != none ]; then
            printf '%s\t%s\n' "Virtual machine ($virt)" "The host's sensors are not visible from inside a VM"
        elif ! echo "$raw" | grep -qx '#board'; then
            if command -v sensors-detect >/dev/null 2>&1; then
                printf '%s\t%s\n' "Motherboard sensors" "Not loaded: run sensors-detect --auto as root and load the module it names"
            else
                printf '%s\t%s\n' "Motherboard sensors" "Not loaded: add the lm-sensors package, run sensors-detect --auto as root and load the module it names"
            fi
        fi
    } | awk -F'\t' 'BEGIN { printf "{" }
        { gsub(/"/, "\\\"", $1); gsub(/"/, "\\\"", $2); printf "%s\"%s\":\"%s\"", (n++ ? "," : ""), $1, $2 }
        END { if (!n) printf "\"All sources\":\"in use\""; print "}" }'
    exit 0
fi

mkdir -p "$cache" 2>/dev/null
hfiles=""; for f in "$cache"/history "$cache"/history-*; do [ -f "$f" ] && hfiles="$hfiles $f"; done
order="CPU Board Wi-Fi Other GPU NVMe SSD HDD"
{ echo "$raw" | grep '^#x|'; echo "$raw" | grep -v '^#' | awk -F'|' -v o="$order" '{ print index(o, $1) "|" $0 }' | sort -s -t'|' -k1,1n | cut -d'|' -f2-; } |
    awk -F'|' -v mode="$mode" -v W="$warn" -v B="$bad" -v show="$show" -v part="$part" -v hide="$hide" -v cols="$cols" \
        -v now="$(date +%s)" -v cache="$cache" -v hfiles="$hfiles" '
function lim(m) { return (m == "" || m + 0 <= 0 || m + 0 > 150000) ? "" : m / 1000 }
function esc(s) { gsub(/\\/, "\\\\", s); gsub(/"/, "\\\"", s); return s }
function grp(k) { return (k == "GPU") ? "gpu" : (k == "NVMe" || k == "SSD") ? "ssd" : (k == "HDD") ? "hdd" : "system" }
function state(t, mx, kr) {
    if ((kr != "" && t >= kr) || t >= B) return "bad"
    if ((mx != "" && t >= mx) || t >= W) return "warn"
    return "ok"
}
function sample(k, v, g) { if (now - last[k] >= 240) { nh++; ht[nh] = now; hk[nh] = k; hv[nh] = v; hg[nh] = g; added = 1; last[k] = now } }
function first_of(k,   j, f, fv) { f = now + 1; fv = ""; for (j = 1; j <= nh; j++) if (hk[j] == k && ht[j] < f) { f = ht[j]; fv = hv[j] } return fv }
function flat(k, v,   j, f) {   # a board input that never moved in 12 h or more: not connected
    f = now; for (j = 1; j <= nh; j++) if (hk[j] == k) { if (hv[j] + 0 != v) return 0; if (ht[j] < f) f = ht[j] }
    return now - f >= 43200
}
function rep(s, n,   r) { r = ""; while (n-- > 0) r = r s; return r }
function ulen(s,   t) { t = s; return length(s) - gsub(/[\200-\277]/, "", t) }   # characters, not bytes
function cut(s, n,   o, i, c, ch) {
    if (ulen(s) <= n) return s
    o = ""; c = 0
    for (i = 1; i <= length(s); i++) { ch = substr(s, i, 1); if (ch !~ /[\200-\277]/ && ++c > n - 1) break; o = o ch }
    return o "…"
}
function padr(s, n) { s = cut(s, n); return s rep(" ", n - ulen(s)) }
function graph(i,   k, j, b, lo, hi, v, base, span, top, r, line, lv, x, lab, lr, name, right, info, g) {
    split("", b); lo = ""; hi = ""   # GC columns of 30 min, each the max of its samples
    for (j = 1; j <= nh; j++) if (hk[j] == key[i] && now - ht[j] <= 86400) {
        k = GC - 1 - int((now - ht[j]) / 1800); if (k < 0) k = 0
        v = hv[j] + 0; if (!(k in b) || v > b[k]) b[k] = v
        if (lo == "" || v < lo) lo = v; if (hi == "" || v > hi) hi = v
    }
    if (st[i] != "standby") { v = temp[i]; if (!((GC - 1) in b) || v > b[GC - 1]) b[GC - 1] = v; if (lo == "" || v < lo) lo = v; if (hi == "" || v > hi) hi = v }
    g = ++nb; nl[g] = 0
    right = (st[i] == "standby") ? "standby" : sprintf("%.1f °C", temp[i]) (st[i] == "bad" ? " CRIT" : st[i] == "warn" ? " WARN" : "")
    name = dev[i] ((sen[i] == "Drive" || sen[i] == "Composite" || sen[i] == "GPU") ? "" : " " sen[i])
    name = cut(name, BW - 9 - ulen(right))
    bl[g, ++nl[g]] = "╭─ " name " " rep("─", BW - 8 - ulen(right) - ulen(name)) " " right " ─╮"
    info = (lo == "") ? "" : sprintf("24 h %.0f–%.0f °C · ", lo, hi)
    info = info ((mx[i] != "" || kr[i] != "") ? "high " (mx[i] != "" ? sprintf("%.0f", mx[i]) : "–") " · crit " (kr[i] != "" ? sprintf("%.0f", kr[i]) : "–") " °C" : sprintf("limits %d / %d °C (settings)", W, B))
    bl[g, ++nl[g]] = "│ " padr(info, CW - 1) "│"
    bl[g, ++nl[g]] = "│ " padr(det[i], CW - 1) "│"; if (det[i] != "") anydet = 1   # line 3: left out when no box has details
    if (lo != "") {
        base = int(lo) - 1; span = hi + 1 - base; if (span < 10) { base = int((lo + hi) / 2) - 5; span = 10 }
        lr = (mx[i] != "") ? mx[i] : (kr[i] != "") ? kr[i] : W   # a limit within reach gets a dotted row
        if (lr > base + span && lr - hi <= 15) span = lr + 1 - base
        top = base + span
    }
    for (r = GH; r >= 1; r--) {
        if (lo == "") { bl[g, ++nl[g]] = "│" padr(r == int((GH + 1) / 2) ? "     (no samples yet)" : "", CW) "│"; continue }
        lab = (r == GH) ? sprintf("%4.0f┤", top) : (r == 1) ? sprintf("%4.0f┤", base) : "    │"
        line = lab
        for (k = 0; k < GC; k++) {
            if (!(k in b)) { line = line ((lr >= base + span * (r - 1) / GH && lr < base + span * r / GH) ? "┈" : " "); continue }
            lv = (b[k] - base) / span * GH
            if (lv >= r) x = "█"
            else if (lv > r - 1) { x = int((lv - (r - 1)) * 8); x = (x < 1) ? "▁" : bar[x] }
            else x = (lr >= base + span * (r - 1) / GH && lr < base + span * r / GH) ? "┈" : " "
            line = line x
        }
        bl[g, ++nl[g]] = "│" line "│"
    }
    bl[g, ++nl[g]] = "│    └-24h" rep("─", 18) "-12h" rep("─", 19) "now│"
    bl[g, ++nl[g]] = "╰" rep("─", CW) "╯"
}
BEGIN {
    GH = 5; GC = 48; CW = 4 + 1 + GC; BW = CW + 2   # graph rows and columns; a box is BW characters wide
    if (cols + 0 < 1) cols = 2
    split("▁ ▂ ▃ ▄ ▅ ▆ ▇ █", bar, " ")
    if (show != "") { ns = split(show, sh, ","); for (j = 1; j <= ns; j++) shown[sh[j]] = 1 }
    if ("Disk" in shown) { shown["SSD"] = 1; shown["HDD"] = 1 }   # older settings
    nhd = split(hide, hd, ","); for (j = 1; j <= nhd; j++) { gsub(/^ +| +$/, "", hd[j]); if (hd[j] != "") hidden[hd[j]] = 1 }
    nf = split(hfiles, hf, " ")
    for (f = 1; f <= nf; f++) {   # history-<part> per part of the page; "history" = before 0.5
        fg = hf[f]; sub(/.*\/history-?/, "", fg); if (fg == "") legacy = hf[f]
        while ((getline line < hf[f]) > 0) {
            split(line, h, "\t"); if (now - h[1] > 86400) continue
            nh++; ht[nh] = h[1]; hk[nh] = h[2]; hv[nh] = h[3]; hg[nh] = fg
            if (h[1] > last[h[2]]) last[h[2]] = h[1]
        }
        close(hf[f])
    }
}
$0 == "" { next }
$1 == "#x" {   # SMART details of a disk: the first word of its device name
    xd[$2] = $3; xw[$2] = $4; xc[$2] = $5
    if ($4 != "" && (part == "all" || part == grp($6))) { sample($2 "/~warn-min", $4, grp($6)); sample($2 "/~crit-min", $5, grp($6)) }
    next
}
{
    if (show != "" && !($1 in shown)) next
    if (part != "all" && grp($1) != part) next
    split($2, w, " "); d1 = w[1]
    if (($2 "/" $3) in hidden || (d1 "/" $3) in hidden || $3 in hidden || d1 in hidden) next
    if ($1 == "Board" && $4 != "standby" && flat($2 "/" $3, $4 / 1000)) next
    n++; kind[n] = $1; dev[n] = $2; sen[n] = $3; key[n] = $2 "/" $3; det[n] = $7; kg[key[n]] = grp($1)
    if (!(d1 in used) && (d1 in xd)) {   # SMART details go on the first row of their disk
        used[d1] = 1; det[n] = xd[d1] ((xd[d1] != "" && $7 != "") ? " · " : "") $7
        if (xw[d1] != "") {
            dw = xw[d1] - first_of(d1 "/~warn-min"); dc = xc[d1] - first_of(d1 "/~crit-min")
            det[n] = det[n] (det[n] == "" ? "" : " · ") "over high " xw[d1] " min · over crit " xc[d1] " min"
            if (dw > 0 || dc > 0) det[n] = det[n] sprintf(" (+%d / +%d min in 24 h)", dw, dc)
            xs[n] = (dc > 0) ? "bad" : (dw > 0) ? "warn" : ""
        }
    }
    if ($4 == "standby") { st[n] = "standby"; next }
    temp[n] = $4 / 1000; mx[n] = lim($5); kr[n] = lim($6); st[n] = state(temp[n], mx[n], kr[n])
    if (xs[n] == "bad" || (xs[n] == "warn" && st[n] == "ok")) st[n] = xs[n]
    sample(key[n], temp[n], kg[key[n]])
    r = (st[n] == "bad") ? 2 : (st[n] == "warn") ? 1 : 0
    if (!hot || r > hr || (r == hr && temp[n] > temp[hot])) { hot = n; hr = r }
}
END {
    if (added) {   # keep the last 24 h, each part in its own file (pages read them side by side)
        np = split(part == "all" ? "system gpu ssd hdd" : part, parts, " ")
        for (p = 1; p <= np; p++) {
            tmp = cache "/history-" parts[p] ".new"; printf "" > tmp
            for (i = 1; i <= nh; i++) {
                g = hg[i]; if (g == "" && part == "all" && (hk[i] in kg)) g = kg[hk[i]]
                if (g == parts[p]) printf "%d\t%s\t%s\n", ht[i], hk[i], hv[i] > tmp
            }
            close(tmp); system("mv \"" tmp "\" \"" cache "/history-" parts[p] "\"")
        }
        if (part == "all" && legacy != "") system("rm -f \"" legacy "\"")
    }
    if (mode == "status") {
        if (!hot) { print "{\"state\":\"unknown\",\"label\":\"no temperature sensor\"}"; exit }
        printf "{\"state\":\"%s\",\"label\":\"%.0f °C %s · %s\"}\n", st[hot], temp[hot], kind[hot], esc(dev[hot] " " sen[hot])
        exit
    }
    if (mode == "graph") {   # boxes side by side, cols to a row
        for (i = 1; i <= n; i++) graph(i)
        if (!nb) { print "No temperature sensor of this kind on this server" (show != "" || hide != "" ? " among the ones shown" : "") "."; exit }
        for (g0 = 1; g0 <= nb; g0 += cols) {
            for (j = 1; j <= nl[g0]; j++) {
                if (j == 3 && !anydet) continue
                line = ""
                for (g = g0; g < g0 + cols && g <= nb; g++) line = line (g > g0 ? " " : "") bl[g, j]
                print line
            }
        }
        exit
    }
    printf "["
    for (i = 1; i <= n; i++) {
        lo = ""; hi = ""; split("", b); first = now
        for (j = 1; j <= nh; j++) if (hk[j] == key[i] && ht[j] < first) first = ht[j]
        bw = (now - first) / 12; if (bw < 600) bw = 600   # 12 columns over the history so far, at most 24 h
        for (j = 1; j <= nh; j++) if (hk[j] == key[i]) {
            v = hv[j] + 0; if (lo == "" || v < lo) lo = v; if (hi == "" || v > hi) hi = v
            k = 11 - int((now - ht[j]) / bw); if (k < 0) k = 0
            if (!(k in b) || v > b[k]) b[k] = v
        }
        if (st[i] != "standby") {   # the reading of this run counts too
            v = temp[i]; if (lo == "" || v < lo) lo = v; if (hi == "" || v > hi) hi = v
            if (!(11 in b) || v > b[11]) b[11] = v
        }
        spark = ""
        if (lo != "") {
            if (hi - lo < 10) { base = (lo + hi) / 2 - 5; span = 10 } else { base = lo; span = hi - lo }
            for (k = 0; k < 12; k++) {   # from the first sample on (a narrow column cuts the rest)
                if (!(k in b)) { if (spark != "") spark = spark bar[x]; continue }   # a gap repeats the last
                x = int((b[k] - base) / span * 7 + 0.5) + 1; if (x < 1) x = 1; if (x > 8) x = 8
                spark = spark bar[x]
            }
        }
        lim_s = (mx[i] != "" && kr[i] != "") ? sprintf("%.0f / %.0f °C", mx[i], kr[i]) : (kr[i] != "") ? sprintf("– / %.0f °C", kr[i]) : (mx[i] != "") ? sprintf("%.0f / – °C", mx[i]) : (st[i] == "standby") ? "" : sprintf("%d / %d °C (settings)", W, B)
        printf "%s{\"kind\":\"%s\",\"device\":\"%s\",\"sensor\":\"%s\",\"temp\":\"%s\",\"spark\":\"%s\",\"range\":\"%s\",\"limit\":\"%s\",\"details\":\"%s\",\"state\":\"%s\"}",
            (i > 1 ? "," : ""), kind[i], esc(dev[i]), esc(sen[i]),
            (st[i] == "standby" ? "standby" : sprintf("%.1f °C", temp[i])), spark,
            (lo == "" ? "" : sprintf("%.0f–%.0f °C", lo, hi)), lim_s, esc(det[i]), st[i]
    }
    print "]"
}'
