#!/usr/bin/env bash
set -euo pipefail

die() {
    printf '%s\n' "$*" >&2
    exit 1
}

upload_instructions() {
    cat <<'EOF'
The _source.changes files are UNSIGNED. Sign each file with the key registered
with Launchpad before uploading it.
  debsign -k <KEYID> <file>
  dput ppa:<user>/gameshield <file>
EOF
}

usage() {
    printf 'Usage: %s [--ppa N] [--no-orig] [codename ...]\n' "$0"
    printf '\nUbuntu targets (build all by default):\n'
    printf '  %s\n' "${target_table[@]}"
    cat <<'EOF'

Use --ppa N to set the PPA revision (default 1). Bump --ppa N for all targets
together for a new upload. The build preserves existing outputs.

The first upload of an upstream version includes the orig tarball (-sa).
Use --no-orig (-sd) once the PPA already has that tarball. After Launchpad
accepts an orig tarball, keep and reuse that exact file with its SHA-256
sidecar for every series and later revision of that upstream version.

Run from the repository root. The build uses upstream files from HEAD and
the current debian/ directory. Set the maintainer name and email in the
packaging metadata before building. Source package files go in the parent
directory.

EOF
    upload_instructions
}

readonly -a target_table=(jammy=22.04 noble=24.04 resolute=26.04 stonking=26.10)
declare -A releases=() selected=()
default_targets=()
for entry in "${target_table[@]}"; do
    target=${entry%=*}
    releases[$target]=${entry#*=}
    default_targets+=("$target")
done

ppa=1
orig_option=-sa
show_help=false
targets=()
while (($#)); do
    case $1 in
        --ppa)
            [[ ${2:-} =~ ^[1-9][0-9]*$ ]] || die '--ppa requires a positive integer.'
            ppa=$2
            shift 2
            ;;
        --no-orig)
            orig_option=-sd
            shift
            ;;
        --help)
            show_help=true
            shift
            ;;
        *)
            [[ $1 =~ ^[a-z]+$ && ${releases[$1]+known} ]] || die "Unknown Ubuntu target: $1"
            [[ ! ${selected[$1]+seen} ]] || die "Duplicate Ubuntu target: $1"
            selected[$1]=1
            targets+=("$1")
            shift
            ;;
    esac
done
if "$show_help"; then
    usage
    exit 0
fi
if ((${#targets[@]} == 0)); then
    targets=("${default_targets[@]}")
fi

changelog=debian/changelog
[[ -f $changelog && $(git rev-parse --show-toplevel) == "$(pwd -P)" ]] ||
    die 'Run this script from the repository root.'
command -v dpkg-buildpackage >/dev/null || die 'Install dpkg-dev to build source packages.'

exec {lock_fd}<..
flock -n "$lock_fd" || die 'Another PPA build is using the parent output directory.'

read -r header < "$changelog"
unreleased='^gameshield \(([0-9][0-9A-Za-z.+~]*)-1\) UNRELEASED(;.*)$'
[[ $header =~ $unreleased ]] || die 'Expected an UNRELEASED gameshield (<upstream>-1) changelog entry.'
upstream_version=${BASH_REMATCH[1]}
header_fields=${BASH_REMATCH[2]}

shopt -s nullglob
declare -A package_versions=()
for target in "${targets[@]}"; do
    version="$upstream_version-1~ppa$ppa~ubuntu${releases[$target]}"
    package_versions[$target]=$version
    existing=(../gameshield_"$version".* ../gameshield_"${version}_"*)
    if ((${#existing[@]})); then
        die "Output already exists: ${existing[0]}. Bump --ppa N for all targets together for a new upload."
    fi
done

maintainer=$(dpkg-parsechangelog -SMaintainer)
identity='^(.+[^[:space:]]|[^[:space:]])[[:space:]]+<([^[:space:]<>]+)>$'
[[ $maintainer =~ $identity ]] || die 'Set a full name and email in the top changelog entry.'

orig_name="gameshield_${upstream_version}.orig.tar.gz"
checksum="$orig_name.sha256"
work_dir=$(mktemp -d ../.gameshield-ppa.XXXXXXXX)
trap 'rm -rf -- "$work_dir"' EXIT
trap 'exit 129' HUP
trap 'exit 130' INT
trap 'exit 143' TERM

if [[ -e ../$orig_name || -L ../$orig_name ]]; then
    [[ -f ../$orig_name && -f ../$checksum ]] ||
        die "The orig tarball and SHA-256 sidecar must both be available: ../$orig_name and ../$checksum"
    actual=$(cd .. && sha256sum -- "$orig_name")
    [[ $(< "../$checksum") == "$actual" ]] || die "SHA-256 mismatch for ../$orig_name"
else
    git archive --format=tar --prefix="gameshield-$upstream_version/" "v$upstream_version" |
        gzip -n -9 > "$work_dir/$orig_name"
    actual=$(cd "$work_dir" && sha256sum -- "$orig_name")
    if [[ -e ../$checksum || -L ../$checksum ]]; then
        # A previous run may have stopped after publishing the sidecar.
        [[ -f ../$checksum && $(< "../$checksum") == "$actual" ]] ||
            die "SHA-256 mismatch for ../$checksum. Restore the matching orig tarball."
    else
        printf '%s\n' "$actual" > "$work_dir/$checksum"
        ln -T -- "$work_dir/$checksum" "../$checksum"
    fi
    ln -T -- "$work_dir/$orig_name" "../$orig_name"
fi

template="$work_dir/tree"
mkdir -- "$template"
git archive --format=tar HEAD -- . ':(exclude)debian' | tar -xf - -C "$template"
cp -a -- debian "$template/"

artifacts=()
changes=()
for target in "${targets[@]}"; do
    version=${package_versions[$target]}
    build_dir="$work_dir/$target"
    source_dir="$build_dir/gameshield-$upstream_version"
    mkdir -- "$build_dir"
    cp -a -- "$template" "$source_dir"
    cp -p -- "../$orig_name" "$build_dir/"
    {
        printf 'gameshield (%s) %s%s\n' "$version" "$target" "$header_fields"
        tail -n +2 -- "$template/$changelog"
    } > "$source_dir/$changelog"
    (cd "$source_dir" && dpkg-buildpackage -S "$orig_option" -d -us -uc)
    change_file="gameshield_${version}_source.changes"
    [[ -f $build_dir/$change_file ]] || die "Missing source package file: $change_file"
    artifacts+=("$build_dir/gameshield_$version".* "$build_dir/gameshield_${version}_"*)
    changes+=("../$change_file")
done

for artifact in "${artifacts[@]}"; do
    ln -T -- "$artifact" "../${artifact##*/}" ||
        die "Could not publish ${artifact##*/}. If output already exists, bump --ppa N for all targets together."
done

printf '\nSource changes files:\n'
printf '  %s\n' "${changes[@]}"
printf '\n'
upload_instructions
