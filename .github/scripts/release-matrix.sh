#!/usr/bin/env bash
# Copyright 2026 Chainguard, Inc.
# SPDX-License-Identifier: Apache-2.0
#
# Prints the release matrix as JSON. Each entry has the image and the
# runner from labels.runs-on in images/<image>/metadata.yaml.
#
# Usage: release-matrix.sh [image]
# With no image, the matrix has every image that has a locked_config.json.

set -euo pipefail

allowed_runners=(ubuntu-latest ubuntu-latest-16-cores)
default_runner=ubuntu-latest

runner_for() {
  local image="$1" file="images/$1/metadata.yaml" runner=""
  if [[ -f "${file}" ]]; then
    runner=$(yq -r '.labels."runs-on" // ""' "${file}") || return 1
  fi
  for allowed in "${allowed_runners[@]}"; do
    if [[ "${runner}" == "${allowed}" ]]; then
      echo "${runner}"
      return
    fi
  done
  if [[ -n "${runner}" ]]; then
    echo "::warning::${image}: labels.runs-on is not an allowed runner, using ${default_runner}" >&2
  fi
  echo "${default_runner}"
}

if [[ -n "${1:-}" ]]; then
  images=("$1")
else
  mapfile -t images < <(find images -mindepth 2 -maxdepth 2 -name locked_config.json | cut -d/ -f2 | sort -u | shuf)
fi

for image in "${images[@]}"; do
  if ! [[ "${image}" =~ ^[a-z0-9][a-z0-9._-]*$ ]]; then
    echo "::error::an image name is not valid (it must match ^[a-z0-9][a-z0-9._-]*$)" >&2
    exit 1
  fi
  runner=$(runner_for "${image}")
  jq -cn --arg image "${image}" --arg runner "${runner}" '{image: $image, runner: $runner}'
done | jq -cs 'to_entries | map({index: (.key | tostring)} + .value)'
