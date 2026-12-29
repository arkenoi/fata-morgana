"""
rule.py - the quiescence rule of qtb-session, applied to recorded samples.

After the browser's window is mapped, qtb-session adds up the CPU time of the
browser's process group once per interval; the start counts as finished after
COUNT intervals in a row in each of which the group used less than PERCENT of
one CPU (guest/init/src/qtb-session.c: 250 ms, 5 %, four; at most 20 s). The
"rule" series records the same sum every 25 ms, so that the rule can be
applied afterwards with these and with other numbers.

Standard library only.
"""
import bisect

TICK = 0.01         # seconds of CPU time per tick, as sysconf(_SC_CLK_TCK) says
IN_USE = (250, 5, 4)        # tests.py compares it with qtb-session.c
CANDIDATES = ((100, 5, 2), (100, 5, 5), (250, 5, 1), (250, 5, 2), (250, 5, 3), IN_USE,
              (250, 5, 6), (250, 10, 2), (250, 20, 2), (250, 20, 4), (500, 5, 1), (500, 5, 2))


def value_at(samples, t, column):
    """The last recorded value at time t; samples are (t, cpu, ticks, n)."""
    i = bisect.bisect_right(samples, t, key=lambda s: s[0]) - 1
    return samples[max(i, 0)][column]


def ticks_near(samples, t):
    """
    The browser's ticks in the sample nearest to t. The last sample before t
    would be up to 25 ms old, and work that ends just before a boundary would
    be counted in the interval after it.
    """
    i = bisect.bisect_left(samples, t, key=lambda s: s[0])
    around = samples[max(i - 1, 0):i + 1]
    return min(around, key=lambda s: abs(s[0] - t))[2]


def fires(samples, interval_ms, percent, count, cap=20.0):
    """
    Seconds after "window-mapped" at which the rule fires, None if the
    samples end before it does.
    """
    step, t, quiet = interval_ms / 1000, 0.0, 0
    before = ticks_near(samples, 0.0)
    while t < cap:
        t += step
        if t > samples[-1][0]:
            return None
        now = ticks_near(samples, t)
        quiet = 0 if (now - before) * TICK * 100 >= percent * step else quiet + 1
        before = now
        if quiet == count:
            return round(t, 4)
    return cap


def browser_cpu_after(samples, t):
    """
    CPU seconds of the browser's processes from t to the end of the samples,
    in ticks' resolution. (The whole guest's would contain what the X server
    spends on the harness's looking at the window every 20 ms.)
    """
    return (samples[-1][2] - value_at(samples, t, 2)) * TICK


def launches(samples, window=0.1, share=0.2):
    """
    (begin, end) of the work of the start's last launch of processes: begin
    is when the browser's process group changed its size for the last time
    but for changes less than 0.2 s apart, end is when afterwards the guest
    used less than `share` of one CPU over `window` seconds.
    """
    changes = [t for (_, _, _, m), (t, _, _, n) in zip(samples, samples[1:]) if m != n]
    if not changes:
        return None, None
    begin = changes[-1]
    for t in reversed(changes):
        if begin - t < 0.2:
            begin = t
    # The first process appears a moment after the work for it has begun.
    while begin > 0 and _busy(samples, begin, 0.025, share):
        begin -= 0.025
    for t, _cpu, _ticks, _n in samples:
        if t >= changes[-1] + window and not _busy(samples, t, window, share):
            return round(begin, 4), round(t - window, 4)
    return round(begin, 4), samples[-1][0]


def _busy(samples, t, window, share):
    return value_at(samples, t, 1) - value_at(samples, t - window, 1) >= share * window


def quiet_gap(samples, window=0.05, share=0.2):
    """
    The time without work right before the last launch: what a rule has to
    outlast not to fire before it.
    """
    begin, _end = launches(samples)
    if begin is None:
        return 0.0
    t = top = begin
    # begin is only as exact as the samples: skip what is left of the launch.
    while begin - top < 0.05 and _busy(samples, top, window, share):
        t = top = top - 0.0125
    while t > window and not _busy(samples, t, window, share):
        t -= 0.0125
    return round(top - t, 4)


def last_paint(paint):
    """When the picture (as xwatch samples it) changed for the last time."""
    t, prev = None, None
    for when, *what in paint:
        if what != prev:
            t = when
        prev = what
    return t
