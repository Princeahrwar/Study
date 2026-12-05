# waitgraph.py: a gdb command that builds the lock wait-for graph of a stuck process and reports a cycle
import gdb

class WaitGraph(gdb.Command):
    """waitgraph: for every thread blocked in pthread_mutex_lock, show which thread owns that mutex."""
    def __init__(self):
        super().__init__("waitgraph", gdb.COMMAND_USER)

    def invoke(self, arg, from_tty):
        waits = {}                                     # LWP of waiter -> (mutex name, LWP of owner, where)
        original = gdb.selected_thread()
        for thread in gdb.selected_inferior().threads():
            thread.switch()
            frame, caller = gdb.newest_frame(), None
            while frame is not None:
                if frame.name() in ("___pthread_mutex_lock", "__pthread_mutex_lock", "pthread_mutex_lock"):
                    mutex = frame.read_var("mutex")
                    caller = frame.older()
                    break
                frame = frame.older()
            if caller is None:
                continue
            owner = int(mutex.dereference()["__data"]["__owner"])
            sal = caller.find_sal()
            name = gdb.execute("info symbol %d" % int(mutex), to_string=True).split()[0]
            waits[thread.ptid[1]] = (name, owner, "%s:%d" % (sal.symtab.filename, sal.line))
        original.switch()
        for lwp, (name, owner, where) in sorted(waits.items()):
            print("LWP %d waits for %s (held by LWP %d) at %s" % (lwp, name, owner, where))
        for start in waits:                            # follow waiter -> owner edges looking for a cycle
            seen, lwp = [], start
            while lwp in waits and lwp not in seen:
                seen.append(lwp); lwp = waits[lwp][1]
            if lwp == start:
                print("DEADLOCK: cycle " + " -> ".join(str(x) for x in seen + [start]))
                return
        print("no cycle among %d blocked threads" % len(waits))

WaitGraph()
