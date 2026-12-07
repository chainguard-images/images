#!/usr/bin/env bash

set -o errexit -o nounset -o errtrace -o pipefail

# Default APKO image used to rebuild for reproducibility checks.
# Update this with the latest APKO once it is rebuilt.
# Note: APKO_IMAGE is only a variable so that it can be overridden when
# the tf-apko version is being overridden using developer overrides.
: "${APKO_IMAGE:=ghcr.io/wolfi-dev/apko:latest@sha256:0d0f18ee9d5044ab4f33499a349d90d9f0c08e5056c49c4b60f3b2137b8bf4e5}"
: "${IMAGE_NAME:?IMAGE_NAME must be set to the published image ref to compare against}"
: "${APKO_CONFIG_JSON:?APKO_CONFIG_JSON must be set to the locked apko config (JSON)}"
# apko logs every installed package at info. Set APKO_LOG_LEVEL=info to see
# them when you debug a rebuild.
: "${APKO_LOG_LEVEL:=warn}"

APKO_CONFIG=$(mktemp -t apko-config.XXXXXX)
# .localhost, not .local: ggcr only treats .localhost as insecure/HTTP since google/go-containerregistry#2281.
container_name="registry-$(hexdump -vn16 -e'4/4 "%08x" 1 "\n"' /dev/urandom).localhost"

# shellcheck disable=SC2064 # Intentional: expand names now, they won't change.
trap "rm -f '${APKO_CONFIG}'; docker rm -f ${container_name} >/dev/null 2>&1 || true" EXIT

printf '%s' "${APKO_CONFIG_JSON}" > "${APKO_CONFIG}"

# Each phase line has a UTC timestamp. When the check times out, the last
# line shows the phase it reached.
phase() {
  printf '%s %s\n' "$(date -u +%FT%TZ)" "$*"
}

# Pull a missing image quietly before the docker runs, so pull progress does
# not hide the phase lines. docker pull -q works on old Docker CLIs, but
# docker run --quiet needs Docker 23.0 or newer. An image that is already
# local is not pulled, as docker run does, so a local-only APKO_IMAGE works.
pull_if_missing() {
  docker image inspect "$1" >/dev/null 2>&1 || docker pull -q "$1" >/dev/null
}

crane_image=cgr.dev/chainguard/crane
phase "pulling the crane and apko images if they are missing"
pull_if_missing "${crane_image}"
pull_if_missing "${APKO_IMAGE}"

phase "starting the local registry"
docker run -d --name "${container_name}" "${crane_image}" registry serve --address 0.0.0.0:5000 --disk /tmp >/dev/null

# Mount the host's APK cache into the container to improve performance
# and avoid reliability problems due to refetching APKs we already have
# on the host.
phase "rebuilding the image with apko and publishing it to the local registry"
rebuild_start=${SECONDS}
REBUILT_IMAGE_NAME=$(docker run --rm \
   --link "${container_name}" \
   --user "$(id -u):$(id -g)" \
   -v "${APKO_CONFIG}:/tmp/latest.apko.json:ro" \
   -v ${PWD}:${PWD}:ro -w ${PWD} \
   -v ${XDG_CACHE_HOME:-$HOME/.cache}:/cache \
   -e XDG_CACHE_HOME=/cache \
   "${APKO_IMAGE}" \
   publish --log-level "${APKO_LOG_LEVEL}" /tmp/latest.apko.json ${container_name}:5000/reproduction
)
phase "rebuild and publish finished in $((SECONDS - rebuild_start)) seconds"

ORIGINAL_DIGEST=$(echo "${IMAGE_NAME}" | cut -d'@' -f 2)
REBUILD_DIGEST=$(echo "${REBUILT_IMAGE_NAME}" | cut -d'@' -f 2)

if [ "${ORIGINAL_DIGEST}" = "${REBUILD_DIGEST}" ]; then
  echo "The image build was reproducible!"
  exit 0
else
  echo "got: ${REBUILD_DIGEST}, wanted: ${ORIGINAL_DIGEST}"

  echo "Locked configuration:"
  jq -c . "${APKO_CONFIG}"

  echo Config diff:
  diff <(crane config ${IMAGE_NAME} | jq) <(docker run --rm --link "${container_name}" "${crane_image}" --insecure config ${REBUILT_IMAGE_NAME} | jq) || true

  echo Filesystem diff:
  diff -w <(crane export ${IMAGE_NAME} - | tar -tvf - | sort) <(docker run --rm --link "${container_name}" "${crane_image}" --insecure export ${REBUILT_IMAGE_NAME} - | tar -tvf - | sort) || true

  echo "etc/apko.json diff:"
  diff <(crane export ${IMAGE_NAME} - | tar -Oxf - etc/apko.json | jq) <(docker run --rm --link "${container_name}" "${crane_image}" --insecure export ${REBUILT_IMAGE_NAME} - | tar -Oxf - etc/apko.json | jq) || true

  exit 1
fi
