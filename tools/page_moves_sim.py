"""The page-moves journal of the iPad app, in Python, stopped at every step and taken up again.

PageMoves.swift is written from this: the same steps in the same order. A "stop" ends the change before
its k-th change to the disk, for every k; taking it up again is then itself stopped at every step and
run once more. Whatever the stops, the document must end either untouched (stopped before the journal
was written) or exactly as the change would have left it: never in between, never moved twice.

Three kinds of change: pages deleted (what is on them is put away, the rest renumbered), pages put back
(the rest renumbered back, what was put away comes back), pages inserted (later pages move along).

Since 0.28.4 a change the disk refuses (no room left) stops the work as well, with the journal left where
it is. Two more runs for that. In the first the k-th change is refused once, for every k: the change must
be finished by taking it up again (should the refused change be the writing of the journal itself, the
work goes on without one and the journal is written when the next change is refused). In the second the
disk stays full: no journal can ever be written and every change from the k-th on is refused. Then
nothing can be promised of where things are, only that nothing drawn is lost.
"""
import copy
import random


class Stop(Exception):
    pass


class Refused(Exception):
    pass


def empty_stash():
    return {"ink": {}, "math": None, "marks": None, "questions": {}}


class Disk:
    def __init__(self):
        self.ink = {}          # file name -> what is drawn
        self.math = {}         # formula -> page (one file for all of them)
        self.marks = []        # bookmarks (one file)
        self.questions = {}    # question -> page (files of its own)
        self.stash = None      # the folder "removed"
        self.journal = None
        self.limit = None
        self.steps = 0
        self.refusing = False   # the change at the limit is refused, not the app stopped
        self.full = False       # and no journal can be written at all

    def step(self):
        if self.limit is not None and self.steps >= self.limit:
            if self.refusing:
                raise Refused()
            raise Stop()
        self.steps += 1

    def drawn(self):
        """Everything drawn that is anywhere on the disk."""
        kept = list(self.ink.values())
        if self.stash is not None:
            kept += list(self.stash["ink"].values())
        return sorted(kept)

    def state(self):
        stash = None
        if self.stash is not None:
            marks = None if self.stash["marks"] is None else sorted(self.stash["marks"])
            stash = (dict(self.stash["ink"]), copy.deepcopy(self.stash["math"]), marks, dict(self.stash["questions"]))
        return (dict(self.ink), dict(self.math), sorted(self.marks), dict(self.questions), stash)


def ink(page):
    return "ink-%d" % page


def aside(page):
    return "ink-moving-%d" % page


def write(disk, moves):
    disk.step()
    disk.journal = copy.deepcopy(moves)


def finish(disk, moves, noted=True):
    mapping = {old: new for old, new in moves["pairs"]}
    gone = set(moves["gone"])
    if moves["stage"] == 0:
        # What is drawn on the deleted pages is put away; the rest is moved aside under its new number.
        for page in moves["gone"]:
            if ink(page) in disk.ink and ink(page) not in disk.stash["ink"]:
                disk.step()
                disk.stash["ink"][ink(page)] = disk.ink.pop(ink(page))
        for old, new in moves["pairs"]:
            if ink(old) in disk.ink and aside(new) not in disk.ink:
                disk.step()
                disk.ink[aside(new)] = disk.ink.pop(ink(old))
        moves["stage"] = 1
        if noted:
            write(disk, moves)
    if moves["stage"] == 1:
        for old, new in moves["pairs"]:
            if aside(new) in disk.ink:
                if ink(new) in disk.ink:
                    disk.step()
                    del disk.ink[ink(new)]
                disk.step()
                disk.ink[ink(new)] = disk.ink.pop(aside(new))
        # Formulas: those of the deleted pages are put away, the others take their new page.
        went = {key: page for key, page in disk.math.items() if moves["formulas"].get(key) in gone}
        if went:
            disk.step()
            disk.stash["math"] = {key: moves["formulas"][key] for key in went}
        staying = {}
        for key, page in disk.math.items():
            if key in went:
                continue
            was = moves["formulas"].get(key)
            staying[key] = mapping[was] if was in mapping else page
        if staying != disk.math:
            disk.step()
            disk.math = staying
        # Bookmarks, from what they were before.
        marks_gone = [page for page in moves["marks"] if page in gone]
        if marks_gone:
            disk.step()
            disk.stash["marks"] = marks_gone
        target = sorted(mapping.get(page, page) for page in moves["marks"] if page not in gone)
        if target != sorted(disk.marks):
            disk.step()
            disk.marks = target
        # Questions, each in files of its own.
        for key, was in sorted(moves["questions"].items()):
            if was in gone:
                if key in disk.questions:
                    disk.step()
                    disk.stash["questions"][key] = disk.questions.pop(key)
            elif was in mapping and disk.questions.get(key) != mapping[was]:
                disk.step()
                disk.questions[key] = mapping[was]
        if moves["back"]:
            moves["stage"] = 2
            if noted:
                write(disk, moves)
    if moves["stage"] == 2 and disk.stash is not None:
        # What was put away comes back onto the pages put back.
        for page in moves["back"]:
            if ink(page) in disk.stash["ink"]:
                if ink(page) in disk.ink:
                    disk.step()
                    del disk.ink[ink(page)]
                disk.step()
                disk.ink[ink(page)] = disk.stash["ink"].pop(ink(page))
        if disk.stash["math"] is not None:
            missing = {key: page for key, page in disk.stash["math"].items() if key not in disk.math}
            if missing:
                disk.step()
                disk.math = dict(disk.math, **missing)
            disk.step()
            disk.stash["math"] = None
        if disk.stash["marks"] is not None:
            both = sorted(set(disk.marks) | set(disk.stash["marks"]))
            if both != sorted(disk.marks):
                disk.step()
                disk.marks = both
            disk.step()
            disk.stash["marks"] = None
        for key in sorted(disk.stash["questions"]):
            disk.step()
            disk.questions[key] = disk.stash["questions"].pop(key)
        disk.step()
        disk.stash = None
    if noted:
        disk.step()
        disk.journal = None


