#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# SPDX-FileCopyrightText: 2026 The Linux Foundation

# Regression test for the merge lane's gate-then-stage condition
# (#120). snapshot-publish must run only when every enabled gate has
# passed, and a gate disabled by its input must not hold it back
# (#90). The dry-run legs in testing.yaml prove the passing and
# disabled cases end to end, but cannot fail a gate without failing
# the run, so this test covers the failure cases. It also checks
# release test concurrency and the release attachment/promotion gates.
#
# It extracts the job's 'if:' expression from merge.yaml and
# evaluates it, as GitHub would, over named cases and then over every
# combination of gate results and toggles, checking that no failed or
# cancelled gate ever admits a publish.
#
# Usage: tests/test_merge_gating.sh
# Needs bash, python3, yq (either the Go or the Python implementation).

set -euo pipefail

root=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)

expr=$(yq -r '.jobs."snapshot-publish".if' \
  "${root}/.github/workflows/merge.yaml")
if [ -z "${expr}" ] || [ "${expr}" = 'null' ]; then
  echo "FAIL: no 'if' on the snapshot-publish job of merge.yaml"
  exit 1
fi

tests_expr=$(yq -r '.jobs.tests.if' \
  "${root}/.github/workflows/build-test-release.yaml")
tests_needs=$(yq -r '.jobs.tests.needs[]' \
  "${root}/.github/workflows/build-test-release.yaml")
attach_expr=$(yq -r '.jobs."attach-artefacts".if' \
  "${root}/.github/workflows/build-test-release.yaml")
attach_needs=$(yq -r '.jobs."attach-artefacts".needs[]' \
  "${root}/.github/workflows/build-test-release.yaml")
promote_expr=$(yq -r '.jobs."promote-release".if' \
  "${root}/.github/workflows/build-test-release.yaml")
promote_needs=$(yq -r '.jobs."promote-release".needs[]' \
  "${root}/.github/workflows/build-test-release.yaml")

EXPR="${expr}" \
  TESTS_EXPR="${tests_expr}" \
  TESTS_NEEDS="${tests_needs}" \
  ATTACH_EXPR="${attach_expr}" \
  ATTACH_NEEDS="${attach_needs}" \
  PROMOTE_EXPR="${promote_expr}" \
  PROMOTE_NEEDS="${promote_needs}" \
  python3 - <<'EOF'
import itertools
import os
import re
import sys

GATES = ("dockerfile-lint", "tests", "sbom", "grype")
TOGGLES = ("lint_enabled", "sbom_enabled", "grype_enabled")
RESULTS = ("success", "failure", "skipped", "cancelled")
RELEASE_RESULTS = ("success", "failure", "skipped", "cancelled")
RELEASE_TOGGLES = ("lint_enabled", "sbom_enabled", "grype_enabled")

def compile_expression(expression, label):
    source = expression.strip()
    match = re.fullmatch(r"\$\{\{(.*)\}\}", source, re.S)
    if not match:
        sys.exit(f"FAIL: {label} is not a ${{{{ }}}} expression: {source}")
    body = match.group(1)

    # Translate only the supported condition syntax; reject everything
    # else instead of guessing at workflow expression semantics.
    allowed = re.compile(
        r"""\s+|\(|\)|&&|\|\||==|!=|!|'[^']*'|cancelled\(\)
        |needs\.[A-Za-z0-9_-]+\.result|inputs\.[A-Za-z0-9_]+""",
        re.X,
    )
    out, pos = [], 0
    while pos < len(body):
        token = allowed.match(body, pos)
        if not token:
            sys.exit(
                f"FAIL: unsupported syntax in {label} at: "
                f"{body[pos:pos + 40]!r}"
            )
        value = token.group(0)
        if value == "&&":
            value = " and "
        elif value == "||":
            value = " or "
        elif value == "!":
            value = " not "
        elif value == "cancelled()":
            value = "cancelled"
        elif value.startswith("needs."):
            value = f"needs[{value.split('.')[1]!r}]"
        elif value.startswith("inputs."):
            value = f"inputs[{value.split('.')[1]!r}]"
        out.append(value)
        pos = token.end()
    return compile("".join(out).strip(), f"{label}.if", "eval"), body


code, body = compile_expression(os.environ["EXPR"], "snapshot-publish")

missing = [g for g in GATES if f"needs.{g}.result" not in body]
if missing:
    sys.exit(f"FAIL: condition ignores gate(s): {', '.join(missing)}")


