#!/bin/bash
# Unit tests for nic-xray.sh helpers that run without root or hardware.
# nic-xray.sh executes at top level, so the functions under test are loaded on their own.
set -uo pipefail

SCRIPT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/nic-xray.sh"
PASS=0
FAIL=0

assert_eq() {  # assert_eq <description> <expected> <actual>
    if [[ "$2" == "$3" ]]; then
        (( ++PASS ))
    else
        (( ++FAIL ))
        printf '❌ %s\n   expected: %s\n   actual:   %s\n\n' "$1" "$2" "$3"
    fi
}

# Load only the named top-level functions (from "name() {" to the closing "}" in column 0)
load_functions() {
    local F
    for F in "$@"; do
        # shellcheck disable=SC1090
        source <(sed -n "/^${F}() {/,/^}/p" "$SCRIPT")
        declare -F "$F" >/dev/null || { echo "❌ function $F not found in $SCRIPT"; exit 1; }
    done
}

load_functions json_dbm json_dbm_lanes

# --- Optical power values in JSON (#24): ethtool reports 0 mW as -inf ---
assert_eq "dBm negative decimal"  "-2.35" "$(json_dbm -2.35)"
assert_eq "dBm positive decimal"  "1.19"  "$(json_dbm 1.19)"
assert_eq "dBm integer"           "-40"   "$(json_dbm -40)"
assert_eq "dBm zero"              "0.00"  "$(json_dbm 0.00)"
assert_eq "dBm -inf is null"      "null"  "$(json_dbm -inf)"
assert_eq "dBm inf is null"       "null"  "$(json_dbm inf)"
assert_eq "dBm nan is null"       "null"  "$(json_dbm nan)"
assert_eq "dBm N/A is null"       "null"  "$(json_dbm N/A)"
assert_eq "dBm empty is null"     "null"  "$(json_dbm '')"
assert_eq "dBm with unit is null" "null"  "$(json_dbm '-2.35 dBm')"
assert_eq "lanes all numeric"     "[-1.00,-0.41,-0.36,-0.55]" "$(json_dbm_lanes '-1.00:-0.41:-0.36:-0.55')"
assert_eq "lanes with -inf/N/A"   "[-1.00,null,-0.36,null]"   "$(json_dbm_lanes '-1.00:-inf:-0.36:N/A')"
assert_eq "lanes single"          "[null]"                    "$(json_dbm_lanes '-inf')"

# Every optical power value in the JSON writer goes through json_dbm/json_dbm_lanes
JSON_BRANCH=$(sed -n '/OUTPUT_FORMAT}" == "json" \]\]; then/,/OUTPUT_FORMAT" == "dot" \]\]; then/p' "$SCRIPT")
[[ -n "$JSON_BRANCH" ]] || { echo "❌ JSON writer branch not found"; exit 1; }
PRINTS=$(grep -E 'printf.*DATA_OPTICS_(TX|RX)_(DBM|LANES)\[' <<< "$JSON_BRANCH")
assert_eq "JSON writer prints all four power fields" "4" "$(grep -c '' <<< "$PRINTS")"
RAW=$(grep -v -c 'json_dbm' <<< "$PRINTS")
assert_eq "JSON writer prints no raw optical power value" "0" "$RAW"

# A document built the way the writer builds it parses, with null for no light
if command -v python3 &>/dev/null; then
    DOC=$(printf '{"rx_power_dbm": %s, "tx_power_dbm": %s, "rx_lanes_dbm": %s}' \
        "$(json_dbm -inf)" "$(json_dbm -1.08)" "$(json_dbm_lanes '-0.5:-inf:-0.7:-0.6')")
    if python3 -I -c 'import json,sys; d=json.loads(sys.argv[1]); assert d["rx_power_dbm"] is None and d["tx_power_dbm"] == -1.08 and d["rx_lanes_dbm"][1] is None' "$DOC" 2>/dev/null; then
        (( ++PASS ))
    else
        (( ++FAIL )); echo "❌ optics JSON with no-light values does not parse: $DOC"
    fi
else
    echo "⏭️  SKIP JSON parse test: python3 not found"
fi

# --- Issue #34 ---
# Private scratch directory: fixed /tmp names could be pre-created by another user
TEST_TMP=$(mktemp -d) || { echo "❌ mktemp failed"; exit 1; }
trap 'rm -rf "$TEST_TMP"' EXIT
load_functions optics_lanes_summary optics_lane_variance squeeze_ws fmt_escape dot_id \
    counter_delta bond_slave_perm_mac
OPTICS_DARK_DBM=$(sed -n 's/^OPTICS_DARK_DBM="\(.*\)"$/\1/p' "$SCRIPT")
DOT_ID_CHARS=$(sed -n 's/^DOT_ID_CHARS="\(.*\)"$/\1/p' "$SCRIPT")
[[ -n "$OPTICS_DARK_DBM" && -n "$DOT_ID_CHARS" ]] || { echo "❌ constants not found in $SCRIPT"; exit 1; }

# Multi-lane optics: health is the worst lane, power shown is the lowest lane
# 100GBASE-SR4 Rx thresholds: low alarm -12.0, low warn -10.3, high warn 1.9, high alarm 2.4
SR4=(-12.0 -10.3 1.9 2.4)
check_lanes() {  # check_lanes <label> <awk command...>
    local AWK_LABEL="$1"
    AWK_CMD=("${@:2}")
    # shellcheck disable=SC2329  # used by the functions under test
    awk() { command "${AWK_CMD[@]}" "$@"; }
    assert_eq "$AWK_LABEL: lanes all OK"         "-2.10 OK"    "$(optics_lanes_summary '-1.00:-2.10:-0.50:-1.20' "${SR4[@]}")"
    assert_eq "$AWK_LABEL: one lane over high alarm" "-2.00 ALARM" "$(optics_lanes_summary '3.00:-2.00:-2.00:-2.00' "${SR4[@]}")"
    assert_eq "$AWK_LABEL: one lane over high warn"  "-2.00 WARN"  "$(optics_lanes_summary '2.00:-2.00:-2.00:-2.00' "${SR4[@]}")"
    assert_eq "$AWK_LABEL: one lane under low warn"  "-11.00 WARN" "$(optics_lanes_summary '-1.00:-11.00:-1.00:-1.00' "${SR4[@]}")"
    assert_eq "$AWK_LABEL: dark lane is ALARM"       "-inf ALARM"  "$(optics_lanes_summary '-1.00:-inf:-0.50:-1.20' "${SR4[@]}")"
    assert_eq "$AWK_LABEL: -40 dBm lane is ALARM"    "-40.00 ALARM" "$(optics_lanes_summary '-1.00:-40.00:-0.50:-1.20' "${SR4[@]}")"
    assert_eq "$AWK_LABEL: N/A lanes ignored"        "-1.00 OK"    "$(optics_lanes_summary '-1.00:N/A:N/A:N/A' "${SR4[@]}")"
    assert_eq "$AWK_LABEL: variance ignores dark lane" "" "$(optics_lane_variance '-1.00:-inf:-1.20:-1.10')"
    assert_eq "$AWK_LABEL: variance flags weak lane"  " Ch2↓4dB" "$(optics_lane_variance '-1.00:-5.00:-1.20:-1.10')"
    unset -f awk
}
# nic-xray needs awk; CI images without it (SLES 15 job) skip the awk-backed tests
HAVE_AWK=false; command -v awk &>/dev/null && HAVE_AWK=true
if $HAVE_AWK; then
AWKS=0
for AWK_BIN in gawk mawk busybox original-awk; do
    command -v "$AWK_BIN" &>/dev/null || continue
    if [[ "$AWK_BIN" == busybox ]]; then
        check_lanes busybox-awk busybox awk
    else
        check_lanes "$AWK_BIN" "$AWK_BIN"
    fi
    (( ++AWKS ))
