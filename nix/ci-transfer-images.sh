#!/usr/bin/env bash
# Transfer the image outputs and their store references between CI jobs.
# The full Nix store is too large to archive in the runner's root filesystem.
set -euo pipefail

if [[ $# != 2 ]]; then
  echo "usage: ci-transfer-images.sh export|import DIRECTORY" >&2
  exit 2
fi

mode=$1
transfer_dir=$2

case "$mode" in
  export)
    mkdir -p "$transfer_dir"
    # testbed-images links every image and disk the testbed manifest names.
    images=$(nix build .#testbed-images --no-link --print-out-paths --print-build-logs)
    nix-store --query --requisites "$images" > "$transfer_dir/closure.txt"
    mapfile -t closure < "$transfer_dir/closure.txt"
    nix-store --export "${closure[@]}" > "$transfer_dir/images.nar"
    (
      cd "$transfer_dir"
      sha256sum images.nar > images.nar.sha256
    )
    du -h "$transfer_dir/images.nar"
    ;;
  import)
    (
      cd "$transfer_dir"
      sha256sum -c images.nar.sha256
    )
    # The artifact comes from this workflow's image job and has no Nix key.
    # setup-nix marks the runner as trusted so this local import is allowed.
    nix-store --option require-sigs false --import < "$transfer_dir/images.nar"
    mapfile -t closure < "$transfer_dir/closure.txt"
    nix-store --check-validity "${closure[@]}"
    ;;
  *)
    echo "unknown mode: $mode" >&2
    exit 2
    ;;
esac
