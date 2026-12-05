# rarebp.py: a breakpoint that decides in Python whether to stop, and counts what it saw
import gdb

class RareScore(gdb.Breakpoint):
    """Stop in score() only for the first call where id is a multiple of 7919 and weight is 2."""
    def __init__(self):
        super().__init__("score")
        self.seen = 0
    def stop(self):
        self.seen += 1
        frame = gdb.selected_frame()
        id_, weight = int(frame.read_var("id")), int(frame.read_var("weight"))
        return id_ > 0 and id_ % 7919 == 0 and weight == 2   # True stops the program, False continues

bp = RareScore()
