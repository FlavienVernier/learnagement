"""Simulate many simultaneous users on the PHP interface, to watch the autoscalers react.

Each virtual user has its own session cookie: it logs in once, then keeps opening pages until the end of the test.
All virtual users share the same test account (--email): N separate sessions of one user, not N different people.
They open a page every ~0.5 s (--think-time), much faster than a human, so N virtual users weigh more than N people.
The script reports response times, errors and lost sessions (a page that sends the user back to /login means the
session was not found, e.g. if sessions were not shared between the PHP copies).

Python standard library only (nothing to install). Run it from the repository root, while watching in another
terminal:   kubectl -n learnagement get hpa -w

Examples:
    # 30 logged-in users for 3 minutes (the password is asked, or read from LOADTEST_PASSWORD; never printed)
    python kubernetes/load-test.py --email <test account e-mail> --users 30 --duration 180
    # without an account: anonymous load on the login page (PHP only, the backend is not called)
    python kubernetes/load-test.py --anonymous --users 30 --duration 120
    # resilience test: light load, every request written with its time to a CSV file (see kubernetes/resilience-test.ps1)
    python kubernetes/load-test.py --email <test account e-mail> --users 5 --think-time 1 --duration 960 --events events.csv

Use only against a local/test deployment: this is a load generator.
"""

from __future__ import annotations

import argparse
import getpass
import http.cookiejar
import os
import random
import statistics
import sys
import threading
import time
import urllib.error
import urllib.parse
import urllib.request
from collections import Counter

DEFAULT_PAGES = ["/dashboard", "/dashboard/profile", "/dashboard/annuaire"]


class NoRedirect(urllib.request.HTTPRedirectHandler):
    """Keep 3xx responses visible: a redirect to /login is how a lost session shows up."""

    def redirect_request(self, req, fp, code, msg, headers, newurl):
        return None


class Stats:
    def __init__(self, events_file=None) -> None:
        self.lock = threading.Lock()
        self.latencies: list[float] = []
        self.outcomes: Counter[str] = Counter()
        self.logins_ok = 0
        self.logins_failed = 0
        self.events = events_file  # optional CSV: one line per request, to match failures with a moment in time

    def record(self, outcome: str, latency: float | None = None, user: int = -1, path: str = "") -> None:
        with self.lock:
            self.outcomes[outcome] += 1
            if latency is not None:
                self.latencies.append(latency)
            if self.events:
                milliseconds = "" if latency is None else f"{latency * 1000:.0f}"
                self.events.write(f"{time.time():.3f},{user},{path},{outcome},{milliseconds}\n")
                self.events.flush()


def make_opener() -> urllib.request.OpenerDirector:
    jar = http.cookiejar.CookieJar()
    return urllib.request.build_opener(urllib.request.HTTPCookieProcessor(jar), NoRedirect())


def request(opener, url: str, data: bytes | None = None, timeout: float = 30.0):
    """Return (status, location header, seconds). Network errors return status 0."""
    start = time.perf_counter()
    try:
        with opener.open(urllib.request.Request(url, data=data), timeout=timeout) as response:
            response.read()
            return response.status, response.headers.get("Location", ""), time.perf_counter() - start
    except urllib.error.HTTPError as error:  # 3xx (redirects are not followed), 4xx, 5xx
        error.read()
        return error.code, error.headers.get("Location", ""), time.perf_counter() - start
    except (urllib.error.URLError, TimeoutError, ConnectionError, OSError):
        return 0, "", time.perf_counter() - start


def login(opener, base: str, email: str, password: str) -> bool:
    request(opener, base + "/login")  # opens the PHP session
    form = urllib.parse.urlencode({"email": email, "password": password}).encode()
    status, location, _ = request(opener, base + "/login", data=form)
    return status in (301, 302, 303) and "/dashboard" in location


