#!/usr/bin/env bash
# Deterministically select the highest installed Xcode 27 bundle.
# Compatible with macOS /bin/bash 3.2 (no declare -A, no mapfile).
set -euo pipefail

usage() {
	cat >&2 <<EOF
Usage: $0 [--apps-dir <dir>]
       $0 --format-version <xcode-app-bundle>
       $0 --self-test
EOF
}

# Normalize a non-negative integer string for safe Bash 3.2 comparison (<=9 digits).
normalize_uint() {
	local raw="$1"
	local trimmed=""

	[[ "$raw" =~ ^[0-9]+$ ]] || return 1
	trimmed="$(printf '%s' "$raw" | sed 's/^0*//')"
	[ -n "$trimmed" ] || trimmed="0"
	[ "${#trimmed}" -le 9 ] || return 1
	printf '%s\n' "$trimmed"
}

# Return 0 if string A sorts strictly after B in the C locale.
c_str_gt() {
	local a="$1" b="$2"
	(
		LC_ALL=C
		[[ "$a" > "$b" ]]
	)
}

# Assign channel preference: GA (3) > Release Candidate (2) > Beta/Seed (1).
channel_rank() {
	local name="$1"
	local ver_line="$2"
	local lower_name lower_ver

	lower_name="$(printf '%s' "$name" | tr '[:upper:]' '[:lower:]')"
	lower_ver="$(printf '%s' "$ver_line" | tr '[:upper:]' '[:lower:]')"

	case "$lower_ver" in
		*"release candidate"* | *release-candidate* | *release.candidate* | *release_candidate* | *" rc"* | *_rc* | *-rc* | *.rc*)
			printf '2\n'
			return 0
			;;
		*beta* | *seed*)
			printf '1\n'
			return 0
			;;
	esac

	case "$lower_name" in
		*release_candidate* | *release-candidate* | *release.candidate* | *"release candidate"* | *_rc* | *-rc* | *.rc*)
			printf '2\n'
			return 0
			;;
		*beta* | *seed*)
			printf '1\n'
			return 0
			;;
		*)
			printf '3\n'
			return 0
			;;
	esac
}

# Extract optional pre-release sequence number (e.g. "Beta 10" -> 10, "rc2" -> 2).
channel_number() {
	local name="$1"
	local ver_line="$2"
	local lower_ver lower_name num
	local re='(release[._[:space:]-]*candidate|rc|beta|seed)[._[:space:]-]*([0-9]+)'

	lower_ver="$(printf '%s' "$ver_line" | tr '[:upper:]' '[:lower:]')"
	lower_name="$(printf '%s' "$name" | tr '[:upper:]' '[:lower:]')"

	if [[ "$lower_ver" =~ $re ]]; then
		num="$(normalize_uint "${BASH_REMATCH[2]}" 2>/dev/null || printf '0\n')"
		printf '%s\n' "$num"
		return 0
	fi
	if [[ "$lower_name" =~ $re ]]; then
		num="$(normalize_uint "${BASH_REMATCH[2]}" 2>/dev/null || printf '0\n')"
		printf '%s\n' "$num"
		return 0
	fi
	printf '0\n'
}

# Return 0 if candidate A outranks B.
# Tuple order: (maj, min, pat, rev, rank, chan_num, build, canon_path).
is_better_candidate() {
	local a_maj="$1" a_min="$2" a_pat="$3" a_rev="$4" a_rank="$5" a_cnum="$6" a_build="$7" a_path="$8"
	local b_maj="$9" b_min="${10}" b_pat="${11}" b_rev="${12}" b_rank="${13}" b_cnum="${14}" b_build="${15}" b_path="${16}"

	if [ "$a_maj" -ne "$b_maj" ]; then
		[ "$a_maj" -gt "$b_maj" ]
		return
	fi
	if [ "$a_min" -ne "$b_min" ]; then
		[ "$a_min" -gt "$b_min" ]
		return
	fi
	if [ "$a_pat" -ne "$b_pat" ]; then
		[ "$a_pat" -gt "$b_pat" ]
		return
	fi
	if [ "$a_rev" -ne "$b_rev" ]; then
		[ "$a_rev" -gt "$b_rev" ]
		return
	fi
	if [ "$a_rank" -ne "$b_rank" ]; then
		[ "$a_rank" -gt "$b_rank" ]
		return
	fi
	if [ "$a_cnum" -ne "$b_cnum" ]; then
		[ "$a_cnum" -gt "$b_cnum" ]
		return
	fi
	if [ "$a_build" != "$b_build" ]; then
		c_str_gt "$a_build" "$b_build"
		return
	fi
	if [ "$a_path" != "$b_path" ]; then
		c_str_gt "$a_path" "$b_path"
		return
	fi
	return 1
}