def publishes(results=None, cancelled=False, **toggles):
    needs = {"resolve-version": "success", "build": "success"}
    needs.update(dict.fromkeys(GATES, "success"))
    needs.update(results or {})
    inputs = dict.fromkeys(TOGGLES, True)
    inputs.update(toggles)
    return bool(eval(code, {}, {
        "needs": needs, "inputs": inputs, "cancelled": cancelled}))


failures = 0


def case(description, expected, *args, **kwargs):
    global failures
    actual = publishes(*args, **kwargs)
    if actual == expected:
        print(f"ok: {description}")
    else:
        print(f"FAIL: {description}: publish={actual}, want {expected}")
        failures += 1


case("every gate passes", True)
for gate in GATES:
    case(f"{gate} failing blocks the publish", False, {gate: "failure"})
case("a cancelled run publishes nothing", False, cancelled=True)
case("a failed build publishes nothing", False, {"build": "failure"})
case("a failed version resolution publishes nothing", False,
     {"resolve-version": "failure"})
case("lint disabled does not block", True,
     {"dockerfile-lint": "skipped"}, lint_enabled=False)
case("SBOM disabled (so no scan) does not block", True,
     {"sbom": "skipped", "grype": "skipped"}, sbom_enabled=False)
case("Grype disabled does not block", True,
     {"grype": "skipped"}, grype_enabled=False)
case("every optional gate disabled does not block", True,
     {"dockerfile-lint": "skipped", "sbom": "skipped",
      "grype": "skipped"},
     lint_enabled=False, sbom_enabled=False, grype_enabled=False)
case("an SBOM failure blocks even with Grype disabled", False,
     {"sbom": "failure", "grype": "skipped"}, grype_enabled=False)
case("a scan skipped by an SBOM failure blocks", False,
     {"sbom": "failure", "grype": "skipped"})
case("lint skipped while enabled blocks", False,
     {"dockerfile-lint": "skipped"})
case("SBOM skipped while enabled blocks", False,
     {"sbom": "skipped", "grype": "skipped"})
case("SBOM skipped while enabled blocks with Grype disabled", False,
     {"sbom": "skipped", "grype": "skipped"}, grype_enabled=False)
case("Grype skipped while enabled blocks", False,
     {"grype": "skipped"})
case("tests skipped blocks (tests has no toggle)", False,
     {"tests": "skipped"})

# Exhaustively: whatever the toggles, a failed or cancelled gate
# never admits a publish, and all gates passing always does.
combos = 0
for results in itertools.product(RESULTS, repeat=len(GATES)):
    for flags in itertools.product((True, False), repeat=len(TOGGLES)):
        combos += 1
        res = dict(zip(GATES, results))
        tog = dict(zip(TOGGLES, flags))
        got = publishes(res, **tog)
        bad = {"failure", "cancelled"} & set(results)
        if bad and got:
            print(f"FAIL: publishes despite {res} with {tog}")
            failures += 1
        if set(results) == {"success"} and not got:
            print(f"FAIL: all gates passed but no publish with {tog}")
            failures += 1
print(f"ok: {combos} result/toggle combinations hold the invariants")

if failures == 0:
    print("All merge gating tests passed")


def parse_needs(raw, label):
    values = raw.splitlines()
    if (not values
            or any(not re.fullmatch(r"[a-z0-9-]+", value)
                   for value in values)
            or len(values) != len(set(values))):
        sys.exit(f"FAIL: malformed or missing {label} needs: {raw!r}")
    return set(values)


def check(description, condition):
    global failures
    if condition:
        print(f"ok: {description}")
    else:
        print(f"FAIL: {description}")
        failures += 1


TESTS_NEEDS = parse_needs(os.environ["TESTS_NEEDS"], "tests")
ATTACH_NEEDS = parse_needs(os.environ["ATTACH_NEEDS"], "attach-artefacts")
PROMOTE_NEEDS = parse_needs(os.environ["PROMOTE_NEEDS"], "promote-release")
tests_code, tests_body = compile_expression(
    os.environ["TESTS_EXPR"], "release tests"
)
attach_code, attach_body = compile_expression(
    os.environ["ATTACH_EXPR"], "release attachment"
)
promote_code, promote_body = compile_expression(
    os.environ["PROMOTE_EXPR"], "release promotion"
)

