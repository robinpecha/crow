#!/bin/sh
# Temperatures of a server for the Crow plugin "temperatures", in tiers — reads whatever the
# server offers and says what to install for more:
#   1. /sys/class/hwmon without root: CPU, NVMe, GPU, board chips; SATA disks when the
#      drivetemp module is loaded (thermal_zone when there is no hwmon at all)
#   2. nvidia-smi when present, with the card's own slowdown and shutdown limits
#   3. smartctl through `sudo -n` for the disks not covered yet (SATA, SAS), and the SMART
#      details of every disk (lifetime max, minutes over the NVMe limits), with
#      `-n standby` so a sleeping disk is never spun up
# Keeps 24 h of samples in ~/.cache/crow-temperatures/history (one per sensor per 4 min) for the
# sparkline, the 24 h range and the graphs. Nothing is installed on the server.
# Usage: temps.sh table|status|hints|graph [warn °C] [bad °C] [kinds shown, e.g. CPU,NVMe]
#        [graph: CPU|GPU|NVMe|Disk|all] [graph: ansi]
export LC_ALL=C   # a decimal point whatever the locale (mawk follows LC_NUMERIC)
mode="${1:-table}"; warn="${2:-80}"; bad="${3:-90}"; show="${4:-}"; pick="${5:-all}"; color="${6:-}"
cache="${XDG_CACHE_HOME:-$HOME/.cache}/crow-temperatures"

milli() { # milli <file> — its value in thousandths of °C, or nothing
    [ -r "$1" ] && v=$(cat "$1" 2>/dev/null) && case "$v" in ''|*[!0-9-]*) ;; *) echo "$v" ;; esac
}

kind_of() { # kind_of <hwmon name>
    case "$1" in
        k10temp|coretemp|zenpower|cpu_thermal|cpu*) echo CPU ;;
        nvme) echo NVMe ;;
        drivetemp) echo Disk ;;
        amdgpu|radeon|nouveau|i915|xe) echo GPU ;;
        iwlwifi*|ath*|mt7*|rtw*) echo Wi-Fi ;;
        nct*|it87*|it8*|f71*|w83*|asus*|acpitz|pch_*|thinkpad|dell_smm|gigabyte*|nzxt*) echo Board ;;
        *) echo Other ;;
    esac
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
    for b in $all; do   # "disk|model|current|trip|standby|details|over-warning min|over-critical min"
        out=$(sudo -n smartctl -n standby -i -A -l scttemp -j "/dev/$b" 2>/dev/null)
        case "$out" in *STANDBY*) case "$todo" in *" $b"*) printf '%s|||standby\n' "$b" ;; esac; continue ;; esac
        echo "$out" | awk -v b="$b" -v need="$(case "$todo " in *" $b "*) echo 1 ;; esac)" '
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
                printf "%s|%s|%s|%s||%s|%s|%s\n", b, m, (need ? c : ""), t, d, (nv ? wt + 0 : ""), (nv ? ct + 0 : "") }'
    done
}