query_xcode_version() {
	local bundle="$1"
	local dev_dir="$bundle/Contents/Developer"
	local xcodebuild_bin="$dev_dir/usr/bin/xcodebuild"

	[ -x "$xcodebuild_bin" ] || return 1
	DEVELOPER_DIR="$dev_dir" "$xcodebuild_bin" -version
}

format_version_output() {
	local output="$1"
	local ver build
	local ver_re='^Xcode[[:space:]]+27\.[0-9]+(\.[0-9]+){0,2}([[:space:]]|$)'

	ver="$(printf '%s\n' "$output" | sed -n '1p' | tr -d '\r')"
	build="$(printf '%s\n' "$output" | sed -n '2s/^Build version[[:space:]]*//p' | tr -d '\r')"

	if [[ ! "$ver" =~ $ver_re ]]; then
		return 1
	fi

	if [ -n "$build" ]; then
		printf '%s (%s)\n' "$ver" "$build"
	else
		printf '%s\n' "$ver"
	fi
}

format_bundle_version() {
	local bundle="$1"
	local output formatted

	case "$bundle" in
		*$'\n'* | *$'\r'*)
			printf '::error::Bundle path contains a newline character\n' >&2
			return 1
			;;
	esac

	if ! output="$(query_xcode_version "$bundle")"; then
		printf '::error::Failed to query xcodebuild -version for %s\n' "$bundle" >&2
		return 1
	fi

	if ! formatted="$(format_version_output "$output")"; then
		printf '::error::Bundle %s is not Xcode 27: %s\n' "$bundle" "$(printf '%s\n' "$output" | sed -n '1p')" >&2
		return 1
	fi

	printf '%s\n' "$formatted"
}

select_xcode_27() {
	local apps_dir="$1"
	local search_dir="$apps_dir"
	local entry canon prev dup output ver_line build base rank cnum
	local maj min pat rev
	local best_path="" best_maj=0 best_min=0 best_pat=0 best_rev=0 best_rank=0 best_cnum=0 best_build=""
	local seen=()
	local ver_re='^Xcode[[:space:]]+(27)\.([0-9]+)(\.([0-9]+))?(\.([0-9]+))?([[:space:]]|$)'

	case "$search_dir" in
		-*) search_dir="./$search_dir" ;;
	esac

	if [ ! -d "$search_dir" ]; then
		printf '::error::Applications directory does not exist: %s\n' "$apps_dir" >&2
		return 1
	fi

	while IFS= read -r -d '' entry; do
		case "$entry" in
			*$'\n'* | *$'\r'*) continue ;;
		esac

		canon="$(realpath -- "$entry" 2>/dev/null || true)"
		case "$canon" in
			*$'\n'* | *$'\r'*) continue ;;
		esac
		[ -n "$canon" ] && [ -d "$canon" ] || continue

		dup=0
		if [ "${#seen[@]}" -gt 0 ]; then
			for prev in "${seen[@]}"; do
				if [ "$prev" = "$canon" ]; then
					dup=1
					break
				fi
			done
		fi
		[ "$dup" -eq 0 ] || continue
		seen+=("$canon")

		output="$(query_xcode_version "$canon" 2>/dev/null || true)"
		[ -n "$output" ] || continue

		ver_line="$(printf '%s\n' "$output" | sed -n '1p' | tr -d '\r')"
		build="$(printf '%s\n' "$output" | sed -n '2s/^Build version[[:space:]]*//p' | tr -d '\r')"
		if [[ ! "$ver_line" =~ $ver_re ]]; then
			continue
		fi

		maj="$(normalize_uint "${BASH_REMATCH[1]}" 2>/dev/null || true)"
		min="$(normalize_uint "${BASH_REMATCH[2]}" 2>/dev/null || true)"
		pat="$(normalize_uint "${BASH_REMATCH[4]:-0}" 2>/dev/null || true)"
		rev="$(normalize_uint "${BASH_REMATCH[6]:-0}" 2>/dev/null || true)"
		if [ -z "$maj" ] || [ -z "$min" ] || [ -z "$pat" ] || [ -z "$rev" ]; then
			continue
		fi

		base="$(basename "$canon")"
		rank="$(channel_rank "$base" "$ver_line")"
		cnum="$(channel_number "$base" "$ver_line")"

		if [ -z "$best_path" ] || is_better_candidate \
			"$maj" "$min" "$pat" "$rev" "$rank" "$cnum" "$build" "$canon" \
			"$best_maj" "$best_min" "$best_pat" "$best_rev" "$best_rank" "$best_cnum" "$best_build" "$best_path"; then
			best_path="$canon"
			best_maj="$maj"
			best_min="$min"
			best_pat="$pat"
			best_rev="$rev"
			best_rank="$rank"
			best_cnum="$cnum"
			best_build="$build"
		fi
	done < <(find "$search_dir" -maxdepth 1 \( -type d -o -type l \) -name 'Xcode_27*.app' -print0)

	if [ -z "$best_path" ]; then
		printf '::error::No Xcode 27 bundle found in %s\n' "$apps_dir" >&2
		return 1
	fi

	printf '%s\n' "$best_path"
}