def carry_out(disk, mapping, gone=(), back=()):
    pairs = sorted([old, new] for old, new in mapping.items() if old != new)
    if not pairs and not gone and not back:
        return
    moves = {"pairs": pairs, "gone": sorted(gone), "back": sorted(back), "stage": 0,
             "formulas": dict(disk.math), "questions": dict(disk.questions), "marks": list(disk.marks)}
    noted = True
    try:
        try:
            write(disk, moves)
        except Refused:
            # The pages are changed already: the writing follows them without a journal.
            noted = False
        finish(disk, moves, noted)
    except Refused:
        if not noted and not disk.full:
            # (With how far it had come.)
            disk.journal = copy.deepcopy(moves)
        return False
    return True


def recover(disk):
    if disk.journal is not None:
        try:
            finish(disk, copy.deepcopy(disk.journal))
        except Refused:
            pass


def refused_everywhere(start, change, want, counts):
    """[change] with its k-th change to the disk refused, for every k; then the same with the disk full."""
    whole = copy.deepcopy(start)
    whole.steps, whole.limit = 0, None
    change(whole)
    for k in range(whole.steps):
        # Refused once: the journal is there after, and taking the change up again finishes it.
        first = copy.deepcopy(start)
        first.steps, first.limit, first.refusing = 0, k, True
        done = change(first)
        if done:
            # (Only the journal itself was refused, and there was nothing else to change.)
            assert first.state() == want and first.journal is None, ("refused at %d, done, yet not as wanted" % k)
            counts["refused"] += 1
            continue
        assert first.journal is not None, ("refused at %d, and no journal left" % k)
        assert first.drawn() == start.drawn(), ("refused at %d, something drawn is lost" % k)
        counts["refused"] += 1
        j = 0
        while True:
            again = copy.deepcopy(first)
            again.steps, again.limit, again.refusing = 0, j, True
            recover(again)
            if again.journal is None:
                assert again.state() == want, ("refused at %d" % k, again.state(), want)
                break
            # Refused again while being taken up: still nothing lost, and finished the time after.
            assert again.drawn() == start.drawn(), ("refused at %d and %d, something drawn is lost" % (k, j))
            again.limit = None
            recover(again)
            assert again.state() == want and again.journal is None, ("refused at %d and %d" % (k, j), again.state(), want)
            counts["refused again"] += 1
            j += 1
        # The disk stays full: nothing is promised but that nothing drawn is lost.
        full = copy.deepcopy(start)
        full.steps, full.limit, full.refusing, full.full = 0, k, True, True
        change(full)
        assert full.drawn() == start.drawn(), ("full from %d on, something drawn is lost" % k)
        counts["full"] += 1


def renumbering(gone, count):
    staying = [page for page in range(count) if page not in gone]
    return {old: new for new, old in enumerate(staying)}


def stopped_everywhere(start, change, want, counts):
    """[change] on a copy of [start], stopped at each step; taken up again, also with a stop; must end as [want]."""
    whole = copy.deepcopy(start)
    whole.steps, whole.limit = 0, None
    change(whole)
    assert whole.state() == want and whole.journal is None, ("not stopped", whole.state(), want)
    for k in range(whole.steps):
        first = copy.deepcopy(start)
        first.steps, first.limit = 0, k
        try:
            change(first)
            raise AssertionError("was not stopped")
        except Stop:
            pass
        counts["stops"] += 1
        if first.journal is None:
            assert first.state() == start.state(), ("stopped before the journal, yet changed", k)
            counts["untouched"] += 1
            continue
        j = 0
        while True:
            again = copy.deepcopy(first)
            again.steps, again.limit = 0, j
            try:
                recover(again)
                assert again.state() == want and again.journal is None, ("stop at %d" % k, again.state(), want)
                break
            except Stop:
                pass
            counts["second"] += 1
            again.limit = None
            recover(again)
            assert again.state() == want and again.journal is None, ("stops at %d and %d" % (k, j), again.state(), want)
            j += 1
    return whole


