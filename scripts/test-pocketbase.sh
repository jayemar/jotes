#!/usr/bin/env bash
# Ensures a disposable PocketBase test server is running on
# localhost:18091 for jotes' integration tests
# (test/pb_service_integration_test.dart, test/sync_provider_test.dart)
# to run against.
#
# Built from the same source as the real shared homelab PocketBase
# server (~/projects/homelab/pocketbase), so its collections/migrations/
# hooks exactly match what jotes expects - but run as its own separate
# container with no volume mount (throwaway data only). These tests
# register/delete throwaway accounts and notes on every run, which must
# never touch the real server's actual data (see jotes commit e9ecd4b,
# which removed jotes' own now-duplicate backend/ in favor of that
# shared server).
#
# This script is jotes-specific (hardcodes the port these tests expect
# and the homelab source path), unlike the generic build-apk/
# copy-apk-to-sync tools - so it lives here, versioned with the tests
# that depend on it, rather than in a personal ~/bin.
set -euo pipefail

homelab_dir="$HOME/projects/homelab/pocketbase"
image="jotes-pocketbase-test"
container="jotes-pocketbase-test"

if [[ "$(docker inspect -f '{{.State.Running}}' "$container" 2>/dev/null)" == "true" ]]; then
    echo "Already running at http://localhost:18091"
    exit 0
fi

docker rm -f "$container" >/dev/null 2>&1 || true
docker build -t "$image" "$homelab_dir"
docker run -d --name "$container" -p 18091:8090 "$image" >/dev/null

echo "Started at http://localhost:18091 (container: $container)"
