set pagination off
set confirm off
echo --- 1. change a variable\n
break 9
run
set var input = 42
continue
echo --- 2. force a return value\n
delete
break validate
run
return 1
continue
echo --- 3. jump over the check\n
delete
break 9
run
jump 10
