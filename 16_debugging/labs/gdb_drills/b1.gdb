set pagination off
break score if id % 5000 == 0
commands
  silent
  printf "score(id=%d, weight=%d)\n", id, weight
  bt 2
  continue
end
dprintf score,"last call: id=%d weight=%d\n", id, weight
condition 2 id == 19999
run
info breakpoints