done
(( AWKS > 0 )) || check_lanes awk awk
command -v mawk &>/dev/null || echo "⏭️  SKIP mawk optics tests: mawk not found"
else
    echo "⏭️  SKIP optics lane tests: awk not found"
fi

# LLDP values are taken literally (xargs choked on quotes and ran echo on them)
assert_eq "squeeze_ws trims"            "sw-lab01"        "$(printf '  sw-lab01  \n' | squeeze_ws)"
assert_eq "squeeze_ws apostrophe"       "sw-lab'01"       "$(printf "sw-lab'01\n" | squeeze_ws)"
assert_eq "squeeze_ws quotes/backslash" 'to "core" a\b'  "$(printf '%s\n' 'to "core" a\b' | squeeze_ws)"
assert_eq "squeeze_ws echo option"      "-n"              "$(printf -- '-n\n' | squeeze_ws)"
assert_eq "squeeze_ws --version"        "--version"       "$(printf -- '--version\n' | squeeze_ws)"
assert_eq "squeeze_ws joins lines"      "sw1 sw2"         "$(printf 'sw1\n  sw2\n' | squeeze_ws)"
assert_eq "squeeze_ws glob kept"        "spine *"         "$(cd / && printf 'spine *\n' | squeeze_ws)"
assert_eq "squeeze_ws empty"            ""                "$(printf '' | squeeze_ws)"

# Separators are literal inside printf formats
for SEP in '%d' '%s' $'\\' '|' $'\t' '%%' '%n' $'\n'; do
    fmt_escape FMT "$SEP"
    # shellcheck disable=SC2059
    assert_eq "fmt_escape keeps '$SEP' literal" "a${SEP}b" "$(printf "%s${FMT}%s" a b)"
done

# DOT node IDs: distinct names never collide
assert_eq "dot_id keeps alnum"   "eth0"            "$(dot_id eth0)"
assert_eq "dot_id dot"           "eth0_2e_100"     "$(dot_id eth0.100)"
assert_eq "dot_id underscore"    "sw__spine1"      "$(dot_id sw_spine1)"
declare -A SEEN_IDS=()
COLLISIONS=0
for NAME in eth0.100 eth0-100 eth0_100 eth0__100 eth0_2e_100 Eth1/1 Eth1-1 'sw a' sw_a sw__a; do
    ID=$(dot_id "$NAME")
    [[ -n "${SEEN_IDS[$ID]+x}" ]] && (( ++COLLISIONS ))
    SEEN_IDS["$ID"]=1
    [[ "$ID" =~ ^[A-Za-z0-9_]+$ ]] || { (( ++COLLISIONS )); echo "❌ dot_id not a bare DOT ID: $ID"; }
done
assert_eq "dot_id is injective over similar names" "0" "$COLLISIONS"

# DOT/HTML escaping: bash 5.2+ patsub_replacement must not expand & in the replacement
load_functions dot_escape
assert_eq "dot_escape quotes"     'to &quot;core&quot;' "$(dot_escape 'to "core"')"
assert_eq "dot_escape all chars"  '&amp;&lt;&gt;'       "$(dot_escape '&<>')"

# Locale: bash runs UTF-8 for itself, but parsed tools must not inherit any locale
LOCALE_BLOCK=$(sed -n '/^# LOCALE setup/,/^} 2>\/dev\/null$/p' "$SCRIPT")
assert_eq "child sees no locale" "|||" "$(LC_ALL=de_DE.UTF-8 LANG=fr_FR.UTF-8 LC_NUMERIC=de_DE.UTF-8 bash -c "$LOCALE_BLOCK"$'\n''bash -c '"'"'printf %s "$LANG|$LC_ALL|$LC_NUMERIC|$LANGUAGE"'"'"'')"

# ...and bash's own locale stays UTF-8 (one column per icon), also under the caller's
# LC_ALL=C and on hosts without en_US.UTF-8 (simulated with a locale that never exists)
# shellcheck disable=SC2016  # expanded by the child bash
WIDTH_CHECK=$'\n''printf %s "${#LOCALE_PROBE}"'
assert_eq "bash width under LC_ALL=C" "1" "$(env -i LC_ALL=C bash -c "$LOCALE_BLOCK$WIDTH_CHECK")"
NO_EN_US="${LOCALE_BLOCK/LOCALE_PREFERRED=\"en_US.UTF-8\"/LOCALE_PREFERRED=\"xx_XX.UTF-8\"}"
[[ "$NO_EN_US" != "$LOCALE_BLOCK" ]] || echo "❌ LOCALE_PREFERRED not found in $SCRIPT"
assert_eq "bash width without en_US"  "1" "$(env -i LANG=C.UTF-8 bash -c "$NO_EN_US$WIDTH_CHECK")"
assert_eq "bash width, empty env, no en_US" "1" "$(env -i bash -c "$NO_EN_US$WIDTH_CHECK")"

# Empty separator after escape interpretation is rejected
assert_eq "empty separator rejected" 'Invalid separator: it is empty after interpreting escapes (\0, \c).' "$(bash "$SCRIPT" -s'\c' 2>&1)"

# Counter deltas: clamped, and interface names are never evaluated
# shellcheck disable=SC2034  # read through namerefs by counter_delta
declare -A T1=() T2=()
T1[eth0]=100; T2[eth0]=350
T1[wrap]=500; T2[wrap]=20
# shellcheck disable=SC2016  # the name must stay unexpanded: it is the payload
EVIL='x$(touch "$PWNED")'
PWNED="$TEST_TMP/pwned"
export PWNED
# shellcheck disable=SC2034  # read through namerefs by counter_delta
T1["$EVIL"]=1
# shellcheck disable=SC2034
T2["$EVIL"]=5
counter_delta D T1 T2 eth0;    assert_eq "counter_delta basic" "250" "$D"
counter_delta D T1 T2 wrap;    assert_eq "counter_delta wrap clamps" "0" "$D"
counter_delta D T1 T2 missing; assert_eq "counter_delta missing" "0" "$D"
counter_delta D T1 T2 "$EVIL"; assert_eq "counter_delta odd name" "4" "$D"
assert_eq "counter_delta never runs a name as code" "no" "$([[ -e "$PWNED" ]] && echo yes || echo no)"
rm -f "$PWNED"
# Unsigned 64-bit counters: crossing 2^63 still gives the right difference
# shellcheck disable=SC2034  # read through namerefs by counter_delta
T1[big]=9223372036854775800
# shellcheck disable=SC2034
T2[big]=9223372036854775900
counter_delta D T1 T2 big;     assert_eq "counter_delta across 2^63" "100" "$D"
assert_eq "read_iface_stats has no eval" "0" "$(sed -n '/^read_iface_stats() {/,/^}/p' "$SCRIPT" | grep -cE '^[[:space:]]*eval[[:space:]]')"

if $HAVE_AWK; then
# Bond slave permanent MAC: exact slave name, not a prefix
BOND_FILE="$TEST_TMP/bond"
cat > "$BOND_FILE" <<'BOND'
Bonding Mode: IEEE 802.3ad Dynamic link aggregation

Slave Interface: eth10
MII Status: up
Permanent HW addr: aa:aa:aa:aa:aa:10

Slave Interface: eth1
MII Status: up
Permanent HW addr: aa:aa:aa:aa:aa:01

