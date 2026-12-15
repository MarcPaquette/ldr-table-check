#!/usr/bin/env bash
# Runs the cockroach CLI inside the test container, so the tests only need
# Docker (the same image provides both server and client). The repository is
# mounted at the same path inside the container, so "-f <file>" paths work.
exec docker exec -i "${CRDB_CONTAINER:?CRDB_CONTAINER not set}" /cockroach/cockroach "$@"
