#!/bin/sh
# Restore every part of a backup that backup.sh took, in order:
#
#   sh restore.sh <backup>     from the folder holding compose.yaml
#
# One part alone, and the check that says which part is broken, are backup.sh's.
exec sh "$(dirname "$0")/backup.sh" restore "$@"