Slave Interface: eth2
MII Status: up
BOND
assert_eq "bond MAC exact slave"        "aa:aa:aa:aa:aa:01" "$(bond_slave_perm_mac "$BOND_FILE" eth1)"
assert_eq "bond MAC other slave"        "aa:aa:aa:aa:aa:10" "$(bond_slave_perm_mac "$BOND_FILE" eth10)"
assert_eq "bond MAC no line → empty"    ""                  "$(bond_slave_perm_mac "$BOND_FILE" eth2)"
assert_eq "bond MAC unknown slave"      ""                  "$(bond_slave_perm_mac "$BOND_FILE" eth)"
rm -f "$BOND_FILE"
else
    echo "⏭️  SKIP bond MAC tests: awk not found"
fi

if $HAVE_AWK; then
# Unusable lane readings are not reported as a healthy 0 dBm
assert_eq "lanes with no usable reading" "N/A N/A" "$(optics_lanes_summary 'nan:N/A:N/A:N/A' "${SR4[@]}")"
# Single-lane optics: no light is ALARM whatever the thresholds
load_functions evaluate_optics_health
assert_eq "single lane -inf is ALARM"   "ALARM" "$(evaluate_optics_health -inf "${SR4[@]}")"
assert_eq "single lane -40 is ALARM"    "ALARM" "$(evaluate_optics_health -40.00 -50 -50 5 5)"
assert_eq "single lane in range is OK"  "OK"    "$(evaluate_optics_health -2.00 "${SR4[@]}")"
else
    echo "⏭️  SKIP single-lane optics tests: awk not found"
fi

# Separators in real rows: a table gap and a CSV row built the way the writers build them
# shellcheck disable=SC2016  # a sed address, not a shell expansion
COL_GAP_BLOCK=$(sed -n '/^# --- Column Gap ---$/,/^fmt_escape COL_GAP/p' "$SCRIPT")
[[ -n "$COL_GAP_BLOCK" ]] || { echo "❌ column gap block not found"; exit 1; }
for FIELD_SEP in '%d' '|' $'\t' $'\n' ''; do
    eval "$COL_GAP_BLOCK"
    # shellcheck disable=SC2059
    ROW=$(printf "%-4s${COL_GAP}%s" eth0 up)
    EXPECT_GAP="${FIELD_SEP:+ $FIELD_SEP }"; EXPECT_GAP="${EXPECT_GAP:-   }"
    assert_eq "table row with separator '$FIELD_SEP'" "eth0${EXPECT_GAP}up" "$ROW"
    assert_eq "plain gap matches width for '$FIELD_SEP'" "$COL_GAP_WIDTH" "${#COL_GAP_TEXT}"
done

# A run that matches no interface still gives parseable JSON and CSV
load_functions print_csv_header render_empty_output
# shellcheck disable=SC2034  # read by the functions under test
SHOW_VIRTUAL=false SHOW_PHYSICAL=false SHOW_BMAC=false SHOW_LACP=false SHOW_VLAN=false
# shellcheck disable=SC2034
SHOW_OPTICS=false SHOW_METRICS=false
FIELD_SEP=""
OUTPUT_FORMAT=json; assert_eq "no match: JSON is []" "[]" "$(render_empty_output 2>/dev/null)"
OUTPUT_FORMAT=csv
HDR=$(render_empty_output 2>/dev/null)
assert_eq "no match: CSV is the header row only" "1" "$(grep -c '' <<< "$HDR")"
assert_eq "no match: CSV header starts with Device" "Device,Driver" "${HDR:0:13}"
FIELD_SEP='%s'; HDR=$(render_empty_output 2>/dev/null)
assert_eq "no match: CSV header keeps a % separator literal" "Device%sDriver" "${HDR:0:14}"
FIELD_SEP=$'\n'; HDR=$(render_empty_output 2>/dev/null)
assert_eq "no match: CSV header keeps a newline separator" $'Device\nDriver' "${HDR:0:13}"
FIELD_SEP=""
# shellcheck disable=SC2034
OUTPUT_FORMAT=table
assert_eq "no match: table prints nothing on stdout" "" "$(render_empty_output 2>/dev/null)"
assert_eq "no match: message on stderr" "No matching network interfaces found." "$(render_empty_output 2>&1 >/dev/null)"


# --- Issue #35 ---
# The CLI runs below must stop at option checks or the root check, never collect:
# as root (sudo make test, the SLES CI container) they run as nobody instead
cli() {  # cli <args...>: nic-xray.sh as an unprivileged user; stdout+stderr
    if (( EUID == 0 )); then
        setpriv --reuid=65534 --regid=65534 --clear-groups bash "$SCRIPT" "$@" 2>&1
    else
        bash "$SCRIPT" "$@" 2>&1
    fi
}
CLI_OK=true
# A setpriv that cannot drop to nobody this way (BusyBox) is the same as none
# (and one that cannot read the script, e.g. a checkout under a 0700 home)
if (( EUID == 0 )) && ! setpriv --reuid=65534 --regid=65534 --clear-groups test -r "$SCRIPT" &>/dev/null; then
    CLI_OK=false; echo "⏭️  SKIP CLI tests: as root, nobody cannot run the script (no usable setpriv, or no read access)"
fi
if $CLI_OK; then
# Leftover words are an error (getopt never attaches an optional value given apart)
OUT=$(cli --metrics 5); RC=$?
assert_eq "'--metrics 5' exits 1"              "1" "$RC"
assert_eq "'--metrics 5' names the leftover"   "Unexpected argument: 5" "$(head -n1 <<< "$OUT")"
assert_eq "'--metrics 5' hints the attached form" "1" "$(grep -c -- '--metrics=5 or -m5' <<< "$OUT")"
OUT=$(cli -a bogus); RC=$?
assert_eq "a stray word exits 1"               "1" "$RC"

# Short options reach the same validation as the long ones (before the root check)
assert_eq "-O is --output"      "Invalid output format: bogus. Choose from table, csv, json, dot, svg, or png." "$(cli -O bogus)"
assert_eq "-f is --filter-link" "Invalid filter-link value: sideways. Choose 'up' or 'down'." "$(cli -f sideways)"
assert_eq "-c is --cluster"     "Invalid cluster mode: ring. Choose 'bond' or 'nic'." "$(cli -c ring)"

# --diagram-out is reported, not silently dropped, where it does nothing
for FMT in csv json dot; do
    OUT=$(cli -O "$FMT" -D "$TEST_TMP/x.png")
    assert_eq "--diagram-out warns with --output $FMT" "1" "$(grep -c -- "--diagram-out has no effect with --output $FMT" <<< "$OUT")"
    assert_eq "--diagram-out with $FMT reaches the root check" "1" "$(grep -c 'must be run as root' <<< "$OUT")"
done
OUT=$(cli -D "$TEST_TMP/x.png")
assert_eq "--diagram-out with table: no warning" "0" "$(grep -c -- '--diagram-out has no effect' <<< "$OUT")"
assert_eq "--diagram-out with table reaches the root check" "1" "$(grep -c 'must be run as root' <<< "$OUT")"

# -s takes the rest of its word: a one-letter separator that is an option letter warns
assert_eq "-sa warns"         "1" "$(grep -c 'Separator "a" is also a short option letter' <<< "$(cli -sa)")"
assert_eq "-as does not warn" "0" "$(grep -c 'is also a short option letter' <<< "$(cli -as)")"
assert_eq "-s';' does not warn" "0" "$(grep -c 'is also a short option letter' <<< "$(cli "-s;")")"
fi

