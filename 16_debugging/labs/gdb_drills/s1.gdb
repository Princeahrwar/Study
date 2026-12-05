set pagination off
break 8 if id == 0
run
delete
print count
set $c1 = count[1]
set scheduler-locking off
next
next
next
next
printf "scheduler-locking off: thread 1 advanced by %ld during four next commands\n", count[1] - $c1
set $c1 = count[1]
set scheduler-locking on
next
next
next
next
printf "scheduler-locking on:  thread 1 advanced by %ld during four next commands\n", count[1] - $c1
info threads
kill