check(
    "release tests need only build, docker-metadata and tag-validate",
    TESTS_NEEDS == {"build", "docker-metadata", "tag-validate"},
)
check(
    "release attachment directly needs all audit and data jobs",
    ATTACH_NEEDS == {
        "tag-validate", "docker-metadata", "build", "tests",
        "dockerfile-lint", "sbom", "grype",
    },
)
check(
    "release promotion keeps its tag, build, attachment and signing needs",
    PROMOTE_NEEDS == {"tag-validate", "build", "attach-artefacts", "sign"},
)

release_conditions = (
    ("release tests", tests_body, TESTS_NEEDS),
    ("release attachment", attach_body, ATTACH_NEEDS),
    ("release promotion", promote_body, PROMOTE_NEEDS),
)
for label, expression, needs in release_conditions:
    references = set(re.findall(r"needs\.([A-Za-z0-9_-]+)\.result", expression))
    check(f"{label} references only direct needs", references <= needs)
    check(f"{label} explicitly checks cancellation", "!cancelled()" in expression)
print("Release wiring assertions complete")
if failures == 0:
    print("Release wiring checks passed")


def evaluate(compiled, results, toggles, cancelled):
    return bool(eval(compiled, {}, {
        "needs": results,
        "inputs": toggles,
        "cancelled": cancelled,
    }))


def release_test_case(description, expected, results=None, cancelled=False,
                      **toggles):
    actual_results = {
        "build": "success",
        "docker-metadata": "success",
        "tag-validate": "success",
        "dockerfile-lint": "success",
        "sbom": "success",
        "grype": "success",
    }
    actual_results.update(results or {})
    actual_toggles = dict.fromkeys(RELEASE_TOGGLES, True)
    actual_toggles.update(toggles)
    check(
        description,
        evaluate(tests_code, actual_results, actual_toggles, cancelled)
        == expected,
    )


release_test_case("release tests run after a successful build", True)
for audit in ("dockerfile-lint", "sbom", "grype"):
    release_test_case(
        f"failed {audit} does not gate release tests",
        True,
        {audit: "failure"},
    )
release_test_case(
    "empty test_command still admits the release tests job",
    True,
    test_command="",
)
for result in ("failure", "skipped", "cancelled"):
    release_test_case(
        f"{result} build blocks release tests",
        False,
        {"build": result},
    )
release_test_case("cancelled workflow blocks release tests", False, cancelled=True)

release_test_combinations = 0
release_test_matrix_passes = True
for build, audits, flags, is_cancelled in itertools.product(
        RELEASE_RESULTS,
        itertools.product(RELEASE_RESULTS, repeat=3),
        itertools.product((True, False), repeat=3),
        (False, True)):
    release_test_combinations += 1
    results = {
        "build": build,
        "dockerfile-lint": audits[0],
        "sbom": audits[1],
        "grype": audits[2],
    }
    toggles = dict(zip(RELEASE_TOGGLES, flags))
    expected = build == "success" and not is_cancelled
    actual = evaluate(tests_code, results, toggles, is_cancelled)
    if actual != expected:
        release_test_matrix_passes = False
check(
    f"release test eligibility holds for "
    f"{release_test_combinations} result/toggle combinations",
    release_test_matrix_passes and release_test_combinations == 4096,
)


def attachment_expected(results, toggles, cancelled):
    return (
        not cancelled
        and results["build"] == "success"
        and results["tests"] == "success"
        and (
            results["dockerfile-lint"] == "success"
            or (results["dockerfile-lint"] == "skipped"
                and not toggles["lint_enabled"])
        )
        and (
            results["sbom"] == "success"
            or (results["sbom"] == "skipped"
                and not toggles["sbom_enabled"])
        )
        and (
            results["grype"] == "success"
            or (results["grype"] == "skipped"
                and (not toggles["grype_enabled"]
                     or not toggles["sbom_enabled"]))
        )
    )


def attachment_case(description, expected, updates=None, cancelled=False,
                    **toggles):
    results = dict.fromkeys(ATTACH_NEEDS, "success")
    results.update(updates or {})
    inputs = dict.fromkeys(RELEASE_TOGGLES, True)
    inputs.update(toggles)
    check(
        description,
        evaluate(attach_code, results, inputs, cancelled) == expected,
    )


attachment_case("all release attachment gates pass", True)
for job in ("build", "tests", "dockerfile-lint", "sbom", "grype"):
    for result in ("failure", "cancelled"):
        attachment_case(
            f"{result} {job} blocks release attachment",
            False,
            {job: result},
        )
