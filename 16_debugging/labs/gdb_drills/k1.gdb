set pagination off
break main
run
catch syscall openat
catch signal SIGUSR1
catch fork
catch exec
continue
print (char *)$rsi
continue
print $rax
continue
continue
continue
info inferiors
