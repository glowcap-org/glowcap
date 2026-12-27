#!/usr/bin/env bash
# Prove that a release tarball works from an extracted, off-tree checkout.

set -euo pipefail

if [[ $# -ne 4 ]]; then
	printf 'usage: c-sdk-pack-smoke.sh TARBALL STATIC_NAMES SHARED_NAMES HEADERS\n' >&2
	exit 2
fi

archive=$1
read -r -a static_names <<<"$2"
read -r -a shared_names <<<"$3"
read -r -a header_names <<<"$4"
if [[ ! -f $archive ]]; then
	printf 'c-sdk-pack-smoke: archive not found: %s\n' "$archive" >&2
	exit 1
fi
if ! command -v cc >/dev/null 2>&1; then
	printf 'c-sdk-pack-smoke: a native C compiler is required to compile the consumers\n' >&2
	exit 1
fi

archive_dir=$(CDPATH='' cd -- "$(dirname -- "$archive")" && pwd)
archive_name=$(basename -- "$archive")
case $archive_name in
	*.tar.gz) ;;
	*)
		printf 'c-sdk-pack-smoke: expected a .tar.gz archive: %s\n' "$archive_name" >&2
		exit 1
		;;
esac

if [[ ! -f $archive_dir/SHA256SUMS ]]; then
	printf 'c-sdk-pack-smoke: checksum manifest not found beside %s\n' "$archive_name" >&2
	exit 1
fi
if command -v sha256sum >/dev/null 2>&1; then
	(cd "$archive_dir" && sha256sum -c SHA256SUMS)
else
	(cd "$archive_dir" && shasum -a 256 -c SHA256SUMS)
fi

workdir=$(mktemp -d "${TMPDIR:-/tmp}/glowcap-c-sdk-pack.XXXXXX")
trap 'rm -rf -- "$workdir"' EXIT
repo_root=$(CDPATH='' cd -- "$(dirname -- "$0")/../.." && pwd)
. "$repo_root/tools/c-abi/archive-hygiene.sh"
if ! archive_hygiene_check "$archive_dir/$archive_name" ""; then
	printf 'c-sdk-pack-smoke: refusing unsafe release archive\n' >&2
	exit 1
fi
# Extract under the same locale and option set the listing validator saw.
# An untrusted inherited TAR_OPTIONS must not hide a member from one operation or
# redirect the other, and archive ownership never crosses this boundary.
LC_ALL=C TAR_OPTIONS="" tar -xzf "$archive_dir/$archive_name" -C "$workdir" --no-same-owner

if [[ ! -f $workdir/PROVENANCE.md ]]; then
	printf 'c-sdk-pack-smoke: missing project provenance disclosure: PROVENANCE.md\n' >&2
	exit 1
fi
if ! cmp -s "$repo_root/PROVENANCE.md" "$workdir/PROVENANCE.md"; then
	printf 'c-sdk-pack-smoke: packaged PROVENANCE.md differs from the release source\n' >&2
	exit 1
fi

if [[ ! -s $workdir/share/glowcap/DEPENDENCY-NOTICES.txt ]]; then
	printf 'c-sdk-pack-smoke: missing dependency notices\n' >&2
	exit 1
fi

readonly include_dir=$workdir/include
readonly lib_dir=$workdir/lib

validate_identifier() {
	local kind=$1
	local name=$2
	if [[ ! $name =~ ^[a-z0-9_]+$ ]]; then
		printf 'c-sdk-pack-smoke: invalid %s name: %s\n' "$kind" "$name" >&2
		exit 1
	fi
}

for header in "${header_names[@]}"; do
	if [[ ! $header =~ ^[a-z0-9_]+\.h$ ]]; then
		printf 'c-sdk-pack-smoke: invalid header name: %s\n' "$header" >&2
		exit 1
	fi
	if [[ ! -f $include_dir/$header ]]; then
		printf 'c-sdk-pack-smoke: missing public header: include/%s\n' "$header" >&2
		exit 1
	fi
done

