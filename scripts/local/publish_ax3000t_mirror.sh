#!/bin/bash
# Backwards-compatible wrapper: publish the AX3000T (RD03v2) mirror with the
# target-agnostic publisher.  Usage: publish_mirror.sh -t ax3000t [options...]
exec "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/publish_mirror.sh" -t ax3000t "$@"
