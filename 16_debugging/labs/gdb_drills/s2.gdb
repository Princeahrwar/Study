set pagination off
set non-stop on
break 8 if id == 0
run
info threads
print count[1]
shell sleep 0.2
print count[1]
kill
