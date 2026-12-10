#!/usr/bin/env bash
# pull-base-images.sh — fetch debian/nginx via a Hub mirror and retag official
# names so Dockerfile FROM lines resolve without contacting registry-1.docker.io.
#
#   ./pull-base-images.sh              # DaoCloud (default)
#   MIRROR=docker.1ms.run ./pull-base-images.sh
#   MIRROR=off ./pull-base-images.sh   # official Hub only
set -euo pipefail

MIRROR="${MIRROR:-docker.m.daocloud.io}"
DEBIAN_TAG="${DEBIAN_TAG:-bookworm-slim}"
NGINX_TAG="${NGINX_TAG:-1.27-alpine}"

if [ "$MIRROR" = "off" ] || [ "$MIRROR" = "hub" ]; then
  debian="debian:${DEBIAN_TAG}"
  nginx="nginx:${NGINX_TAG}"
  echo "==> pulling official Hub: $debian $nginx"
  docker pull "$debian"
  docker pull "$nginx"
  exit 0
fi

debian_src="${MIRROR}/library/debian:${DEBIAN_TAG}"
nginx_src="${MIRROR}/library/nginx:${NGINX_TAG}"

echo "==> pull via mirror $MIRROR"
docker pull "$debian_src"
docker pull "$nginx_src"
docker tag "$debian_src" "debian:${DEBIAN_TAG}"
docker tag "$nginx_src" "nginx:${NGINX_TAG}"
echo "OK: debian:${DEBIAN_TAG} and nginx:${NGINX_TAG} point at mirrored digests"
echo "    compose: docker compose build --pull=false"
echo "    or set DEBIAN_IMAGE=$debian_src NGINX_IMAGE=$nginx_src in .env"
