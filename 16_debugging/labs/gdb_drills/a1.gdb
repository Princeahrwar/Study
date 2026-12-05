set pagination off
break scale
run 7
disassemble
x/3i $pc
info registers rdi rip
stepi
stepi
x/i $pc
print $eax
nexti
nexti
info registers eax
print/x $eflags