# What each short letter sets: the parsing part of the script (up to the leftover
# check) is run with the arguments, then the flags are printed
FLAGS_MARKER='^# No positional arguments are accepted'
grep -q "$FLAGS_MARKER" "$SCRIPT" || { echo "❌ end-of-parsing marker not found in $SCRIPT"; exit 1; }
flags() {  # flags <args...> → "LACP VLAN BMAC OPTICS PHYSICAL VIRTUAL COLOR SORT CLUSTER FORMAT FILTER DIAGRAM"
    { sed -n "1,/${FLAGS_MARKER}/p" "$SCRIPT"
      # shellcheck disable=SC2016  # expanded by the child shell, not here
      printf '%s\n' 'echo "$SHOW_LACP $SHOW_VLAN $SHOW_BMAC $SHOW_OPTICS $SHOW_PHYSICAL $SHOW_VIRTUAL $USE_COLOR $SORT_BY_BOND $CLUSTER_MODE $OUTPUT_FORMAT ${FILTER_LINK:-none} ${DIAGRAM_OUTPUT_FILE:-none}"'
    } | bash -s -- "$@" 2>&1
}
DEF=$(flags)
assert_eq "flags: defaults" "false false false false false false true false bond table none none" "$DEF"
assert_eq "flags: -l"  "true false false false false false true false bond table none none" "$(flags -l)"
assert_eq "flags: -t"  "false true false false false false true false bond table none none" "$(flags -t)"
assert_eq "flags: -b"  "false false true false false false true false bond table none none" "$(flags -b)"
assert_eq "flags: -a"  "true true true true true false true false bond table none none"    "$(flags -a)"
assert_eq "flags: -n"  "false false false false false false false false bond table none none" "$(flags -n)"
assert_eq "flags: -g"  "false false false false false false true true bond table none none"  "$(flags -g)"
assert_eq "flags: -c nic -O json -f up -D d.png" "false false false false false false true false nic json up d.png" \
    "$(flags -c nic -O json -f up -D d.png)"