def virtual_user(index: int, args, password: str | None, stats: Stats, stop_at: float) -> None:
    opener = make_opener()
    # Spread the logins over the ramp-up period instead of sending them all at once.
    time.sleep(args.ramp_up * index / max(args.users, 1))
    if not args.anonymous:
        if login(opener, args.base, args.email, password or ""):
            with stats.lock:
                stats.logins_ok += 1
        else:
            with stats.lock:
                stats.logins_failed += 1
            return
    pages = ["/login", "/health"] if args.anonymous else args.pages
    while time.time() < stop_at:
        path = random.choice(pages)
        status, location, seconds = request(opener, args.base + path)
        if status == 0:
            stats.record("network error / timeout", user=index, path=path)
        elif status in (301, 302, 303) and "/login" in location:
            stats.record("session lost (redirected to /login)", seconds, index, path)
        elif status >= 400:
            stats.record(f"HTTP {status}", seconds, index, path)
        else:
            stats.record("ok", seconds, index, path)
        time.sleep(args.think_time * random.uniform(0.5, 1.5))


def percentile(values: list[float], fraction: float) -> float:
    ordered = sorted(values)
    return ordered[min(int(len(ordered) * fraction), len(ordered) - 1)]


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--base", default="http://localhost:40080", help="PHP address (default: %(default)s)")
    parser.add_argument("--users", type=int, default=20, help="simultaneous virtual users (default: %(default)s)")
    parser.add_argument("--duration", type=int, default=180, help="test duration in seconds (default: %(default)s)")
    parser.add_argument("--ramp-up", type=float, default=20, help="seconds to start all users (default: %(default)s)")
    parser.add_argument("--think-time", type=float, default=0.5,
                        help="average pause between two pages of one user, seconds (default: %(default)s)")
    parser.add_argument("--email", help="test account e-mail (all virtual users share it)")
    parser.add_argument("--pages", nargs="+", default=DEFAULT_PAGES, help="pages opened after login")
    parser.add_argument("--anonymous", action="store_true", help="no login: load /login and /health only")
    parser.add_argument("--events", metavar="CSV",
                        help="write every request to this CSV file (time,user,path,outcome,ms), written as it goes")
    args = parser.parse_args()

    host = urllib.parse.urlparse(args.base).hostname or ""
    if host not in ("localhost", "127.0.0.1", "::1"):
        print(f"Refusing to load-test '{host}': this script is meant for a local deployment only.", file=sys.stderr)
        return 2

    password = None
    if not args.anonymous:
        if not args.email:
            parser.error("--email is required (or use --anonymous)")
        password = os.environ.get("LOADTEST_PASSWORD") or getpass.getpass(f"Password for {args.email}: ")

    events = None
    if args.events:
        events = open(args.events, "w", encoding="utf-8")
        events.write("time,user,path,outcome,ms\n")
        events.flush()
    stats = Stats(events)
    stop_at = time.time() + args.ramp_up + args.duration
    print(f"{args.users} users, ramp-up {args.ramp_up:.0f} s, then {args.duration} s on {args.base} "
          f"({'anonymous' if args.anonymous else 'logged in'})...")
    threads = [
        threading.Thread(target=virtual_user, args=(i, args, password, stats, stop_at), daemon=True)
        for i in range(args.users)
    ]
    started = time.time()
    for thread in threads:
        thread.start()
    next_report = started + 10
    while any(thread.is_alive() for thread in threads):
        time.sleep(0.5)
        if time.time() >= next_report:
            next_report += 10
            with stats.lock:
                done = sum(stats.outcomes.values())
            print(f"  {time.time() - started:5.0f} s  {done} requests so far")
    elapsed = time.time() - started
    if events:
        events.close()
        print(f"Every request was written to {args.events}")

    total = sum(stats.outcomes.values())
    print("\n=== Result ===")
    if not args.anonymous:
        print(f"Logins: {stats.logins_ok} ok, {stats.logins_failed} failed")
    print(f"Requests: {total} in {elapsed:.0f} s ({total / max(elapsed, 1):.1f} per second)")
    for outcome, count in stats.outcomes.most_common():
        print(f"  {outcome:40} {count:7}  ({100 * count / max(total, 1):.1f} %)")
    if stats.latencies:
        print(f"Response time: median {statistics.median(stats.latencies) * 1000:.0f} ms, "
              f"p95 {percentile(stats.latencies, 0.95) * 1000:.0f} ms, max {max(stats.latencies) * 1000:.0f} ms")
    failed = total - stats.outcomes["ok"] + stats.logins_failed
    return 0 if total and failed == 0 else 1


if __name__ == "__main__":
    sys.exit(main())
