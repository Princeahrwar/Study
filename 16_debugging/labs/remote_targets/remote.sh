#!/bin/bash
# remote.sh: the stripped binary runs under gdbserver (the "target"); gdb on the "host" has the debug copy
echo "--- target side: gdbserver starts the stripped program and waits"
gdbserver --once :2345 ./target "rate=1000 divisorr=4" > /tmp/gs.log 2>&1 &
sleep 0.5; head -2 /tmp/gs.log
echo "--- host side: gdb with the unstripped file, connected over TCP"
gdb -q -batch -ex 'set sysroot /' -ex 'file target.debug' -ex 'target remote :2345' -ex continue \
    -ex bt -ex 'print *c' -ex 'info sharedlibrary' 2>&1 | grep -vE '^$|libthread_db|Reading|warning: (Unable|Could not)|^For more|^Download'
wait
echo "--- a second session with 'set debug remote 1': one packet of each kind, in order"
gdbserver --once :2346 ./target > /dev/null 2>&1 &
sleep 0.5
gdb -q -batch -ex 'set sysroot /' -ex 'file target.debug' -ex 'set debug remote 1' -ex 'target remote :2346' \
    -ex 'break per_slot' -ex continue -ex 'kill' > /tmp/rsp.log 2>&1
# one example of each kind of packet, in the order the session sent them
L=$(grep -oE '(Sending packet|Packet received): .*' /tmp/rsp.log | sed -E 's/^Sending packet: /-> /; s/^Packet received: /<- /')
for p in '-> \$qSupported' '-> \$QStartNoAckMode' '-> \$qXfer:features' '-> \$\?#' '-> \$m[0-9a-f]+,' '-> \$Z0,' '-> \$vCont;c' '<- T05' '-> \$g#' '<- [0-9a-f]{40}' '-> \$vKill|-> \$k#'; do
  echo "$L" | grep -m1 -E "^($p)" | cut -c1-96
done
wait 2>/dev/null; true
