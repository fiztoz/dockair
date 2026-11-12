#!/usr/bin/env python3
"""Prove that one selected Swift test case ran exactly once, and passed.

    verify-phase2-result.py --expect <case-name> --report <base.xml>

`swift test --filter <case> --xunit-output <base.xml>` is the only artifact that
says whether the selection executed anything: a filter that matches no test
prints a warning and still exits 0, and a case disabled by its own trait is
reported as skipped while `swift test` still exits 0. "The filter exited 0" is
therefore not evidence that the case ran, let alone that it passed.

This helper answers exactly one question, exit 0 for yes and 1 for no: did this
one case run, exactly once, and pass without being skipped?

It reads both names Swift may use for the report - `<base>.xml` and
`<base>-swift-testing.xml` - because the toolchain decides between the XCTest
and Swift Testing layouts. Documents that contain no test case at all are the
empty sibling report, not a contradiction.

It writes nothing, calls no external tool, needs only the Python standard
library, and never prints report contents: a rejection is a static reason plus
the counts and the case name the caller already knows.
"""

import argparse
import os
import stat
import sys
import xml.etree.ElementTree as ElementTree

# The one target that owns the selected cases. A report from anywhere else means
# the filter selected a different suite than the profile believes it selected.
CLASSNAME = "DockAirCoreTests"

# A report for a single case is a few hundred bytes. Anything near this bound is
# not a report this profile wrote, so it is refused instead of parsed.
MAX_REPORT_BYTES = 1 << 20

# ElementTree does not resolve external entities, and a JUnit report has no use
# for a document type or entity declaration. Refusing them keeps entity
# expansion out of the parser entirely.
UNSUPPORTED_MARKERS = (b"<!DOCTYPE", b"<!ENTITY")

SUITE_TAGS = ("testsuite", "testsuites")

# Suite attributes that must agree with "exactly one case ran, and it passed".
# A suite that disagrees contradicts its own test case.
FATAL_COUNT_ATTRIBUTES = ("failures", "errors", "skipped", "disabled")


class Rejected(Exception):
    """A report that does not prove the selected case ran and passed."""


def report_candidates(base):
    """The report paths Swift may have written for `--xunit-output base`."""
    stem, extension = os.path.splitext(base)
    return (base, stem + "-swift-testing" + extension)


def read_document(path):
    """Parse one report, refusing everything that is not a small plain XML file."""
    try:
        info = os.lstat(path)
    except OSError:
        raise Rejected("the report cannot be inspected")
    if not stat.S_ISREG(info.st_mode):
        raise Rejected("the report is not a regular file")
    if info.st_size == 0:
        raise Rejected("the report is empty")
    if info.st_size > MAX_REPORT_BYTES:
        raise Rejected("the report is larger than a single case report")
    try:
        with open(path, "rb") as handle:
            payload = handle.read(MAX_REPORT_BYTES + 1)
    except OSError:
        raise Rejected("the report cannot be read")
    if len(payload) > MAX_REPORT_BYTES:
        raise Rejected("the report is larger than a single case report")
    for marker in UNSUPPORTED_MARKERS:
        if marker in payload:
            raise Rejected("the report is not a plain report document")
    try:
        return ElementTree.fromstring(payload)
    except ElementTree.ParseError:
        raise Rejected("the report is malformed XML")


def count_attribute(element, name):
    """One suite count, or None when the attribute is absent."""
    raw = element.get(name)
    if raw is None:
        return None
    value = raw.strip()
    if not value.isdigit():
        raise Rejected("a reported suite count is not a whole number")
    return int(value)


def assert_one_case_ran(cases):
    if not cases:
        raise Rejected("zero test cases were reported")
    if len(cases) > 1:
        raise Rejected("more than one test case was reported")


def assert_selected_case(case, expected):
    name = (case.get("name") or "").strip()
    if name != expected + "()":
        raise Rejected("the reported case is not the selected case")
    if (case.get("classname") or "").strip() != CLASSNAME:
        raise Rejected("the reported case is not in the expected test target")
    for tag in ("skipped", "failure", "error"):
        if case.find(tag) is not None:
            raise Rejected("the selected case did not pass")


def assert_suite_counts(root):
    """A suite that counts anything other than one passing case is a contradiction."""
    elements = [root]
    elements.extend(element for element in root.iter() if element.tag in SUITE_TAGS)
    for element in elements:
        if element.tag not in SUITE_TAGS:
            continue
        tests = count_attribute(element, "tests")
        if tests is not None and tests != 1:
            raise Rejected("the reported suite counts contradict the reported case")
        for attribute in FATAL_COUNT_ATTRIBUTES:
            if count_attribute(element, attribute):
                raise Rejected("the reported suite counts contradict the reported case")


def prove(expected, base):
    documents = [read_document(path) for path in report_candidates(base) if os.path.lexists(path)]
    if not documents:
        raise Rejected("no report was written for the selected case")
    cases = [case for document in documents for case in document.iter("testcase")]
    assert_one_case_ran(cases)
    assert_selected_case(cases[0], expected)
    # Only a document that actually holds a case is checked against its own
    # counts; an empty sibling report from the other test layout reports nothing,
    # which is not a contradiction.
    for document in documents:
        if next(document.iter("testcase"), None) is not None:
            assert_suite_counts(document)


def main(argv):
    parser = argparse.ArgumentParser(
        description="Prove one selected Swift test case ran exactly once and passed.",
    )
    parser.add_argument("--expect", required=True, metavar="CASE", help="the case the pass selected")
    parser.add_argument("--report", required=True, metavar="BASE", help="the --xunit-output base path")
    arguments = parser.parse_args(argv)
    expected = arguments.expect.strip()
    if not expected or "/" in expected:
        parser.error("--expect must name a single test case")

    try:
        prove(expected, arguments.report)
    except Rejected as rejection:
        print("phase2-result: %s" % rejection, file=sys.stderr)
        return 1
    print("phase2-result: %s ran exactly once and passed" % expected)
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))