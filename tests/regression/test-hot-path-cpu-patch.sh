#!/bin/sh
# Guards net/cake-autorate/patches/030-reduce-hot-path-cpu-overhead.patch.
#
# Verifies the backported PR #431 (skip unchanged shaper calls) and PR #433
# (branchless rolling-window arithmetic + cached log_datetime / direct log
# formatting) directly against the shipped patch under `bash` with `set -u`:
#   1. log_msg() emits the exact 13-field SUMMARY contract (Invariant 2),
#      caches formatted timestamps per epoch second, skips DEBUG when debug=0,
#      and stays nounset-clean when instance_id is unset.
#   2. The simplified rolling-window expressions match original v3.2.2 math
#      across wraparound and threshold crossings.
#   3. The hot-loop shaper guards call set_shaper_rate only for directions
#      whose rate actually changed.
#   4. PKG_VERSION tripwire stays pinned to 3.2.2.
set -u

here=$(CDPATH='' cd "$(dirname "$0")" && pwd)
repo=$(CDPATH='' cd "$here/../.." && pwd)
patch_file="$repo/net/cake-autorate/patches/030-reduce-hot-path-cpu-overhead.patch"
makefile="$repo/net/cake-autorate/Makefile"
patched_version=3.2.2

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT INT TERM

pass=0
fail=0
ok()  { pass=$((pass + 1)); printf 'ok   %s\n' "$1"; }
bad() { fail=$((fail + 1)); printf 'FAIL %s\n' "$1"; }

[ -f "$patch_file" ] || { printf 'FAIL missing patch: %s\n' "$patch_file"; exit 1; }

# 1. Reconstruct log_msg() directly from the patch's hunk (context + added lines)
awk '
	/^@@ / { in_log = 0 }
	/^ \{$/ { in_log = 1; print "log_msg()"; print "{"; next }
	in_log {
		c = substr($0, 1, 1)
		if (c == " " || c == "+") {
			line = substr($0, 2)
			print line
			if (line == "}") exit
		}
	}
' "$patch_file" > "$work/log_msg.sh"

if [ ! -s "$work/log_msg.sh" ]; then
	printf 'FAIL could not extract log_msg() from %s\n' "$patch_file"
	exit 1
fi
ok "log_msg() extracted from patch"

# 2. Extract the simplified rolling-window arithmetic lines from the patch
awk '
	/^\+\t\t\t\t\tdl_delay = / { in_rw = 1 }
	in_rw {
		c = substr($0, 1, 1)
		if (c == "+" || c == " ") {
			line = substr($0, 2)
			print line
			if (line ~ /ul_owd_deltas_us\[delays_idx\] = ul_owd_delta_us,/) exit
		}
	}
' "$patch_file" > "$work/rw_new.sh"

if [ ! -s "$work/rw_new.sh" ]; then
	printf 'FAIL could not extract rolling-window arithmetic from %s\n' "$patch_file"
	exit 1
fi
ok "rolling-window arithmetic extracted from patch"

# 3. Extract the two shaper-rate guard lines from the patch
awk '
	/^\+.*set_shaper_rate "(dl|ul)"/ { print substr($0, 2) }
' "$patch_file" > "$work/shaper_guard.sh"

if [ "$(wc -l < "$work/shaper_guard.sh" | tr -d ' ')" -ne 2 ]; then
	printf 'FAIL expected 2 shaper guard lines in %s\n' "$patch_file"
	exit 1
fi
ok "shaper call guards extracted from patch"

# Verify log_msg() behavior under set -u
cat > "$work/test_log.bash" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
export LC_ALL=C
log_fd=-1
log_datetime=""
log_datetime_epoch=""
debug=0
log_DEBUG_messages_to_syslog=0
use_logger=0
terminal=0
log_to_file=1
log_file_path=$1
EOF
cat "$work/log_msg.sh" >> "$work/test_log.bash"
cat >> "$work/test_log.bash" <<'EOF'
# DEBUG skipped when debug=0
log_msg "DEBUG" "hidden"
[ ! -s "$log_file_path" ] || { echo "DEBUG leaked when debug=0" >&2; exit 1; }

# Direct SUMMARY formatting (10 payload fields -> 13 total '; '-separated fields)
log_msg "SUMMARY" "1200; 800; 1; 0; 450; 320; dl_low; ul_idle; 50000; 50000"
line=$(head -n 1 "$log_file_path")
# Exact 13 fields when split on "; "
awk -F'; ' 'NR==1 { if (NF != 13 || $1 != "SUMMARY") exit 1 }' "$log_file_path"
# Timestamp format YYYY-MM-DD-HH:MM:SS in field 2
f2=$(awk -F'; ' 'NR==1 { print $2 }' "$log_file_path")
[[ $f2 =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}-[0-9]{2}:[0-9]{2}:[0-9]{2}$ ]]
# Cache populated and matches field 2
[ -n "$log_datetime_epoch" ] && [ "$log_datetime" = "$f2" ]

