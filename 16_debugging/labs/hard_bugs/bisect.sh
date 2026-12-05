#!/bin/bash
# bisect.sh: a repository of 40 commits, one of which breaks a test; git bisect run finds it
rm -rf /tmp/bisect && mkdir /tmp/bisect && cd /tmp/bisect && git init -q && git config user.email lab@example.com && git config user.name lab
for i in $(seq 1 40); do
  if [ $i -lt 27 ]; then op='a + b'; else op='a + b - (a > 100)'; fi      # commit 27 adds a "small fix"
  printf 'int add(int a, int b) { return %s; }\n/* revision %d */\n' "$op" $i > add.c
  git add add.c && git commit -q -m "revision $i"
done
cat > ../bisect-test.sh <<'T'
#!/bin/bash
# exit 0: good, 1: bad, 125: cannot test this revision (skip)
printf '#include <stdio.h>\nint add(int, int);\nint main(void) { return add(200, 1) != 201; }\n' > t.c
gcc -o t t.c add.c 2>/dev/null || exit 125
./t
T
chmod +x ../bisect-test.sh            # outside the repository, so checking out old revisions does not remove it
git bisect start HEAD HEAD~39 > /dev/null
git bisect run ../bisect-test.sh > ../run.log 2>&1
grep -E 'is the first bad commit' ../run.log | sed -E 's/[0-9a-f]{40}/<sha>/'
git log -1 --format='%s' refs/bisect/bad
echo "test runs: $(grep -c '^running' ../run.log), for 40 commits"
git bisect reset > /dev/null 2>&1
