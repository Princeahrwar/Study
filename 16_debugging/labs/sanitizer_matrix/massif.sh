#!/bin/bash
# massif.sh: heap profile over time, then the last detailed snapshot's allocation tree
valgrind -q --tool=massif --massif-out-file=/tmp/massif.out ./grow
ms_print /tmp/massif.out | sed -n '/^ *[KM]B$/,/^Number of snapshots/p'
echo "--- the last detailed snapshot: who holds the heap"
ms_print /tmp/massif.out | grep -E '^[0-9]+\.[0-9]+% \(|^->|^\| *->' | tail -4