# Cache hit: when epoch second matches EPOCHREALTIME, cached log_datetime is reused
now_epoch=${EPOCHREALTIME%.*}
log_datetime_epoch=$now_epoch
log_datetime="CACHED_HIT"
log_msg "LOAD" "${now_epoch}.500000; 100; 200; 50000; 50000"
# Guard against rare 1-second boundary rollover during the 2 lines above
if [ "$log_datetime_epoch" = "$now_epoch" ]; then
	grep -q "^LOAD; CACHED_HIT; " "$log_file_path"
fi

# Cache miss: different epoch second refreshes cached datetime
log_datetime_epoch="1700000000"
log_datetime="STALE"
log_msg "LOAD" "1700000001.500000; 100; 200; 50000; 50000"
[ "$log_datetime" != "STALE" ]

# ERROR/SYSLOG path stays nounset-clean when instance_id is unset
unset instance_id
logger() { :; }
use_logger=1
log_msg "ERROR" "probe error path"
log_msg "SYSLOG" "probe syslog path"
grep -q "^ERROR; .*probe error path$" "$log_file_path"
EOF

if bash -n "$work/test_log.bash" && bash "$work/test_log.bash" "$work/out.log"; then
	ok "log_msg() preserves 13-field SUMMARY contract, caches datetime, and stays set -u clean"
else
	bad "log_msg() verification failed"
fi

# Verify rolling-window math equivalence vs original v3.2.2 expressions
# (cake-autorate.sh runs with `set -f -u -o pipefail`, deliberately without -e
# because arithmetic expressions evaluating to 0 return exit status 1 in bash)
cat > "$work/test_rw.bash" <<'EOF'
#!/usr/bin/env bash
set -f -u -o pipefail
declare -A compensated_owd_delta_thr_us=([dl]=15000 [ul]=15000)
bufferbloat_detection_window=6
delays_idx=0
sum_dl_delays=0 sum_ul_delays=0 sum_dl_owd_deltas_us=0 sum_ul_owd_deltas_us=0
ref_sum_dl_delays=0 ref_sum_ul_delays=0 ref_sum_dl_owd=0 ref_sum_ul_owd=0
dl_delays=(0 0 0 0 0 0) ul_delays=(0 0 0 0 0 0)
dl_owd_deltas_us=(0 0 0 0 0 0) ul_owd_deltas_us=(0 0 0 0 0 0)
ref_dl_delays=(0 0 0 0 0 0) ref_ul_delays=(0 0 0 0 0 0)
ref_dl_owd=(0 0 0 0 0 0) ref_ul_owd=(0 0 0 0 0 0)