assert_eq "flags: combined -ltbng" "true true true false false false false true bond table none none" "$(flags -ltbng)"
assert_eq "flags: long forms match" "$(flags -ltbng)" "$(flags --lacp --vlan --bmac --no-color --group-bond)"
SHORT_OPTIONS=$(sed -n 's/^SHORT_OPTIONS="\(.*\)"$/\1/p' "$SCRIPT")
LONGS=$(grep -oE -- '--long [^ ]+' "$SCRIPT" | head -n1 | cut -d' ' -f2 | tr ',' '\n')
SHORT_LETTERS=${SHORT_OPTIONS//:/}
assert_eq "as many short options as long ones" "$(grep -c '' <<< "$LONGS")" "${#SHORT_LETTERS}"
HELP=$(bash "$SCRIPT" --help)
while IFS= read -r OPT; do
    OPT=${OPT%%:*}
    assert_eq "help gives --$OPT a short form" "1" "$(grep -cE -- "^ -[A-Za-z], --$OPT([ =\[]|\$)" <<< "$HELP")"
done <<< "$LONGS"

# Bond MAC is the 802.3ad system MAC; other bond modes have none (N/A in the column)
load_functions bond_system_mac
BOND_FILE="$TEST_TMP/bond-lacp"
cat > "$BOND_FILE" <<'BOND'
Bonding Mode: IEEE 802.3ad Dynamic link aggregation

802.3ad info
LACP active: on
System priority: 65535
System MAC address: 3c:ec:ef:00:00:01
Active Aggregator Info:
	Aggregator ID: 1
	Partner Mac Address: aa:bb:cc:dd:ee:01

Slave Interface: eth0
details actor lacp pdu:
    system priority: 65535
    system mac address: 3c:ec:ef:00:00:01
BOND
assert_eq "bond system MAC (802.3ad)" "3c:ec:ef:00:00:01" "$(bond_system_mac "$BOND_FILE")"
sed -i 's/^System MAC address: .*/System MAC address: 00:00:00:00:00:00/' "$BOND_FILE"
assert_eq "bond system MAC all zeros → empty" "" "$(bond_system_mac "$BOND_FILE")"
printf 'Bonding Mode: fault-tolerance (active-backup)\nPrimary Slave: None\n' > "$BOND_FILE"
assert_eq "bond system MAC (active-backup) → empty" "" "$(bond_system_mac "$BOND_FILE")"
assert_eq "bond system MAC (missing file) → empty"  "" "$(bond_system_mac "$TEST_TMP/nope" 2>&1)"
grep -q 'BMAC="N/A"' <<< "$(sed -n '/bond_system_mac "\/proc/,+2p' "$SCRIPT")"
assert_eq "an empty Bond MAC becomes N/A" "0" "$?"

# Watch mode: a table taller than the terminal is cut, keeping the last line free
load_functions watch_render
WATCH_MIN_ROWS=$(sed -n 's/^WATCH_MIN_ROWS=\([0-9]*\).*/\1/p' "$SCRIPT")
[[ -n "$WATCH_MIN_ROWS" ]] || { echo "❌ WATCH_MIN_ROWS not found in $SCRIPT"; exit 1; }
# shellcheck disable=SC2329  # stubs called by watch_render
render_output() { local I; for (( I = 1; I <= TABLE_LINES; I++ )); do printf 'row %d\n' "$I"; done; $DIAG_MSG && echo "Diagram saved to: x.png" >&2; return 0; }
# shellcheck disable=SC2329
term_rows() { printf '%s' "$TERM_ROWS"; }
DIAG_MSG=false
TABLE_LINES=30 TERM_ROWS=10; OUT=$(watch_render 2>/dev/null)
assert_eq "watch: tall table uses ROWS-1 lines"    "9"  "$(grep -c '' <<< "$OUT")"
assert_eq "watch: tall table keeps the top"        "row 1" "$(head -n1 <<< "$OUT")"
assert_eq "watch: tall table notes hidden lines"   "⋯ 22 more line(s) hidden: enlarge the terminal or use --filter-link" "$(tail -n1 <<< "$OUT")"
TABLE_LINES=9 TERM_ROWS=10; OUT=$(watch_render 2>/dev/null)
assert_eq "watch: table that fits is whole"        "9"  "$(grep -c '' <<< "$OUT")"
assert_eq "watch: table that fits has no note"     "row 9" "$(tail -n1 <<< "$OUT")"
TABLE_LINES=30 TERM_ROWS=""; OUT=$(watch_render 2>/dev/null)
assert_eq "watch: unknown height → never cut"      "30" "$(grep -c '' <<< "$OUT")"
TABLE_LINES=30 TERM_ROWS=2; OUT=$(watch_render 2>/dev/null)
assert_eq "watch: 2-row terminal → only the note"  "⋯ 30 more line(s) hidden: enlarge the terminal or use --filter-link" "$OUT"
TABLE_LINES=30 TERM_ROWS=3; OUT=$(watch_render 2>/dev/null)
assert_eq "watch: 3-row terminal is cut too"       "2"  "$(grep -c '' <<< "$OUT")"
DIAG_MSG=true TABLE_LINES=8 TERM_ROWS=10; OUT=$(watch_render 2>/dev/null)
assert_eq "watch: diagram message follows the table" "Diagram saved to: x.png" "$(tail -n1 <<< "$OUT")"
assert_eq "watch: diagram message counts in the budget" "9" "$(grep -c '' <<< "$OUT")"
DIAG_MSG=true TABLE_LINES=9 TERM_ROWS=10; OUT=$(watch_render 2>/dev/null)
assert_eq "watch: table + message over budget is cut" "9" "$(grep -c '' <<< "$OUT")"
unset -f render_output term_rows

# Wrap control falls back to DECAWM where terminfo has no rmam/smam (screen, tmux)
load_functions watch_wrap
DECAWM_OFF=$(sed -n "s/^DECAWM_OFF=\$'\\\\e\\(.*\\)'.*/\\1/p" "$SCRIPT")
DECAWM_ON=$(sed -n "s/^DECAWM_ON=\$'\\\\e\\(.*\\)'.*/\\1/p" "$SCRIPT")
assert_eq "DECAWM constants found" "[?7l [?7h" "$DECAWM_OFF $DECAWM_ON"
DECAWM_OFF=$'\e'"$DECAWM_OFF" DECAWM_ON=$'\e'"$DECAWM_ON"
# shellcheck disable=SC2329
tput() { return 1; }
assert_eq "wrap off without rmam → DECAWM" $'\e[?7l' "$(watch_wrap off)"
assert_eq "wrap on without smam → DECAWM"  $'\e[?7h' "$(watch_wrap on)"
# shellcheck disable=SC2329
tput() { printf 'TI:%s' "$1"; }
assert_eq "wrap off with rmam → terminfo"  "TI:rmam" "$(watch_wrap off)"
unset -f tput
# The restore trap is installed before the terminal is changed
# shellcheck disable=SC2016  # a sed address matching a literal $WATCH_MODE
WATCH_SETUP=$(sed -n '/^if \$WATCH_MODE; then$/,/^    while true; do$/p' "$SCRIPT" | grep -nE "trap .*EXIT|tput smcup|watch_wrap off" | cut -d: -f2-)
ORDER=""
while read -r WORD _; do ORDER+="${ORDER:+ }$WORD"; done <<< "$WATCH_SETUP"
assert_eq "watch: EXIT trap first, then smcup, then wrap off" "trap tput watch_wrap" "$ORDER"

# --- Issue #49: SFP type of multi-standard modules follows BR Nominal / link speed ---
load_functions sfp_type_label sfp_type_speed_g normalize_sfp_type
for C in SFP_BER_QUALIFIER SFP_C2M_WORDING SFP_C2M_SHORT SFP_SPEED_CLASS_RE; do
    LINE=$(grep -m1 "^$C=" "$SCRIPT") || { echo "❌ constant $C not found in $SCRIPT"; exit 1; }
    eval "${LINE%%  *#*}"
done
AOC_TYPE="Extended: 100G AOC or 25GAUI C2M AOC with worst BER of 5x10^(-5)"
nsfp() { local OPTICS_TYPE=""; normalize_sfp_type "$@"; printf '%s' "$OPTICS_TYPE"; }
assert_eq "25G AOC by BR Nominal"          "25GAOC"  "$(nsfp "$AOC_TYPE" "25750MBd" "25000Mb/s")"
assert_eq "25G AOC by link speed (no BR)"  "25GAOC"  "$(nsfp "$AOC_TYPE" "" "25000Mb/s")"
assert_eq "100G AOC by BR Nominal"         "100GAOC" "$(nsfp "$AOC_TYPE" "103125MBd" "100000Mb/s")"
assert_eq "25G ACC wording shortened"      "25GACC"  "$(nsfp "Extended: 100G ACC or 25GAUI C2M ACC with worst BER of 10^(-12)" "25780MBd" "")"
assert_eq "SR4/SR pick by BR (unchanged)"  "25GBASE-SR" "$(nsfp "Extended: 100GBASE-SR4 or 25GBASE-SR" "25750MBd" "")"
assert_eq "single type kept"               "ACTIVECABLE" "$(nsfp "Active Cable" "10300MBd" "10000Mb/s")"
assert_eq "no speed match: first standard" "100GAOC" "$(nsfp "$AOC_TYPE" "" "")"
# QSFP28 prints BR Nominal per lane in Mbps: the module label follows the link speed
assert_eq "QSFP28 SR4 not relabelled by per-lane BR" "100GBASE-SR4" "$(nsfp "100G Ethernet: 100G Base-SR4 or 25GBase-SR" "25500Mbps" "100000Mb/s")"
# Only the BER qualifier is dropped: other "with" wording stays
assert_eq "CWDM4 'with FEC' kept"          "100GCWDM4MSAWITHFEC" "$(nsfp "Extended: 100G CWDM4 MSA with FEC" "" "")"
sfp_type_speed_g SG 25GBASE-SR;  assert_eq "speed class of 25GBASE-SR"     "25" "$SG"
sfp_type_speed_g SG 1000BASE-SX; assert_eq "no speed class in 1000BASE-SX" ""   "$SG"
sfp_type_speed_g SG 4X10GBASE-SR; assert_eq "no speed class in 4X10GBASE-SR" "" "$SG"
# Both ethtool spellings of the nominal bit rate are read (6.x dropped the comma)
BAUD_AWK=$(sed -n "s/^    OPTICS_BAUD=\$(echo \"\$ETH_M\" | awk -F' \*: \*' '\(.*\)')\$/\1/p" "$SCRIPT")
assert_eq "BR Nominal awk program found" "yes" "$([[ -n "$BAUD_AWK" ]] && echo yes)"
if $HAVE_AWK; then
    for AWK_BIN in awk gawk mawk "busybox awk" original-awk; do
        command -v "${AWK_BIN%% *}" &>/dev/null || continue
        # shellcheck disable=SC2086  # "busybox awk" is two words on purpose
        assert_eq "BR Nominal (ethtool 6.x), $AWK_BIN" "25750MBd" "$(printf '\tBR Nominal                                : 25750MBd\n\tBR margin max : 0%%\n' | $AWK_BIN -F' *: *' "$BAUD_AWK")"
        # shellcheck disable=SC2086
        assert_eq "BR, Nominal (older), $AWK_BIN"      "10300MBd" "$(printf '\tBR, Nominal                               : 10300MBd\n' | $AWK_BIN -F' *: *' "$BAUD_AWK")"
    done
fi

# --- Issue #57: VLAN list possibly truncated by the Junos VLAN-name TLV limit ---
load_functions parse_lldp_vlans
for C in LLDP_VLAN_RE JUNOS_DEFAULT_MAX_VLAN_NAMES JUNIPER_SYSDESCR_PREFIX; do
    LINE=$(grep -m1 "^$C=" "$SCRIPT") || { echo "❌ constant $C not found in $SCRIPT"; exit 1; }
    eval "$LINE"
done
JUNOS_DESCR="Juniper Networks, Inc. qfx5120-48y-8c Ethernet Switch, kernel JUNOS 23.4R2-S4.11"
ARISTA_DESCR="Arista Networks EOS version 4.28.3M running on an Arista Networks DCS-7050SX3-48YC8"
lldp_neighbor() {  # lldp_neighbor <iface> <VLAN line body...>: one lldpctl neighbour block
    local V
    printf -- '----\nInterface:    %s, via: LLDP, RID: 1, Time: 0 day, 00:00:11\n' "$1"
    printf '  Chassis:\n    SysName:      sw01\n  Port:\n    PortID:       ifname xe-0/0/2\n'
    shift
    for V in "$@"; do printf '  VLAN:         %s\n' "$V"; done
    printf '  Unknown TLVs:\n    TLV:          OUI: 00,80,C2, SubType: 7, Len: 5 07,00,00,02,3D\n'
}
named() { local N; for N in "$@"; do printf '%s, pvid: no vlan-%s\n' "$N" "$N"; done; }
pvlan() {  # pvlan <label> <expected VLAN_INFO> <expected name count> <expected trunc> <descr> <lldp text>
    parse_lldp_vlans "$6" "$5"
    assert_eq "$1: VLAN_INFO"   "$2" "$VLAN_INFO"
    assert_eq "$1: name count"  "$3" "$VLAN_NAME_COUNT"
    assert_eq "$1: truncated"   "$4" "$VLAN_TRUNC"
}
mapfile -t N4 < <(named 100 101 102 110)
mapfile -t N5 < <(named 100 101 102 110 111)
mapfile -t N6 < <(named 100 101 102 110 111 112)
pvlan "PVID only (no name)"   "260[P]"           0 no  "$JUNOS_DESCR" "$(lldp_neighbor eno1 '260, pvid: yes')"
pvlan "named PVID"            "260[P];100"       2 no  "$JUNOS_DESCR" "$(lldp_neighbor eno1 '260, pvid: yes vlan-260' '100, pvid: no vlan-100')"
pvlan "no VLAN TLVs"          "N/A"              0 no  "$JUNOS_DESCR" "$(lldp_neighbor eno1)"
pvlan "4 names, Juniper"      "100;101;102;110"  4 no  "$JUNOS_DESCR" "$(lldp_neighbor eno1 "${N4[@]}")"
pvlan "5 names, Juniper"      "100;101;102;110;111" 5 yes "$JUNOS_DESCR" "$(lldp_neighbor eno1 "${N5[@]}")"
pvlan "6 names, Juniper"      "100;101;102;110;111;112" 6 no "$JUNOS_DESCR" "$(lldp_neighbor eno1 "${N6[@]}")"
pvlan "5 names, non-Juniper"  "100;101;102;110;111" 5 no  "$ARISTA_DESCR" "$(lldp_neighbor eno1 "${N5[@]}")"
pvlan "5 names, no SysName"   "100;101;102;110;111" 5 no  ""              "$(lldp_neighbor eno1 "${N5[@]}")"
pvlan "5 names + PVID-only"   "260[P];100;101;102;110;111" 5 yes "$JUNOS_DESCR" "$(lldp_neighbor eno1 '260, pvid: yes' "${N5[@]}")"
pvlan "two neighbours, 5 names each" "100;101;102;110;111;100;101;102;110;111" 10 no "$JUNOS_DESCR" \
    "$(lldp_neighbor eno1 "${N5[@]}"; lldp_neighbor eno1 "${N5[@]}")"
pvlan "two neighbours, 5 names total" "100;101;102;110;111" 5 no "$JUNOS_DESCR" \
    "$(lldp_neighbor eno1 "${N5[@]:0:3}"; lldp_neighbor eno1 "${N5[@]:3}")"
# LLDP-MED "VLAN: priority" style lines are not VLAN IDs
pvlan "LLDP-MED VLAN line ignored" "N/A" 0 no "$JUNOS_DESCR" "$(lldp_neighbor eno1 'priority')"

# VLAN_INFO is byte-identical to the parser it replaced (pre-#57 collect_data, verbatim)
old_vlan_parser() {
    local LLDP_OUTPUT="$1" LINE VLAN_ID PVID VLAN_INFO=""
    while IFS= read -r LINE; do
        VLAN_ID=$(echo "$LINE" | awk -F'VLAN: ' '{print $2}' | awk -F', ' '{print $1}'|awk '{ print $1 }')
        PVID=$(echo "$LINE" | awk -F'pvid: ' '{print $2}' | awk '{print $1}')
        [[ $PVID == "yes" ]] && VLAN_INFO+="${VLAN_ID}[P];" || VLAN_INFO+="${VLAN_ID};"
    done <<< "$(echo "$LLDP_OUTPUT" | grep -E 'VLAN:\s+[0-9]')"
    VLAN_INFO=${VLAN_INFO%, }
    VLAN_INFO="${VLAN_INFO%;}"
    [[ -z "$VLAN_INFO" ]] && VLAN_INFO="N/A"
    printf '%s' "$VLAN_INFO"
}
if $HAVE_AWK; then
    SAMPLES=("$(lldp_neighbor eno1 '260, pvid: yes')"
             "$(lldp_neighbor eno1 '260, pvid: yes vlan-260' "${N6[@]}")"
             "$(lldp_neighbor eno1 "${N5[@]}"; lldp_neighbor eno2 '501, pvid: no vlan-501')"
             "$(lldp_neighbor eno1 'priority')")
    # Real lldpctl captures, when present in the working tree (not tracked)
    for F in "${SCRIPT%/*}"/references/lldp-*.txt; do
        [[ -f "$F" ]] && SAMPLES+=("$(< "$F")")
    done
    for S in "${SAMPLES[@]}"; do
        parse_lldp_vlans "$S"
        assert_eq "VLAN_INFO same as old parser ($(grep -m1 -o 'Interface: *[^,]*' <<< "$S"))" \
            "$(old_vlan_parser "$S")" "$VLAN_INFO"
    done
fi

# The truncation flag never reaches DATA_VLAN (DOT splits it on ';', nic-report drops "111*")
# shellcheck disable=SC2016  # literal $VLAN_INFO in the pattern
assert_eq "DATA_VLAN stores the plain list" "1" "$(grep -c 'DATA_VLAN\[ROW_COUNT\]="\$VLAN_INFO"' "$SCRIPT")"
assert_eq "no mark appended to DATA_VLAN" "0" "$(grep -c 'DATA_VLAN\[[^]]*\]+=' "$SCRIPT")"

# --- Issue #57 end to end: the truncation flag in table, CSV, JSON and DOT output ---
# Fake rows go through the real compute_layout and render_output (no root, no hardware)
load_functions compute_layout render_output max_width pad_plain pad_color strip_ansi \
    csv_escape json_escape _parse_speed_mbps _parse_duplex generate_dot dot_penwidth \
    dot_speed_tier parse_switch_descr parse_lldp_serial _extract_lldp_tlv _decode_hex_ascii
for C in VLAN_TRUNC_MARK VLAN_TRUNC_DOT_LABEL VLAN_TRUNC_LEGEND; do
    LINE=$(grep -m1 "^$C=" "$SCRIPT") || { echo "❌ constant $C not found in $SCRIPT"; exit 1; }
    eval "$LINE"
done
VT_LEGEND="$VLAN_TRUNC_MARK $VLAN_TRUNC_LEGEND"
assert_eq "the truncation mark is visible" "yes" "$([[ -n "${VLAN_TRUNC_MARK//[[:space:]]/}" ]] && echo yes)"
VT_LONG="100;101;102;110;111"   # the flagged row, and the longest list
VT_SHORT="260[P]"
VT_RESET=$(sed -n '/^collect_data() {/,/^}/p' "$SCRIPT" | sed -n '/# Reset arrays for watch mode/,/^$/p')
[[ "$VT_RESET" == *"DATA_VLAN_TRUNC=()"* ]] || { echo "❌ collect_data reset block without DATA_VLAN_TRUNC"; exit 1; }
# shellcheck disable=SC2034,SC2154  # read by the functions under test (sw01 is a key, not a variable)
vt_rows() {  # vt_rows <trunc row 0> <trunc row 1>: two rows on one Juniper switch ("-" leaves the flag unset)
    local R
    for R in 0 1; do
        DATA_DEVICE[R]="0000:01:00.$R"; DATA_DRIVER[R]=i40e; DATA_FIRMWARE[R]=9.0; DATA_IFACE[R]="eno$R"
        DATA_MAC[R]="aa:bb:cc:dd:ee:0$R"; DATA_MTU[R]=9000; DATA_IS_PHYSICAL[R]=true
        DATA_LINK_PLAIN[R]=up; DATA_LINK_COLOR[R]=up
        DATA_SPEED_PLAIN[R]="10000Mb/s (Full)"; DATA_SPEED_COLOR[R]="10000Mb/s (Full)"
        DATA_BOND_PLAIN[R]=None; DATA_BOND_COLOR[R]=None
        DATA_SWITCH[R]=sw01; DATA_PORT[R]="xe-0/0/$R"; DATA_PORT_DESCR[R]=N/A
        DATA_MET_BW_PLAIN[R]="↓1.0 Mb/s ↑2.0 Mb/s"; DATA_MET_BW_COLOR[R]="${DATA_MET_BW_PLAIN[R]}"
        DATA_MET_PPS_PLAIN[R]="↓10 ↑20"; DATA_MET_PPS_COLOR[R]="${DATA_MET_PPS_PLAIN[R]}"
        DATA_MET_DROP_PLAIN[R]=0; DATA_MET_DROP_COLOR[R]=0
        DATA_MET_ERR_PLAIN[R]=0;  DATA_MET_ERR_COLOR[R]=0
        DATA_MET_FIFO_PLAIN[R]=0; DATA_MET_FIFO_COLOR[R]=0
        DATA_MET_RX_BPS[R]=125000; DATA_MET_TX_BPS[R]=250000; DATA_MET_RX_PPS[R]=10; DATA_MET_TX_PPS[R]=20
        DATA_MET_RX_DROP[R]=0; DATA_MET_TX_DROP[R]=0; DATA_MET_RX_ERR[R]=0; DATA_MET_TX_ERR[R]=0
        DATA_MET_RX_FIFO[R]=0; DATA_MET_TX_FIFO[R]=0
    done
    DATA_VLAN=("$VT_LONG" "$VT_SHORT")
    [[ "$1" != "-" ]] && DATA_VLAN_TRUNC[0]="$1"
    [[ "$2" != "-" ]] && DATA_VLAN_TRUNC[1]="$2"
    DATA_SWITCH_DESCR[sw01]="Juniper Networks, Inc. qfx5120-48y-8c Ethernet Switch, kernel JUNOS 23.4R2-S4.11"
    ROW_COUNT=2
}
# vt_render <format> <trunc row 0> <trunc row 1> [VAR=value...]: one render of the fixture rows.
# A subshell, so the script's own globals (constants, option defaults, arrays) stay out of
# the test's namespace; nounset is off as in the script, which does not run with set -u.
# VT_WATCH=true renders twice like watch mode: the flags given first, then the
# collect_data reset and the same rows with the flags left unset (stdout is the second render)
# shellcheck disable=SC2034  # globals read by the functions under test
vt_render() (
    set +u
    # shellcheck disable=SC1090
    source <(sed -n '1,/^# --- Argument Parsing ---$/p' "$SCRIPT")
    # shellcheck disable=SC1090
    source <(sed -n '/^# --- Argument Parsing ---$/,/^# Parse options using getopt$/p' "$SCRIPT")
    # shellcheck disable=SC1090
    source <(sed -n '/^# --- Data Collection Arrays ---$/,/^ROW_COUNT=0$/p' "$SCRIPT")
    COLOR_CODES=("" "" "" "" ""); RESET_COLOR="" GREEN="" RED="" YELLOW=""
    OUTPUT_FORMAT="$1" METRICS_ELAPSED=30 SHOW_VLAN=true VT_WATCH=false
    local A FMT_TRUNC=("$2" "$3")
    shift 3
    for A in "$@"; do printf -v "${A%%=*}" '%s' "${A#*=}"; done
    vt_rows "${FMT_TRUNC[@]}"
    if $VT_WATCH; then
        compute_layout; render_output >/dev/null
        eval "$VT_RESET"
        vt_rows - -
    fi
    compute_layout
    render_output
)
vt_col() {  # vt_col <line> <text>: 0-based column where text starts in line, -1 if absent
    local BEFORE="${1%%"$2"*}"
    if [[ "$BEFORE" == "$1" ]]; then printf -- '-1'; else printf '%s' "${#BEFORE}"; fi
}

# Table: the mark is shown on the flagged row only, counted in the column width
OUT=$(vt_render table yes no 2>&1)
mapfile -t TL <<< "$OUT"
assert_eq "table: flagged row shows the mark"     "1" "$(grep -F -- "eno0 " <<< "$OUT" | grep -c -F -- "${VT_LONG}${VLAN_TRUNC_MARK} ")"
assert_eq "table: unflagged row has no mark"      "0" "$(grep -F -- "eno1 " <<< "$OUT" | grep -c -F -- "$VLAN_TRUNC_MARK")"
VT_VLAN_COL=$(vt_col "${TL[0]}" "VLAN")
VT_NEXT_COL=$(vt_col "${TL[0]}" "Switch Name")
assert_eq "table: VLAN column fits the marked list" "$(( ${#VT_LONG} + ${#VLAN_TRUNC_MARK} ))" "$(( VT_NEXT_COL - VT_VLAN_COL - 3 ))"
assert_eq "table: VLAN values start under the header" "$VT_VLAN_COL $VT_VLAN_COL" "$(vt_col "${TL[2]}" "$VT_LONG") $(vt_col "${TL[3]}" "$VT_SHORT")"
assert_eq "table: column after VLAN stays aligned" "$VT_NEXT_COL $VT_NEXT_COL" "$(vt_col "${TL[2]}" "sw01") $(vt_col "${TL[3]}" "sw01")"
assert_eq "table: separator spans the header"     "${#TL[0]}" "${#TL[1]}"
assert_eq "table: legend printed once"            "1" "$(grep -c -x -F -- "$VT_LEGEND" <<< "$OUT")"
assert_eq "table: legend is the last line"        "$VT_LEGEND" "${TL[-1]}"
assert_eq "table: blank line before the legend"   "" "${TL[-2]}"

OUT=$(vt_render table yes no SHOW_METRICS=true 2>&1)
mapfile -t TL <<< "$OUT"
assert_eq "table + metrics: legend printed once"  "1" "$(grep -c -x -F -- "$VT_LEGEND" <<< "$OUT")"
assert_eq "table + metrics: legend after the metrics footer" "📊 Metrics sampled over 30s|$VT_LEGEND" "${TL[-3]}|${TL[-1]}"

OUT=$(vt_render table no no 2>&1)
mapfile -t TL <<< "$OUT"
assert_eq "table, nothing flagged: no mark"       "0" "$(tail -n +3 <<< "$OUT" | grep -c -F -- "$VLAN_TRUNC_MARK")"
assert_eq "table, nothing flagged: no legend"     "0" "$(grep -c -F -- "$VLAN_TRUNC_LEGEND" <<< "$OUT")"
assert_eq "table, nothing flagged: VLAN column fits the plain list" "${#VT_LONG}" \
    "$(( $(vt_col "${TL[0]}" "Switch Name") - $(vt_col "${TL[0]}" "VLAN") - 3 ))"
assert_eq "table, flag unset: no legend"          "0" "$(vt_render table - - 2>&1 | grep -c -F -- "$VLAN_TRUNC_LEGEND")"

OUT=$(vt_render table yes no SHOW_VLAN=false 2>&1)
assert_eq "table without --vlan: no VLAN column"  "-1" "$(vt_col "$(head -n1 <<< "$OUT")" "VLAN")"
assert_eq "table without --vlan: no legend"       "0" "$(grep -c -F -- "$VLAN_TRUNC_LEGEND" <<< "$OUT")"
assert_eq "table without --vlan: no mark"         "0" "$(tail -n +3 <<< "$OUT" | grep -c -F -- "$VLAN_TRUNC_MARK")"

# Watch mode: a row flagged in one refresh and not in the next loses its mark and the legend
OUT=$(vt_render table yes no VT_WATCH=true 2>&1)
mapfile -t TL <<< "$OUT"
assert_eq "watch refresh: stale mark cleared"     "0" "$(tail -n +3 <<< "$OUT" | grep -c -F -- "$VLAN_TRUNC_MARK")"
assert_eq "watch refresh: stale legend cleared"   "0" "$(grep -c -F -- "$VLAN_TRUNC_LEGEND" <<< "$OUT")"
assert_eq "watch refresh: VLAN column shrinks back" "${#VT_LONG}" \
    "$(( $(vt_col "${TL[0]}" "Switch Name") - $(vt_col "${TL[0]}" "VLAN") - 3 ))"
OUT=$(vt_render json yes no VT_WATCH=true 2>&1)
assert_eq "watch refresh: JSON flag cleared"      "0" "$(grep -c '"vlan_possibly_truncated": true' <<< "$OUT")"

# CSV: a yes/no column right after VLAN; the VLAN field is the plain list
OUT=$(vt_render csv yes no 2>&1)
mapfile -t CL <<< "$OUT"
IFS=, read -ra VT_HDR <<< "${CL[0]}"
VT_VI=-1
for (( K = 0; K < ${#VT_HDR[@]}; K++ )); do [[ "${VT_HDR[K]}" == "VLAN" ]] && VT_VI=$K; done
assert_eq "csv: VLAN column present"             "yes" "$( (( VT_VI >= 0 )) && echo yes)"
assert_eq "csv: flag column follows VLAN"        "VLAN Possibly Truncated" "${VT_HDR[VT_VI + 1]:-}"
assert_eq "csv: one header and two rows"         "3" "${#CL[@]}"
for R in 1 2; do
    IFS=, read -ra VT_F <<< "${CL[R]}"
    assert_eq "csv row $R: field count matches the header" "${#VT_HDR[@]}" "${#VT_F[@]}"
done
IFS=, read -ra VT_F <<< "${CL[1]}"
assert_eq "csv: flagged row VLAN is the plain list" "\"$VT_LONG\"" "${VT_F[VT_VI]}"
assert_eq "csv: flagged row is yes"              '"yes"' "${VT_F[VT_VI + 1]}"
IFS=, read -ra VT_F <<< "${CL[2]}"
assert_eq "csv: unflagged row VLAN"              "\"$VT_SHORT\"" "${VT_F[VT_VI]}"
assert_eq "csv: unflagged row is no"             '"no"' "${VT_F[VT_VI + 1]}"
assert_eq "csv: no mark anywhere"                "0" "$(grep -c -F -- "$VLAN_TRUNC_MARK" <<< "$OUT")"
assert_eq "csv: legend never printed"            "0" "$(grep -c -F -- "$VLAN_TRUNC_LEGEND" <<< "$OUT")"
IFS=, read -ra VT_F <<< "$(vt_render csv - - 2>&1 | sed -n 2p)"
assert_eq "csv: unset flag is no"                '"no"' "${VT_F[VT_VI + 1]}"
OUT=$(vt_render csv yes no SHOW_VLAN=false 2>&1)
assert_eq "csv without --vlan: no flag column"   "0" "$(head -n1 <<< "$OUT" | grep -c 'VLAN')"
IFS=, read -ra VT_HDR <<< "$(head -n1 <<< "$OUT")"
IFS=, read -ra VT_F <<< "$(sed -n 2p <<< "$OUT")"
assert_eq "csv without --vlan: field count matches the header" "${#VT_HDR[@]}" "${#VT_F[@]}"

# JSON: a boolean per row under --vlan, absent without it; vlan is the plain list
VT_JSON_PY='import json,sys
for r in json.load(sys.stdin):
    print("%s|%s|%s" % (r["interface"], r.get("vlan", "-"), json.dumps(r.get("vlan_possibly_truncated", "absent"))))'
if command -v python3 &>/dev/null; then
    OUT=$(vt_render json yes no 2>/dev/null)
    assert_eq "json: parses, flag true/false per row" "eno0|$VT_LONG|true eno1|$VT_SHORT|false" \
        "$(python3 -I -c "$VT_JSON_PY" <<< "$OUT" 2>&1 | paste -sd' ')"
    OUT=$(vt_render json - - 2>/dev/null)
    assert_eq "json: unset flag is false"         "eno0|$VT_LONG|false eno1|$VT_SHORT|false" \
        "$(python3 -I -c "$VT_JSON_PY" <<< "$OUT" 2>&1 | paste -sd' ')"
    OUT=$(vt_render json yes no SHOW_VLAN=false 2>/dev/null)
    assert_eq "json without --vlan: no vlan keys" "eno0|-|\"absent\" eno1|-|\"absent\"" \
        "$(python3 -I -c "$VT_JSON_PY" <<< "$OUT" 2>&1 | paste -sd' ')"
    OUT=$(vt_render json yes no SHOW_METRICS=true 2>/dev/null)
    assert_eq "json + metrics: parses, flag kept" "eno0|$VT_LONG|true eno1|$VT_SHORT|false" \
        "$(python3 -I -c "$VT_JSON_PY" <<< "$OUT" 2>&1 | paste -sd' ')"
else
    echo "⏭️  SKIP JSON truncation-flag parse tests: python3 not found"
fi
OUT=$(vt_render json yes no 2>/dev/null)
assert_eq "json: no mark anywhere"               "0" "$(grep -c -F -- "$VLAN_TRUNC_MARK" <<< "$OUT")"

# DOT: the flagged edge carries an italic note under its VLAN list; the list has no mark
OUT=$(vt_render dot yes no 2>/dev/null)
VT_EDGE0=$(grep -F -- '-> ' <<< "$OUT" | grep -F -- "label=<VLAN $VT_LONG")
VT_EDGE1=$(grep -F -- '-> ' <<< "$OUT" | grep -F -- "label=<VLAN <B><U>260</U></B>")
assert_eq "dot: one edge per VLAN row"           "1 1" "$(grep -c '' <<< "$VT_EDGE0") $(grep -c '' <<< "$VT_EDGE1")"
assert_eq "dot: flagged edge has the note"       "1" "$(grep -c -F -- "label=<VLAN ${VT_LONG}<BR/><I>${VLAN_TRUNC_DOT_LABEL}</I><BR/>" <<< "$VT_EDGE0")"
assert_eq "dot: unflagged edge has no note"      "0" "$(grep -c -F -- "$VLAN_TRUNC_DOT_LABEL" <<< "$VT_EDGE1")"
assert_eq "dot: no mark in edge labels"          "0" "$(grep -F -- 'label=<VLAN' <<< "$OUT" | grep -c -F -- "$VLAN_TRUNC_MARK")"
assert_eq "dot: note on one edge only"           "1" "$(grep -c -F -- "<I>${VLAN_TRUNC_DOT_LABEL}</I>" <<< "$OUT")"
OUT=$(vt_render dot no no 2>/dev/null)
assert_eq "dot, nothing flagged: no note"        "0" "$(grep -c -F -- "$VLAN_TRUNC_DOT_LABEL" <<< "$OUT")"

echo
if (( FAIL > 0 )); then
    echo "❌ $FAIL failed, $PASS passed"
    exit 1
fi
echo "✅ All $PASS tests passed"
