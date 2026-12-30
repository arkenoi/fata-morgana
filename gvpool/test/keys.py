"""Key codes of the tests' keyboard, and typing with them."""
from fakeproxy import KEYPRESS

KEYS = dict(zip("1234567890", range(10, 20))) | dict(zip("qwertyuiop", range(24, 34))) | dict(zip("asdfghjkl", range(38, 47))) | \
    dict(zip("zxcvbnm", range(52, 59))) | {".": 60, "/": 61, " ": 65, "-": 20, "\n": 36, "\t": 23}
CTRL, SHIFT = 37, 50


def type_text(p, s):
    for c in s:
        if c == ":":
            p.words(KEYPRESS, 2, 0, 0, 0, SHIFT)
            p.key(47)
            p.words(KEYPRESS, 3, 0, 0, 0, SHIFT)
        else:
            p.key(KEYS[c])