sensors() { # lines: kind|device|sensor|milli|max|crit|details, plus "#…" lines
    covered=" "; board=no
    for d in /sys/class/hwmon/hwmon*; do
        [ -d "$d" ] || continue
        chip=$(cat "$d/name" 2>/dev/null || basename "$d"); kind=$(kind_of "$chip"); dev=$chip
        case "$chip" in
            nvme)
                c=$(basename "$(readlink -f "$d/device" 2>/dev/null)")
                dev="$c $(sed 's/ *$//' "/sys/class/nvme/$c/model" 2>/dev/null)"
                for b in /sys/class/nvme/"$c"/nvme*n*; do [ -e "$b" ] && covered="$covered$(basename "$b") "; done ;;
            drivetemp)
                b=$(ls "$d/device/block" 2>/dev/null | head -1)
                dev="$b $(sed 's/ *$//' "/sys/block/$b/device/model" 2>/dev/null)"
                covered="$covered$b " ;;
        esac
        [ "$kind" = Board ] && board=yes
        for t in "$d"/temp*_input; do
            [ -r "$t" ] || continue
            p=${t%_input}; v=$(milli "$t"); [ -n "$v" ] || continue
            l=$(cat "${p}_label" 2>/dev/null || basename "$p"); [ "$chip" = drivetemp ] && l=Drive
            echo "$kind|$dev|$l|$v|$(milli "${p}_max")|$(milli "${p}_crit")|"
        done
    done
    [ "$board" = yes ] && echo "#board"
    if ! ls /sys/class/hwmon/hwmon*/temp*_input >/dev/null 2>&1; then
        for z in /sys/class/thermal/thermal_zone*; do
            v=$(milli "$z/temp"); [ -n "$v" ] || continue
            echo "Other|$(cat "$z/type" 2>/dev/null)|$(basename "$z")|$v|||"
        done
    fi
    if command -v nvidia-smi >/dev/null 2>&1; then   # max = max operating, crit = the power-off limit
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
    smart_disks 2>/dev/null | awk -F'|' '
        /^#/ { print; next }
        $5 == "standby" { print "Disk|" $1 "|Drive|standby|||"; next }
        $3 != "" { print "Disk|" $1 " " $2 "|Drive|" $3 "000||" ($4 == "" ? "" : $4 "000") "|" $6; next }
        { print "#x|" $1 "|" $6 "|" $7 "|" $8 }'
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
hist="$cache/history"; [ -f "$hist" ] || : > "$hist" 2>/dev/null
order="CPU GPU NVMe Disk Board Wi-Fi Other"
{ echo "$raw" | grep '^#x|'; echo "$raw" | grep -v '^#' | awk -F'|' -v o="$order" '{ print index(o, $1) "|" $0 }' | sort -s -t'|' -k1,1n | cut -d'|' -f2-; } |
    awk -F'|' -v mode="$mode" -v W="$warn" -v B="$bad" -v show="$show" -v pick="$pick" -v color="$color" -v now="$(date +%s)" -v hist="$hist" '
