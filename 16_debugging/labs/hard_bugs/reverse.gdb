break set_name
run "a-name-that-is-far-too-long"
record full
continue
echo --- where it crashed\n
bt
print n
print a.next
echo --- watch the overwritten pointer and run backwards\n
watch -l a.next
reverse-continue
bt 2
print i
print n->name
info record