make_fake_xcode() {
	local dir="$1"
	local version_text="$2"
	local build_text="$3"
	local counter_file="${4:-}"
	local bin_dir="$dir/Contents/Developer/usr/bin"

	mkdir -p "$bin_dir"
	{
		printf '#!/usr/bin/env bash\n'
		if [ -n "$counter_file" ]; then
			printf 'printf "1\\n" >> %q\n' "$counter_file"
		fi
		printf "printf '%%s\\n' %q\n" "$version_text"
		if [ -n "$build_text" ]; then
			printf "printf 'Build version %%s\\n' %q\n" "$build_text"
		fi
	} >"$bin_dir/xcodebuild"
	chmod +x "$bin_dir/xcodebuild"
}

assert_eq() {
	local expected="$1"
	local actual="$2"
	local label="$3"
	if [ "$expected" != "$actual" ]; then
		printf '✗ %s: expected [%s], got [%s]\n' "$label" "$expected" "$actual" >&2
		exit 1
	fi
}

# Top-level so the EXIT trap still sees it after self_test returns in Bash 3.2.
self_test_tmp_dir=""

self_test() {
	self_test_tmp_dir="$(mktemp -d "${TMPDIR:-/tmp}/select-xcode-27.XXXXXX")"
	trap 'rm -rf "${self_test_tmp_dir:-}"' EXIT
	local tmp_dir="$self_test_tmp_dir"

	# 1. Missing Xcode 27 fails with ::error::
	local empty_dir="$tmp_dir/empty"
	mkdir -p "$empty_dir"
	make_fake_xcode "$empty_dir/Xcode_26.6.app" "Xcode 26.6" "26F55"
	local err_out=""
	if err_out="$(select_xcode_27 "$empty_dir" 2>&1)"; then
		printf '✗ empty apps dir unexpectedly succeeded\n' >&2
		exit 1
	fi
	case "$err_out" in
		*::error::*) ;;
		*)
			printf '✗ missing ::error:: on stderr when no Xcode 27 found: %s\n' "$err_out" >&2
			exit 1
			;;
	esac

	# 2. Mislabeled Xcode_27.0.app reporting Xcode 26.6 is rejected
	local mislabeled_dir="$tmp_dir/mislabeled"
	mkdir -p "$mislabeled_dir"
	make_fake_xcode "$mislabeled_dir/Xcode_27.0.app" "Xcode 26.6" "26F55"
	if select_xcode_27 "$mislabeled_dir" >/dev/null 2>&1; then
		printf '✗ mislabeled non-27 bundle unexpectedly succeeded\n' >&2
		exit 1
	fi

	# 3. Symlink deduplication queries real bundle only once
	local sym_dir="$tmp_dir/symlink"
	local counter="$tmp_dir/calls.txt"
	mkdir -p "$sym_dir"
	: >"$counter"
	make_fake_xcode "$sym_dir/Xcode_27.3_Release_Candidate.app" "Xcode 27.3" "27C47" "$counter"
	ln -s "Xcode_27.3_Release_Candidate.app" "$sym_dir/Xcode_27.3.app"
	ln -s "Xcode_27.3_Release_Candidate.app" "$sym_dir/Xcode_27.3.0.app"
	local sym_selected sym_calls expected_canon
	sym_selected="$(select_xcode_27 "$sym_dir")"
	expected_canon="$(realpath -- "$sym_dir/Xcode_27.3_Release_Candidate.app")"
	assert_eq "$expected_canon" "$sym_selected" "symlink dedup canonical path"
	sym_calls="$(wc -l <"$counter" | tr -d ' ')"
	assert_eq "1" "$sym_calls" "symlink dedup xcodebuild call count"

	# 4. GA beats RC on exact version tie (including hyphen, dot, and .rc variants)
	local tie_dir="$tmp_dir/tie"
	mkdir -p "$tie_dir"
	make_fake_xcode "$tie_dir/Xcode_27.2_Release_Candidate.app" "Xcode 27.2" "27B10"
	make_fake_xcode "$tie_dir/Xcode_27.2-release-candidate.app" "Xcode 27.2" "27B11"
	make_fake_xcode "$tie_dir/Xcode_27.2.release.candidate.app" "Xcode 27.2" "27B12"
	make_fake_xcode "$tie_dir/Xcode_27.2.rc1.app" "Xcode 27.2" "27B13"
	make_fake_xcode "$tie_dir/Xcode_27.2.app" "Xcode 27.2" "27B09"
	assert_eq "$(realpath -- "$tie_dir/Xcode_27.2.app")" "$(select_xcode_27 "$tie_dir")" "GA over RC variants tie-break"

	assert_eq "2" "$(channel_rank "Xcode_27.2-release-candidate.app" "Xcode 27.2")" "release-candidate rank"
	assert_eq "2" "$(channel_rank "Xcode_27.2.release.candidate.app" "Xcode 27.2")" "release.candidate rank"
	assert_eq "2" "$(channel_rank "Xcode_27.2.rc1.app" "Xcode 27.2")" ".rc rank"

	# 5. Higher RC beats lower GA
	local rc_dir="$tmp_dir/higher-rc"
	mkdir -p "$rc_dir"
	make_fake_xcode "$rc_dir/Xcode_27.1.app" "Xcode 27.1" "27A40"
	make_fake_xcode "$rc_dir/Xcode_27.3_Release_Candidate.app" "Xcode 27.3" "27C47"
	assert_eq "$(realpath -- "$rc_dir/Xcode_27.3_Release_Candidate.app")" "$(select_xcode_27 "$rc_dir")" "higher RC over lower GA"

	# 6. Patch and 4-part version ordering
	local patch_dir="$tmp_dir/patch"
	mkdir -p "$patch_dir"
	make_fake_xcode "$patch_dir/Xcode_27.3.app" "Xcode 27.3" "27C47"
	make_fake_xcode "$patch_dir/Xcode_27.3.1.app" "Xcode 27.3.1" "27C55"
	assert_eq "$(realpath -- "$patch_dir/Xcode_27.3.1.app")" "$(select_xcode_27 "$patch_dir")" "patch version ordering"

	local four_dir="$tmp_dir/four-part"
	mkdir -p "$four_dir"
	make_fake_xcode "$four_dir/Xcode_27.3.1.2.app" "Xcode 27.3.1.2" "27C56"
	make_fake_xcode "$four_dir/Xcode_27.3.1.9.app" "Xcode 27.3.1.9" "27C59"
	assert_eq "$(realpath -- "$four_dir/Xcode_27.3.1.9.app")" "$(select_xcode_27 "$four_dir")" "4-part version ordering"

	# 7. RC beats Beta on exact version tie; deterministic tie-breakers on beta number, build, and path
	local beta_dir="$tmp_dir/beta"
	mkdir -p "$beta_dir"
	make_fake_xcode "$beta_dir/Xcode_27.4_beta.app" "Xcode 27.4" "27D1"
	make_fake_xcode "$beta_dir/Xcode_27.4_Release_Candidate.app" "Xcode 27.4" "27D9"
	assert_eq "$(realpath -- "$beta_dir/Xcode_27.4_Release_Candidate.app")" "$(select_xcode_27 "$beta_dir")" "RC over Beta tie-break"

	local bnum_dir="$tmp_dir/beta-num"
	mkdir -p "$bnum_dir"
	make_fake_xcode "$bnum_dir/Xcode_27.4_beta_2.app" "Xcode 27.4 Beta 2" "27D2"
	make_fake_xcode "$bnum_dir/Xcode_27.4_beta_10.app" "Xcode 27.4 Beta 10" "27D1"
	assert_eq "$(realpath -- "$bnum_dir/Xcode_27.4_beta_10.app")" "$(select_xcode_27 "$bnum_dir")" "beta number tie-break"

	local build_tie_dir="$tmp_dir/build-tie"
	mkdir -p "$build_tie_dir"
	make_fake_xcode "$build_tie_dir/Xcode_27.5_a.app" "Xcode 27.5" "27E10"
	make_fake_xcode "$build_tie_dir/Xcode_27.5_b.app" "Xcode 27.5" "27E12"
	assert_eq "$(realpath -- "$build_tie_dir/Xcode_27.5_b.app")" "$(select_xcode_27 "$build_tie_dir")" "build version tie-break"

	local path_tie_dir="$tmp_dir/path-tie"
	mkdir -p "$path_tie_dir"
	make_fake_xcode "$path_tie_dir/Xcode_27.5_a.app" "Xcode 27.5" "27E10"
	make_fake_xcode "$path_tie_dir/Xcode_27.5_b.app" "Xcode 27.5" "27E10"
	assert_eq "$(realpath -- "$path_tie_dir/Xcode_27.5_b.app")" "$(select_xcode_27 "$path_tie_dir")" "canonical path tie-break"

	# 8. Single-line version formatting and malformed version rejection
	local formatted line_count
	formatted="$(format_bundle_version "$rc_dir/Xcode_27.3_Release_Candidate.app")"
	assert_eq "Xcode 27.3 (27C47)" "$formatted" "single-line version formatting"
	line_count="$(printf '%s\n' "$formatted" | wc -l | tr -d ' ')"
	assert_eq "1" "$line_count" "formatted version line count"

	if format_bundle_version "$empty_dir/Xcode_26.6.app" >/dev/null 2>&1; then
		printf '✗ format_bundle_version unexpectedly accepted Xcode 26.6\n' >&2
		exit 1
	fi
	if format_version_output $'Xcode 27.foo\nBuild version 27X1' >/dev/null 2>&1; then
		printf '✗ format_version_output unexpectedly accepted Xcode 27.foo\n' >&2
		exit 1
	fi

	# 9. Candidate directory name containing a newline is skipped
	local nl_dir="$tmp_dir/newline"
	local nl_bad=""
	nl_bad="$nl_dir/$(printf 'Xcode_27.9\nbad.app')"
	mkdir -p "$nl_dir"
	make_fake_xcode "$nl_bad" "Xcode 27.9" "27Z1"
	make_fake_xcode "$nl_dir/Xcode_27.1.app" "Xcode 27.1" "27A1"
	assert_eq "$(realpath -- "$nl_dir/Xcode_27.1.app")" "$(select_xcode_27 "$nl_dir")" "skip newline candidate"

	# 10. Leading-dash --apps-dir works under BSD and GNU find
	local dash_root="$tmp_dir/dash"
	mkdir -p "$dash_root/-dashdir"
	make_fake_xcode "$dash_root/-dashdir/Xcode_27.1.app" "Xcode 27.1" "27A1"
	local dash_selected
	dash_selected="$(cd "$dash_root" && select_xcode_27 "-dashdir")"
	assert_eq "$(realpath -- "$dash_root/-dashdir/Xcode_27.1.app")" "$dash_selected" "leading-dash apps-dir"

	# 11. Oversized minor version is rejected without integer overflow errors
	local huge_dir="$tmp_dir/huge"
	mkdir -p "$huge_dir"
	make_fake_xcode "$huge_dir/Xcode_27.999999999999999999999.app" "Xcode 27.999999999999999999999" "27H1"
	make_fake_xcode "$huge_dir/Xcode_27.1.app" "Xcode 27.1" "27A1"
	local huge_selected huge_err
	huge_err="$tmp_dir/huge.err"
	huge_selected="$(select_xcode_27 "$huge_dir" 2>"$huge_err")"
	assert_eq "$(realpath -- "$huge_dir/Xcode_27.1.app")" "$huge_selected" "skip oversized minor version"
	assert_eq "" "$(cat "$huge_err")" "no integer expression stderr on oversized minor"

	printf '✓ select-xcode-27 self-test passed\n'
}

main() {
	local apps_dir="/Applications"

	case "${1:-}" in
		"")
			select_xcode_27 "$apps_dir"
			;;
		--self-test)
			if [ "$#" -ne 1 ]; then
				usage
				exit 2
			fi
			self_test
			;;
		--apps-dir)
			if [ "$#" -ne 2 ]; then
				usage
				exit 2
			fi
			select_xcode_27 "$2"
			;;
		--format-version)
			if [ "$#" -ne 2 ]; then
				usage
				exit 2
			fi
			format_bundle_version "$2"
			;;
		*)
			usage
			exit 2
			;;
	esac
}

main "$@"
