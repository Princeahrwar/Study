#!/bin/bash
# strace.sh: the slow service, seen through strace's main options
echo "--- strace -c: where the system-call time goes"
strace -c -o /tmp/c.txt ./svc slow > /dev/null; head -6 /tmp/c.txt
echo "--- strace -c -w: the same run counted in wall-clock time, which is what a caller waits for"
strace -c -w -o /tmp/w.txt ./svc slow > /dev/null; head -6 /tmp/w.txt
echo "--- strace -tt -T: wall-clock time and time spent in each call"
strace -tt -T -e trace=openat,write,fsync,close ./svc slow 2>&1 | grep -A4 'svc.journal' | head -5
echo "--- strace -k: the user-space stack behind one fsync"
strace -k -e trace=fsync ./svc slow 2>&1 | sed -n '/^fsync/,/^fsync/p' | head -8 | sed -E 's#/[^ (]*/##; s/ \[0x[0-9a-f]+\]//'
echo "--- strace -f: follow children; here only the execve of every process, with its pid"
strace -f -qq -e trace=execve -e signal=none sh -c './svc slow > /dev/null; ls /nonexistent 2>/dev/null; true' 2>&1 | sed -E 's/, 0x[0-9a-f]+ \/\* [0-9]+ vars \*\//, envp/; s/^\[pid +[0-9]+\]/[pid child]/'