def random_document(rng):
    disk = Disk()
    count = rng.randint(2, 9)
    for page in range(count):
        if rng.random() < 0.7:
            disk.ink[ink(page)] = "drawn on %d" % page
    for i in range(rng.randint(0, 5)):
        disk.math["m%d" % i] = rng.randrange(count)
    for i in range(rng.randint(0, 5)):
        disk.questions["q%d" % i] = rng.randrange(count)
    disk.marks = sorted(set(rng.randrange(count) for _ in range(rng.randint(0, 3))))
    return disk, count


def expected_delete(start, gone, count):
    mapping = renumbering(gone, count)
    want = Disk()
    stash = empty_stash()
    for name, drawn in start.ink.items():
        page = int(name.split("-")[1])
        if page in gone:
            stash["ink"][name] = drawn
        else:
            want.ink[ink(mapping[page])] = drawn
    math_gone = {key: page for key, page in start.math.items() if page in gone}
    if math_gone:
        stash["math"] = math_gone
    want.math = {key: mapping[page] for key, page in start.math.items() if page not in gone}
    marks_gone = [page for page in start.marks if page in gone]
    if marks_gone:
        stash["marks"] = marks_gone
    want.marks = sorted(mapping[page] for page in start.marks if page not in gone)
    for key, page in start.questions.items():
        if page in gone:
            stash["questions"][key] = page
        else:
            want.questions[key] = mapping[page]
    want.stash = stash
    return want.state()


def page_of(name):
    return int(name.split("-")[1])


def main():
    rng = random.Random(11)
    counts = {"stops": 0, "untouched": 0, "second": 0, "refused": 0, "refused again": 0, "full": 0}
    cases = 0
    for _ in range(1500):
        start, count = random_document(rng)
        kind = rng.choice(["delete", "delete", "insert"])
        cases += 1
        if kind == "insert":
            index, by = rng.randint(0, count - 1), rng.randint(1, 3)
            mapping = {page: page + by for page in range(index, count)}
            want = Disk()
            want.ink = {ink(mapping.get(page_of(n), page_of(n))): d for n, d in start.ink.items()}
            want.math = {k: mapping.get(p, p) for k, p in start.math.items()}
            want.questions = {k: mapping.get(p, p) for k, p in start.questions.items()}
            want.marks = sorted(mapping.get(p, p) for p in start.marks)
            stopped_everywhere(start, lambda disk: carry_out(disk, mapping), want.state(), counts)
            refused_everywhere(start, lambda disk: carry_out(disk, mapping), want.state(), counts)
            continue
        gone = set(rng.sample(range(count), rng.randint(1, count - 1)))
        mapping = renumbering(gone, count)
        # (The folder for what is put away is made before the journal, in the app too.)
        with_stash = copy.deepcopy(start)
        with_stash.stash = empty_stash()
        deleted = stopped_everywhere(with_stash, lambda disk: carry_out(disk, mapping, gone=gone),
                                     expected_delete(start, gone, count), counts)
        refused_everywhere(with_stash, lambda disk: carry_out(disk, mapping, gone=gone),
                           expected_delete(start, gone, count), counts)

        # Something written since, on the pages as they are numbered now.
        left = count - len(gone)
        wrote = {}
        for _ in range(rng.randint(0, 2)):
            page = rng.randrange(left)
            deleted.ink[ink(page)] = "drawn since on %d" % page
            wrote[page] = deleted.ink[ink(page)]
        back = {new: old for old, new in mapping.items()}
        want = copy.deepcopy(start)
        for page, drawn in wrote.items():
            want.ink[ink(back[page])] = drawn
        stopped_everywhere(deleted, lambda disk: carry_out(disk, back, back=gone), want.state(), counts)
        refused_everywhere(deleted, lambda disk: carry_out(disk, back, back=gone), want.state(), counts)
    print("documents %d, stops %d (before the journal, left untouched: %d), stops while taking up again %d: all ended whole"
          % (cases, counts["stops"], counts["untouched"], counts["second"]))
    print("changes refused once %d (refused again while taken up: %d): all finished; disk full from each step on %d: nothing drawn lost"
          % (counts["refused"], counts["refused again"], counts["full"]))


if __name__ == "__main__":
    main()