samples=(0 20000 14999 15000 15001 -500 35000 0 18000 18000 18000 100 5000 22000 0 0 0 0 0 0)
for idx in "${!samples[@]}"; do
	dl_owd_delta_us=${samples[$idx]}
	ul_owd_delta_us=${samples[$(( (idx * 3 + 1) % ${#samples[@]} ))]}

	# Reference v3.2.2 expressions
	((
		ref_dl_delays[delays_idx] && (ref_sum_dl_delays--),
		ref_dl_delays[delays_idx] = dl_owd_delta_us > compensated_owd_delta_thr_us[dl] ? 1 : 0,
		ref_dl_delays[delays_idx] && (ref_sum_dl_delays++),
		ref_sum_dl_owd -= ref_dl_owd[delays_idx],
		ref_dl_owd[delays_idx] = dl_owd_delta_us,
		ref_sum_dl_owd += dl_owd_delta_us,

		ref_ul_delays[delays_idx] && (ref_sum_ul_delays--),
		ref_ul_delays[delays_idx] = ul_owd_delta_us > compensated_owd_delta_thr_us[ul] ? 1 : 0,
		ref_ul_delays[delays_idx] && (ref_sum_ul_delays++),
		ref_sum_ul_owd -= ref_ul_owd[delays_idx],
		ref_ul_owd[delays_idx] = ul_owd_delta_us,
		ref_sum_ul_owd += ul_owd_delta_us
	))

	# Patched expressions extracted from 030 patch
	((
EOF
cat "$work/rw_new.sh" >> "$work/test_rw.bash"
cat >> "$work/test_rw.bash" <<'EOF'
		delays_idx=(delays_idx+1)%bufferbloat_detection_window
	))

	(( sum_dl_delays == ref_sum_dl_delays )) || { echo "dl_delays mismatch at $idx" >&2; exit 1; }
	(( sum_ul_delays == ref_sum_ul_delays )) || { echo "ul_delays mismatch at $idx" >&2; exit 1; }
	(( sum_dl_owd_deltas_us == ref_sum_dl_owd )) || { echo "dl_owd mismatch at $idx" >&2; exit 1; }
	(( sum_ul_owd_deltas_us == ref_sum_ul_owd )) || { echo "ul_owd mismatch at $idx" >&2; exit 1; }
done
EOF

if bash -n "$work/test_rw.bash" && bash "$work/test_rw.bash"; then
	ok "rolling-window arithmetic matches v3.2.2 across wraparound samples"
else
	bad "rolling-window arithmetic mismatch"
fi

# Verify shaper call guards skip unchanged directions
cat > "$work/test_shaper.bash" <<'EOF'
#!/usr/bin/env bash
set -f -u -o pipefail
declare -A shaper_rate_kbps=([dl]=50000 [ul]=50000)
declare -A last_shaper_rate_kbps=([dl]=50000 [ul]=50000)
calls=""
set_shaper_rate() {
	calls="${calls}${1},"
	last_shaper_rate_kbps[$1]=${shaper_rate_kbps[$1]}
}
run_guards() {
EOF
cat "$work/shaper_guard.sh" >> "$work/test_shaper.bash"
cat >> "$work/test_shaper.bash" <<'EOF'
	return 0
}
# Unchanged -> 0 calls
run_guards
[ -z "$calls" ] || { echo "unexpected call when unchanged: $calls" >&2; exit 1; }
# Only dl changes -> only dl called
shaper_rate_kbps[dl]=40000
run_guards
[ "$calls" = "dl," ] || { echo "expected dl, got: $calls" >&2; exit 1; }
# Unchanged again -> still only dl,
run_guards
[ "$calls" = "dl," ] || { echo "unexpected second call: $calls" >&2; exit 1; }
# Both change -> both called
shaper_rate_kbps[dl]=45000 shaper_rate_kbps[ul]=30000
run_guards
[ "$calls" = "dl,dl,ul," ] || { echo "expected dl,dl,ul, got: $calls" >&2; exit 1; }
EOF

if bash -n "$work/test_shaper.bash" && bash "$work/test_shaper.bash"; then
	ok "shaper call guards skip unchanged rates and call only changed directions"
else
	bad "shaper call guards failed"
fi

# Verify direct LOAD / DATA / SUMMARY call sites in patch preserve exact field counts
for spec in "LOAD:5" "DATA:28" "SUMMARY:10"; do
	kind=${spec%%:*}
	want_n=${spec##*:}
	line=$(awk -v k="log_msg \"$kind\"" '$0 ~ /^\+/ && index($0, k) { print substr($0, 2); exit }' "$patch_file")
	got_n=$(printf '%s' "$line" | awk -F'; ' '{ print NF }')
	if [ -n "$line" ] && [ "$got_n" -eq "$want_n" ]; then
		ok "$kind payload preserves exact $want_n fields"
	else
		bad "$kind payload field count mismatch: want $want_n, got ${got_n:-0}"
	fi
done

# Tripwire: patch context was cut against one upstream version.
pkg_version=$(awk -F: '/^PKG_VERSION:=/ { sub(/^=/, "", $2); print $2; exit }' "$makefile")
if [ "$pkg_version" = "$patched_version" ]; then
	ok "PKG_VERSION still $patched_version, patch context valid"
else
	bad "PKG_VERSION moved $patched_version -> $pkg_version: re-check whether upstream ships PR #431/#433"
fi

printf '\n%d passed, %d failed\n' "$pass" "$fail"
[ "$fail" -eq 0 ] || exit 1
