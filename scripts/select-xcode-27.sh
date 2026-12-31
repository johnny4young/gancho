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

# Assign channel preference: GA (3) > Release Candidate (2) > Beta/Seed (1).
channel_rank() {
	local name="$1"
	local ver_line="$2"
	local lower_name lower_ver

	lower_name="$(printf '%s' "$name" | tr '[:upper:]' '[:lower:]')"
	lower_ver="$(printf '%s' "$ver_line" | tr '[:upper:]' '[:lower:]')"

	case "$lower_ver" in
		*"release candidate"* | *" rc"*)
			printf '2\n'
			return 0
			;;
		*beta* | *seed*)
			printf '1\n'
			return 0
			;;
	esac

	case "$lower_name" in
		*release_candidate* | *_rc* | *-rc* | *"release candidate"*)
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

# Return 0 if candidate A (major minor patch rank) outranks B.
is_better_candidate() {
	local a_maj="$1" a_min="$2" a_pat="$3" a_rank="$4"
	local b_maj="$5" b_min="$6" b_pat="$7" b_rank="$8"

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
	if [ "$a_rank" -ne "$b_rank" ]; then
		[ "$a_rank" -gt "$b_rank" ]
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

	ver="$(printf '%s\n' "$output" | sed -n '1p' | tr -d '\r')"
	build="$(printf '%s\n' "$output" | sed -n '2s/^Build version[[:space:]]*//p' | tr -d '\r')"

	if [[ ! "$ver" =~ ^Xcode[[:space:]]+27\. ]]; then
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
	local entry canon prev dup output ver_line base rank
	local maj min pat
	local best_path="" best_maj=0 best_min=0 best_pat=0 best_rank=0
	local seen=()
	local ver_re='^Xcode[[:space:]]+(27)\.([0-9]+)(\.([0-9]+))?'

	if [ ! -d "$apps_dir" ]; then
		printf '::error::Applications directory does not exist: %s\n' "$apps_dir" >&2
		return 1
	fi

	while IFS= read -r -d '' entry; do
		canon="$(realpath "$entry" 2>/dev/null || true)"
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
		if [[ ! "$ver_line" =~ $ver_re ]]; then
			continue
		fi

		maj="${BASH_REMATCH[1]}"
		min="${BASH_REMATCH[2]}"
		pat="${BASH_REMATCH[4]:-0}"
		base="$(basename "$canon")"
		rank="$(channel_rank "$base" "$ver_line")"

		if [ -z "$best_path" ] || is_better_candidate "$maj" "$min" "$pat" "$rank" \
			"$best_maj" "$best_min" "$best_pat" "$best_rank"; then
			best_path="$canon"
			best_maj="$maj"
			best_min="$min"
			best_pat="$pat"
			best_rank="$rank"
		fi
	done < <(find "$apps_dir" -maxdepth 1 \( -type d -o -type l \) -name 'Xcode_27*.app' -print0)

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

self_test() {
	local tmp_dir=""
	tmp_dir="$(mktemp -d "${TMPDIR:-/tmp}/select-xcode-27.XXXXXX")"
	trap 'rm -rf "${tmp_dir:-}"' EXIT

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
	expected_canon="$(realpath "$sym_dir/Xcode_27.3_Release_Candidate.app")"
	assert_eq "$expected_canon" "$sym_selected" "symlink dedup canonical path"
	sym_calls="$(wc -l <"$counter" | tr -d ' ')"
	assert_eq "1" "$sym_calls" "symlink dedup xcodebuild call count"

	# 4. GA beats RC on exact version tie
	local tie_dir="$tmp_dir/tie"
	mkdir -p "$tie_dir"
	make_fake_xcode "$tie_dir/Xcode_27.2_Release_Candidate.app" "Xcode 27.2" "27B10"
	make_fake_xcode "$tie_dir/Xcode_27.2.app" "Xcode 27.2" "27B12"
	local tie_selected
	tie_selected="$(select_xcode_27 "$tie_dir")"
	assert_eq "$(realpath "$tie_dir/Xcode_27.2.app")" "$tie_selected" "GA over RC tie-break"

	# 5. Higher RC beats lower GA
	local rc_dir="$tmp_dir/higher-rc"
	mkdir -p "$rc_dir"
	make_fake_xcode "$rc_dir/Xcode_27.1.app" "Xcode 27.1" "27A40"
	make_fake_xcode "$rc_dir/Xcode_27.3_Release_Candidate.app" "Xcode 27.3" "27C47"
	local rc_selected
	rc_selected="$(select_xcode_27 "$rc_dir")"
	assert_eq "$(realpath "$rc_dir/Xcode_27.3_Release_Candidate.app")" "$rc_selected" "higher RC over lower GA"

	# 6. Patch version beats minor without patch
	local patch_dir="$tmp_dir/patch"
	mkdir -p "$patch_dir"
	make_fake_xcode "$patch_dir/Xcode_27.3.app" "Xcode 27.3" "27C47"
	make_fake_xcode "$patch_dir/Xcode_27.3.1.app" "Xcode 27.3.1" "27C55"
	local patch_selected
	patch_selected="$(select_xcode_27 "$patch_dir")"
	assert_eq "$(realpath "$patch_dir/Xcode_27.3.1.app")" "$patch_selected" "patch version ordering"

	# 7. RC beats Beta on exact version tie
	local beta_dir="$tmp_dir/beta"
	mkdir -p "$beta_dir"
	make_fake_xcode "$beta_dir/Xcode_27.4_beta.app" "Xcode 27.4" "27D1"
	make_fake_xcode "$beta_dir/Xcode_27.4_Release_Candidate.app" "Xcode 27.4" "27D9"
	local beta_selected
	beta_selected="$(select_xcode_27 "$beta_dir")"
	assert_eq "$(realpath "$beta_dir/Xcode_27.4_Release_Candidate.app")" "$beta_selected" "RC over Beta tie-break"

	# 8. Single-line version formatting
	local formatted line_count
	formatted="$(format_bundle_version "$rc_dir/Xcode_27.3_Release_Candidate.app")"
	assert_eq "Xcode 27.3 (27C47)" "$formatted" "single-line version formatting"
	line_count="$(printf '%s\n' "$formatted" | wc -l | tr -d ' ')"
	assert_eq "1" "$line_count" "formatted version line count"

	# 9. --format-version rejects non-27 bundle
	if format_bundle_version "$empty_dir/Xcode_26.6.app" >/dev/null 2>&1; then
		printf '✗ format_bundle_version unexpectedly accepted Xcode 26.6\n' >&2
		exit 1
	fi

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
