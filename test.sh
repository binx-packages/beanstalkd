#!/bin/sh
# Runs the package's tests against a real Beanstalkd in Docker, with
# coverage: ./test.sh [binx test arguments]
#
# Beanstalkd 1.13 by default; 1.12 with BEANSTALKD_VERSION=1.12 ./test.sh,
# and both, one after the other, with ./test.sh --all. (Beanstalkd has no
# official image: Alpine's package is used, 1.12 from Alpine 3.14 and 1.13
# from Alpine 3.22.)
#
# The server listens on 127.0.0.1:51300.
set -eu
cd "$(dirname "$0")"

if [ "${1:-}" = "--all" ]; then
  shift
  for v in 1.12 1.13; do
    echo "== beanstalkd $v"
    BEANSTALKD_VERSION=$v ./test.sh "$@" || exit 1
  done
  exit 0
fi

case "${BEANSTALKD_VERSION:-1.13}" in
  1.12) image=alpine:3.14 ;;
  1.13) image=alpine:3.22 ;;
  *) echo "test.sh: Beanstalkd 1.12 or 1.13" >&2; exit 2 ;;
esac

name=binx-beanstalkd-test
docker rm -fv "$name" >/dev/null 2>&1 || true
docker run -d --name "$name" -p 127.0.0.1:51300:11300 "$image" \
  sh -c 'apk add --no-cache beanstalkd >/dev/null && exec beanstalkd -l 0.0.0.0 -p 11300' >/dev/null

# KEEP=1 leaves the server running afterwards, to run single test files.
if [ -z "${KEEP:-}" ]; then
  trap 'docker rm -fv "$name" >/dev/null 2>&1' EXIT
fi

# Ready when it answers.
tries=0
until printf 'stats\r\nquit\r\n' | nc -w 2 127.0.0.1 51300 2>/dev/null | grep -q '^OK'; do
  tries=$((tries + 1))
  if [ "$tries" -gt 60 ]; then
    echo "test.sh: Beanstalkd didn't start" >&2
    docker logs "$name" >&2
    exit 1
  fi
  sleep 1
done

binx test --coverage --min 100 "$@"

# The example runs too, against the same server.
if [ $# -eq 0 ]; then
  (cd examples && binx run emails.bx)
fi