attachment_case(
    "disabled lint skip permits attachment",
    True,
    {"dockerfile-lint": "skipped"},
    lint_enabled=False,
)
attachment_case(
    "disabled SBOM and resulting Grype skips permit attachment",
    True,
    {"sbom": "skipped", "grype": "skipped"},
    sbom_enabled=False,
)
attachment_case(
    "disabled Grype skip permits attachment",
    True,
    {"grype": "skipped"},
    grype_enabled=False,
)
attachment_case(
    "all optional audits disabled permits attachment",
    True,
    {
        "dockerfile-lint": "skipped",
        "sbom": "skipped",
        "grype": "skipped",
    },
    lint_enabled=False,
    sbom_enabled=False,
    grype_enabled=False,
)
attachment_case(
    "SBOM failure blocks attachment when Grype is disabled",
    False,
    {"sbom": "failure", "grype": "skipped"},
    grype_enabled=False,
)
attachment_case(
    "SBOM failure with Grype skipped blocks attachment",
    False,
    {"sbom": "failure", "grype": "skipped"},
)
for job in ("dockerfile-lint", "sbom", "grype"):
    attachment_case(
        f"unexpectedly skipped enabled {job} blocks attachment",
        False,
        {job: "skipped"},
    )
attachment_case("skipped tests block release attachment", False, {"tests": "skipped"})
attachment_case("failed build blocks release attachment", False, {"build": "failure"})
attachment_case(
    "cancelled workflow blocks release attachment",
    False,
    cancelled=True,
)
all_audits_failed = {
    "dockerfile-lint": "failure",
    "sbom": "failure",
    "grype": "failure",
}
release_test_case(
    "tests remain eligible when every audit fails",
    True,
    all_audits_failed,
)
attachment_case(
    "attachment remains blocked when every audit fails but tests can run",
    False,
    all_audits_failed,
)

attachment_combinations = itertools.product(
    RELEASE_RESULTS,
    RELEASE_RESULTS,
    RELEASE_RESULTS,
    RELEASE_RESULTS,
    RELEASE_RESULTS,
    itertools.product((True, False), repeat=3),
    (False, True),
)
attachment_count = 0
attachment_matrix_passes = True
for build, tests, lint, sbom, grype, flags, is_cancelled in attachment_combinations:
    attachment_count += 1
    results = dict(zip(
        ("build", "tests", "dockerfile-lint", "sbom", "grype"),
        (build, tests, lint, sbom, grype),
    ))
    toggles = dict(zip(RELEASE_TOGGLES, flags))
    expected = attachment_expected(results, toggles, is_cancelled)
    actual = evaluate(attach_code, results, toggles, is_cancelled)
    if actual != expected:
        attachment_matrix_passes = False
check(
    f"release attachment eligibility holds for {attachment_count} "
    f"result/toggle combinations",
    attachment_matrix_passes and attachment_count == 16384,
)


def promotion_case(description, expected, attachment="success", sign="success",
                   cancelled=False):
    check(
        description,
        evaluate(
            promote_code,
            {"attach-artefacts": attachment, "sign": sign},
            {},
            cancelled,
        ) == expected,
    )


promotion_case("successful attachment and signing permit promotion", True)
promotion_case("failed signing blocks promotion", False, sign="failure")
promotion_case("cancelled signing blocks promotion", False, sign="cancelled")
promotion_case("legitimate signing skip permits promotion", True, sign="skipped")
promotion_case("failed attachment blocks promotion", False, attachment="failure")
promotion_case("skipped attachment blocks promotion", False, attachment="skipped")
promotion_case(
    "cancelled workflow blocks promotion",
    False,
    cancelled=True,
)
promotion_combinations = 0
promotion_matrix_passes = True
for attachment, sign, is_cancelled in itertools.product(
        RELEASE_RESULTS, RELEASE_RESULTS, (False, True)):
    promotion_combinations += 1
    expected = (
        not is_cancelled
        and attachment == "success"
        and sign in ("success", "skipped")
    )
    actual = evaluate(
        promote_code,
        {"attach-artefacts": attachment, "sign": sign},
        {},
        is_cancelled,
    )
    if actual != expected:
        promotion_matrix_passes = False
check(
    f"release promotion eligibility holds for {promotion_combinations} "
    f"result/cancellation combinations",
    promotion_matrix_passes and promotion_combinations == 32,
)

if failures == 0:
    print("Release condition checks passed")
if failures:
    print(f"{failures} failure(s)")
    sys.exit(1)
print("All release wiring and condition tests passed")
EOF
