set pagination off
set confirm off
break 15
run
set $bal = &acct->balance
rwatch *$bal
continue
delete
awatch *$bal
continue
continue
info watchpoints
