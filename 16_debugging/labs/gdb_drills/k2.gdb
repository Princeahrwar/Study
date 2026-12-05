set pagination off
info signals SIGUSR1
handle SIGUSR1 nostop noprint pass
set detach-on-fork off
set follow-fork-mode child
catch exec
run
info inferiors
bt 1
continue
info inferiors
inferior 1
bt 3
continue
