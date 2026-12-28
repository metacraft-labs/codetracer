#!/usr/bin/env python3
"""Open every page of the published book the way a reader's browser would.

Reads the site map, requests each address, follows HTTP redirects and the
`<meta http-equiv="refresh">` files `src/redirects.nim` writes, and fails when
an address comes back to itself, answers 404, or ends on a page that only
redirects.

    check_published_pages.py --url https://docs.codetracer.com
    check_published_pages.py --public public

`--public` serves a built tree the way GitHub Pages does. The rule that matters:
for `/a/b` GitHub Pages serves the file `a/b.html` BEFORE it looks at the
directory `a/b/`. A plain file server does it the other way round and hides a
redirect file that points at its own address. A built tree is also checked at
every old address listed in `_redirects`.

`--package-links` also requests each link to a deb./rpm. package host found on
the pages. It needs the network, so the book's test suite leaves it out.
"""

import argparse
import concurrent.futures
import functools
import html.parser
import http.client
import http.server
import pathlib
import re
import sys
import threading
import time
import urllib.error
import urllib.parse
import urllib.request

MAX_HOPS = 8
WORKERS = 8
# The book has more than 60 pages; far fewer means the site map is broken and
# the check would pass without having looked at anything.
MIN_PAGES = 40

# What a redirect file does when the browser runs scripts.
SCRIPT_REDIRECT = re.compile(r"""location\.replace\(\s*["']([^"']*)["']""")
PACKAGE_LINK = re.compile(
    r"""href="(https://(?:deb|rpm)\.[a-z0-9.-]+[^"]*)\"""", re.I)


class NoRedirect(urllib.request.HTTPRedirectHandler):
    def redirect_request(self, *args, **kwargs):
        return None


class Head(html.parser.HTMLParser):
    """Collects the refresh target and whether the page has a title."""

    def __init__(self):
        super().__init__()
        self.refresh = None
        self.title = False

    def handle_starttag(self, tag, attrs):
        attrs = {name: value or "" for name, value in attrs}
        if tag == "title":
            self.title = True
        if tag == "meta" and attrs.get("http-equiv", "").lower() == "refresh":
            _, _, target = attrs.get("content", "").partition("=")
            self.refresh = target.strip(" '\"")


def redirect_targets(body):
    """Every address the page sends the reader to; none for a real page."""
    head = Head()
    head.feed(body)
    if head.refresh is None:
        return head, []
    return head, [head.refresh] + SCRIPT_REDIRECT.findall(body)


OPENER = urllib.request.build_opener(NoRedirect)


def fetch(url):
    """Return (status, location, body) without following a redirect."""
    request = urllib.request.Request(url, headers={"User-Agent": "docs-check"})
    for attempt in range(3):
        try:
            with OPENER.open(request, timeout=20) as reply:
                return reply.status, None, reply.read().decode("utf-8", "replace")
        except urllib.error.HTTPError as error:
            if error.code < 500 or attempt == 2:
                return error.code, error.headers.get("Location"), ""
        except (OSError, http.client.HTTPException):
            if attempt == 2:
                raise
        time.sleep(1 + attempt)


def open_page(url, origin, public_host=None, seen=()):
    """Follow `url` to its end. Return (problem or None, body)."""
    seen = list(seen)
    while True:
        url = urllib.parse.urldefrag(url).url
        if public_host and url.startswith(public_host + "/"):
            url = origin + url[len(public_host):]  # a built tree names its host
        if not url.startswith(origin + "/"):
            return None, ""  # sent on to another site; not a page of the book
        if url in seen:
            return "redirects to itself: " + " -> ".join(seen + [url]), ""
        seen.append(url)
        if len(seen) > MAX_HOPS:
            return "more than %d redirects: %s" % (MAX_HOPS, " -> ".join(seen)), ""
        try:
            status, location, body = fetch(url)
        except (OSError, http.client.HTTPException) as error:
            return "no answer from %s: %s" % (url, error), ""
        if status in (301, 302, 303, 307, 308) and location:
            target = location
        elif status != 200:
            return "answers %d: %s" % (status, " -> ".join(seen)), ""
        else:
            head, targets = redirect_targets(body)
            if not targets:
                if not head.title:
                    return "is not a page, it has no title: " + " -> ".join(seen), ""
                return None, body
            for other in targets[1:]:  # the script may name another address
                problem, _ = open_page(urllib.parse.urljoin(url, other), origin,
                                       public_host, seen)
                if problem:
                    return problem, ""
            target = targets[0]
        url = urllib.parse.urljoin(url, target)