write_consumer() {
	local destination=$1
	shift
	local has_version=0
	local name transport
	for name in "$@"; do
		validate_identifier library "$name"
		if [[ $name == glowcap_ocapn ]]; then
			has_version=1
		fi
	done
	{
		printf '#include <stddef.h>\n#include <stdint.h>\n'
		for header in "${header_names[@]}"; do
			printf '#include "%s"\n' "$header"
		done
		printf '%s\n' 'int main(void) {'
		if [[ $has_version -eq 1 ]]; then
			printf '%s\n' \
				'    uint32_t major = UINT32_MAX;' \
				'    uint32_t minor = UINT32_MAX;' \
				'    uint32_t patch = UINT32_MAX;'
		fi
		printf '%s\n' \
			'    volatile uint64_t fingerprints = 0;' \
			'    volatile size_t errors = 0;'
		for name in "$@"; do
			case $name in
				glowcap_ocapn)
					printf '%s\n' '    glowcap_abi_version(&major, &minor, &patch);'
					printf '%s\n' '    fingerprints ^= glowcap_ocapn_archive_fingerprint();'
					;;
				glowcap_host)
					printf '%s\n' \
						'    errors += glowcap_host_last_error(NULL, 0);' \
						'    fingerprints ^= glowcap_host_archive_fingerprint();'
					;;
				glowcap_driver)
					printf '%s\n' \
						'    errors += glowcap_driver_last_error(NULL, 0);' \
						'    fingerprints ^= glowcap_driver_archive_fingerprint();'
					;;
				glowcap_loam | glowcap_loam_lmdb | glowcap_loam_sqlite | glowcap_loam_volatile)
					printf '    errors += %s_last_error(NULL, 0);\n' "$name"
					printf '    fingerprints ^= %s_archive_fingerprint();\n' "$name"
					;;
				glowcap_net_transport_*)
					transport=${name#glowcap_net_transport_}
					printf '    fingerprints ^= glowcap_%s_archive_fingerprint();\n' "$transport"
					;;
				*)
					printf 'c-sdk-pack-smoke: no safe consumer probe for library: %s\n' "$name" >&2
					exit 1
					;;
			esac
		done
		printf '%s\n' \
			'    (void)fingerprints;' \
			'    (void)errors;'
		if [[ $has_version -eq 1 ]]; then
			printf '%s\n' \
				'    return major != GLOWCAP_VERSION_MAJOR ||' \
				'           minor != GLOWCAP_VERSION_MINOR ||' \
				'           patch != GLOWCAP_VERSION_PATCH;'
		else
			printf '%s\n' '    return 0;'
		fi
		printf '%s\n' '}'
	} >"$destination"
}

static_archives=()
for name in "${static_names[@]}"; do
	validate_identifier library "$name"
	static_archives+=("$lib_dir/lib$name.a")
done
shared_archives=()
for name in "${shared_names[@]}"; do
	validate_identifier library "$name"
	shared_archives+=("-l$name")
done

manifest_has() {
	local wanted=$1
	shift
	local name
	for name in "$@"; do
		if [[ $name == "$wanted" ]]; then
			return 0
		fi
	done
	return 1
}
if ! manifest_has glowcap_ocapn "${static_names[@]}"; then
	printf 'c-sdk-pack-smoke: static manifest omits libglowcap_ocapn\n' >&2
	exit 1
fi
if ! manifest_has glowcap_ocapn "${shared_names[@]}"; then
	printf 'c-sdk-pack-smoke: shared manifest omits libglowcap_ocapn\n' >&2
	exit 1
fi

case $(uname -s) in
	Linux)
		native_libraries=(-ldl -lpthread -lm)
		loader_variable=LD_LIBRARY_PATH
		shared_suffix=.so
		;;
	Darwin)
		native_libraries=(-lpthread -lm)
		loader_variable=DYLD_LIBRARY_PATH
		shared_suffix=.dylib
		;;
	*)
		printf 'c-sdk-pack-smoke: unsupported host OS: %s\n' "$(uname -s)" >&2
		exit 1
		;;
esac

for library in "${static_archives[@]}"; do
	if [[ ! -f $library ]]; then
		printf 'c-sdk-pack-smoke: missing static archive: %s\n' "${library#"$workdir/"}" >&2
		exit 1
	fi
done
for name in "${shared_names[@]}"; do
	if [[ ! -f $lib_dir/lib$name$shared_suffix ]]; then
		printf 'c-sdk-pack-smoke: missing shared library: lib/lib%s%s\n' "$name" "$shared_suffix" >&2
		exit 1
	fi
done

write_consumer "$workdir/shared-consumer.c" "${shared_names[@]}"

# Each archive must work alone, and sibling ABI archives must compose for a
# consumer that uses several tiers. Native cc supplies no implicit Zig runtime.
for name in "${static_names[@]}"; do
	write_consumer "$workdir/static-$name-consumer.c" "$name"
	cc -std=c11 -Wall -Wextra -Werror -I"$include_dir" \
		"$workdir/static-$name-consumer.c" "$lib_dir/lib$name.a" "${native_libraries[@]}" \
		-o "$workdir/static-$name-consumer"
	"$workdir/static-$name-consumer"
done

write_consumer "$workdir/static-consumer.c" "${static_names[@]}"
cc -std=c11 -Wall -Wextra -Werror -I"$include_dir" \
	"$workdir/static-consumer.c" "${static_archives[@]}" "${native_libraries[@]}" \
	-o "$workdir/static-consumer"
"$workdir/static-consumer"

cc -std=c11 -Wall -Wextra -Werror -I"$include_dir" \
	"$workdir/shared-consumer.c" -L"$lib_dir" \
	"${shared_archives[@]}" "${native_libraries[@]}" -o "$workdir/shared-consumer"
env "$loader_variable=$lib_dir" "$workdir/shared-consumer"

printf 'c-sdk-pack-smoke: individual and combined static consumers and shared consumer passed\n'