function lim(m) { return (m == "" || m + 0 <= 0 || m + 0 > 150000) ? "" : m / 1000 }
function esc(s) { gsub(/\\/, "\\\\", s); gsub(/"/, "\\\"", s); return s }
function state(t, mx, kr) {
    if ((kr != "" && t >= kr) || t >= B) return "bad"
    if ((mx != "" && t >= mx) || t >= W) return "warn"
    return "ok"
}
function sample(k, v) { if (now - last[k] >= 240) { nh++; ht[nh] = now; hk[nh] = k; hv[nh] = v; added = 1; last[k] = now } }
function first_of(k,   j, f, fv) { f = now + 1; fv = ""; for (j = 1; j <= nh; j++) if (hk[j] == k && ht[j] < f) { f = ht[j]; fv = hv[j] } return fv }
function paint(s, v, i) {   # ANSI colour of a graph cell by the state of its temperature
    if (color != "ansi" || s == " ") return s
    return "\033[" (state(v, mx[i], kr[i]) == "bad" ? "31" : state(v, mx[i], kr[i]) == "warn" ? "33" : "32") "m" s "\033[0m"
}
function graph(i,   k, j, b, lo, hi, v, base, span, top, r, line, lv, x, H, C, lab, lr) {
    H = 8; C = 48; split("", b); lo = ""; hi = ""   # 48 columns of 30 min, each the max of its samples
    for (j = 1; j <= nh; j++) if (hk[j] == key[i] && now - ht[j] <= 86400) {
        k = C - 1 - int((now - ht[j]) / 1800); if (k < 0) k = 0
        v = hv[j] + 0; if (!(k in b) || v > b[k]) b[k] = v
        if (lo == "" || v < lo) lo = v; if (hi == "" || v > hi) hi = v
    }
    if (st[i] != "standby") { v = temp[i]; if (!((C - 1) in b) || v > b[C - 1]) b[C - 1] = v; if (lo == "" || v < lo) lo = v; if (hi == "" || v > hi) hi = v }
    printf "%s · %s %s — now %s", kind[i], dev[i], sen[i], (st[i] == "standby" ? "standby" : sprintf("%.1f °C", temp[i]))
    if (lo != "") printf " · 24 h %.0f–%.0f °C", lo, hi
    if (mx[i] != "") printf " · high %.0f °C", mx[i]
    if (kr[i] != "") printf " · crit %.0f °C", kr[i]
    if (mx[i] == "" && kr[i] == "") printf " · limits %d / %d °C (settings)", W, B
    print ""
    if (det[i] != "") print det[i]
    if (lo == "") { print "  (no samples yet)"; print ""; return }
    base = int(lo) - 1; span = hi + 1 - base; if (span < 10) { base = int((lo + hi) / 2) - 5; span = 10 }
    lr = (mx[i] != "") ? mx[i] : (kr[i] != "") ? kr[i] : W   # a limit within reach gets a dotted row
    if (lr > base + span && lr - hi <= 15) span = lr + 1 - base
    top = base + span
    for (r = H; r >= 1; r--) {
        lab = (r == H) ? sprintf("%5.0f ┤", top) : (r == 1) ? sprintf("%5.0f ┤", base) : "      │"
        line = lab
        for (k = 0; k < C; k++) {
            if (!(k in b)) { line = line ((lr >= base + span * (r - 1) / H && lr < base + span * r / H) ? "┈" : " "); continue }
            lv = (b[k] - base) / span * H
            if (lv >= r) x = "█"
            else if (lv > r - 1) { x = int((lv - (r - 1)) * 8); x = (x < 1) ? "▁" : bar[x] }
            else x = (lr >= base + span * (r - 1) / H && lr < base + span * r / H) ? "┈" : " "
            line = line ((x == "┈") ? x : paint(x, b[k], i))
        }
        print line
    }
    print "      └" "────────────────────────────────────────────────"
    print "       -24 h                  -12 h                  now"
    print ""
}
BEGIN {
    split("▁ ▂ ▃ ▄ ▅ ▆ ▇ █", bar, " ")
    if (show != "") { ns = split(show, sh, ","); for (j = 1; j <= ns; j++) shown[sh[j]] = 1 }
    while ((getline line < hist) > 0) {
        split(line, h, "\t"); if (now - h[1] > 86400) continue
        nh++; ht[nh] = h[1]; hk[nh] = h[2]; hv[nh] = h[3]
        if (h[1] > last[h[2]]) last[h[2]] = h[1]
    }
    close(hist)
}
$0 == "" { next }
$1 == "#x" {   # SMART details of a disk: the first word of its device name
    xd[$2] = $3; xw[$2] = $4; xc[$2] = $5
    if ($4 != "") { sample($2 "/~warn-min", $4); sample($2 "/~crit-min", $5) }
    next
}
{
    if (show != "" && !($1 in shown)) next
    n++; kind[n] = $1; dev[n] = $2; sen[n] = $3; key[n] = $2 "/" $3; det[n] = $7
    split($2, w, " "); d1 = w[1]
    if (!(d1 in used) && (d1 in xd)) {   # SMART details go on the first row of their disk
        used[d1] = 1; det[n] = xd[d1]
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
    sample(key[n], temp[n])
    r = (st[n] == "bad") ? 2 : (st[n] == "warn") ? 1 : 0
    if (!hot || r > hr || (r == hr && temp[n] > temp[hot])) { hot = n; hr = r }
}
END {
    if (added) {   # keep the last 24 h
        tmp = hist ".new"
        for (i = 1; i <= nh; i++) printf "%d\t%s\t%s\n", ht[i], hk[i], hv[i] > tmp
        close(tmp); system("mv \"" tmp "\" \"" hist "\"")
    }
    if (mode == "status") {
        if (!hot) { print "{\"state\":\"unknown\",\"label\":\"no temperature sensor\"}"; exit }
        printf "{\"state\":\"%s\",\"label\":\"%.0f °C %s · %s\"}\n", st[hot], temp[hot], kind[hot], esc(dev[hot] " " sen[hot])
        exit
    }
    if (mode == "graph") {
        for (i = 1; i <= n; i++) if (pick == "all" || kind[i] == pick || key[i] == pick) { graph(i); g++ }
        if (!g) print "No " (pick == "all" ? "" : pick " ") "temperature sensor on this server" (show != "" ? " among the kinds shown" : "") "."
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
