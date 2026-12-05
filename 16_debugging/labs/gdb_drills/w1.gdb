set pagination off
set confirm off
break 15
run
print acct
print &acct->balance
watch -l acct->balance
info watchpoints
continue
continue
bt
continue
bt
info watchpoints
delete
continue
