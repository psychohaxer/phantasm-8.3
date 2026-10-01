#!/bin/bash
set -e

DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
TAG="${1:-8.3}"
IMAGE_NAME="ghcr.io/psychohaxer/phantasm-php"

echo -e "\033[1;34mMembangun base image ${IMAGE_NAME}:${TAG}...\033[0m"
docker build \
    -t "${IMAGE_NAME}:${TAG}" \
    -t "${IMAGE_NAME}:latest" \
    -t "local-laravel-php:${TAG}" \
    "$DIR"

echo -e "\033[1;32mSelesai! Image ${IMAGE_NAME}:${TAG} siap digunakan.\033[0m"