class GitHubPages(http.server.SimpleHTTPRequestHandler):
    """Serve a tree with the address rules of GitHub Pages."""

    base = ""  # the prefix the tree was built for, such as /nightly

    def do_GET(self):
        path = urllib.parse.unquote(urllib.parse.urlsplit(self.path).path)
        address = path
        if self.base:
            if not path.startswith(self.base + "/"):
                return self.send_error(404)
            path = path[len(self.base):]
        root = pathlib.Path(self.directory).resolve()
        target = (root / path.lstrip("/")).resolve()
        if target != root and root not in target.parents:
            return self.send_error(404)
        if path.endswith("/"):
            found = target / "index.html"
        elif target.is_file():
            found = target
        else:
            found = target.with_name(target.name + ".html")
            if not found.is_file() and target.is_dir():
                self.send_response(301)
                self.send_header("Location", address + "/")
                self.send_header("Content-Length", "0")
                self.end_headers()
                return None
        if not found.is_file():
            return self.send_error(404)
        data = found.read_bytes()
        self.send_response(200)
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)
        return None

    def log_message(self, *args):
        pass


def open_package_link(link):
    parts = urllib.parse.urlsplit(link)
    host = "https://" + parts.netloc
    return open_page(host + (parts.path or "/"), host)


def site_map(origin, base):
    """Return (the host the site map names, the paths it lists)."""
    status, _, body = fetch(origin + base + "/sitemap.xml")
    if status != 200:
        sys.exit("FAIL: %s/sitemap.xml answers %d" % (origin + base, status))
    pages = [urllib.parse.urlsplit(loc)
             for loc in re.findall(r"<loc>\s*([^<\s]+)\s*</loc>", body)]
    if len(pages) < MIN_PAGES:
        sys.exit("FAIL: the site map lists %d pages, expected at least %d"
                 % (len(pages), MIN_PAGES))
    return "%s://%s" % pages[0][:2], [page.path or "/" for page in pages]


def old_paths(public):
    lines = (public / "_redirects").read_text(encoding="utf-8").splitlines()
    return [line.split(" ")[0] for line in lines if line.strip()]


def run(origin, base, extra, package_links):
    public_host, pages = site_map(origin, base)
    paths = list(dict.fromkeys(pages + extra))
    problems, packages = [], {}
    with concurrent.futures.ThreadPoolExecutor(WORKERS) as pool:
        results = pool.map(lambda path: open_page(origin + path, origin, public_host), paths)
        for path, (problem, body) in zip(paths, results):
            if problem:
                problems.append("%s %s" % (path, problem))
            for link in PACKAGE_LINK.findall(body):
                packages.setdefault(link, path)
        if package_links:
            answers = pool.map(open_package_link, packages)
            for (link, path), (problem, _) in zip(packages.items(), answers):
                if problem:
                    problems.append("%s links to %s, which %s" % (path, link, problem))
    for problem in problems:
        print("FAIL: " + problem)
    print("%d pages of the site map and %d old addresses opened, %d package links %s, %d problems"
          % (len(pages), len(paths) - len(set(pages)), len(packages),
             "opened" if package_links else "not opened", len(problems)))
    return 1 if problems else 0


def main():
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    where = parser.add_mutually_exclusive_group(required=True)
    where.add_argument("--url", help="a published book, without a trailing slash")
    where.add_argument("--public", type=pathlib.Path, help="a built public/ directory")
    parser.add_argument("--base", default="",
                        help="with --public: the prefix it was built for, such as /nightly")
    parser.add_argument("--package-links", action="store_true",
                        help="also open the deb./rpm. links on the pages (network)")
    args = parser.parse_args()
    if args.url:
        url = urllib.parse.urlsplit(args.url.rstrip("/"))
        return run("%s://%s" % url[:2], url.path, [], args.package_links)
    GitHubPages.base = args.base.rstrip("/")
    handler = functools.partial(GitHubPages, directory=str(args.public))
    server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), handler)
    threading.Thread(target=server.serve_forever, daemon=True).start()
    try:
        return run("http://127.0.0.1:%d" % server.server_port, GitHubPages.base,
                   old_paths(args.public), args.package_links)
    finally:
        server.shutdown()


if __name__ == "__main__":
    sys.exit(main())
