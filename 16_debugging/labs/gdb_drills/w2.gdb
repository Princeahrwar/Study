set pagination off
set confirm off
break 15
run
watch -l acct->balance
condition 2 !$_any_caller_matches("^deposit$", 0)
continue
continue
bt
frame 2
print/x acct->balance
x/16xb acct
print acct->owner
