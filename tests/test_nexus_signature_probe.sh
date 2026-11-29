#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# SPDX-FileCopyrightText: 2026 The Linux Foundation

# Self-test for tests/nexus_signature_probe.sh (#114): how a case
# records a signing failure or a failed registry read. No Nexus runs
# here, so the test sources the probe and runs its probe_case,
# inspect_registry and confirm_strict against a fake cosign, with docker replaced by a
# function that reports the registry up or down, and curl by a fake
# registry:
#
# - an upload whose content the registry rejects, with the registry
#   still up, is 'refused', with the full log kept
# - any other signing failure is 'inconclusive', and
#   report_inconclusive fails on it: a local or transport error, and
#   a registry that answers /v2/ but fails the upload with a server or
#   auth error, or fails a read cosign needs first
# - a registry that stopped answering, whether signing or only
#   verification failed, stops the probe rather than record a result
# - a failed read of what the registry holds, the tag list or the
#   bundle referrer say, marks the inventory inconclusive, not empty,
#   and report_inconclusive fails on it
# - the bundle referrer's types and subject are recorded
# - a repository whose strictContentTypeValidation cannot be read
#   back, or differs from the value asked for, stops the probe
#
# Usage: bash tests/test_nexus_signature_probe.sh
# Needs bash and jq.

set -euo pipefail

root=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)

work=$(mktemp -d)
trap 'rm -rf "${work}"' EXIT

failures=0

fail() {
  echo "FAIL: $1"
  failures=$((failures + 1))
}

# expect DESCRIPTION ACTUAL EXPECTED
expect() {
  if [ "$2" = "$3" ]; then
    echo "ok: $1"
  else
    fail "$1: got '$2', expected '$3'"
  fi
}

# shellcheck source=/dev/null
. "${root}/tests/nexus_signature_probe.sh"
set +e

# A fake cosign: FAKE_SIGN and FAKE_VERIFY pick what sign and verify
# print and how they exit. A long tail of output checks that the logs
# keep what the JSON summary cuts.
cat > "${work}/cosign" << 'EOF'
#!/usr/bin/env bash
filler() { for i in $(seq 1 40); do echo "detail line ${i} of the output"; done; }
case "$1" in
  sign)
    case "${FAKE_SIGN}" in
      ok) exit 0 ;;
      refused)
        filler
        echo 'Error: signing [x]: PUT http://localhost:8082/v2/probe/bundle-single/manifests/sha256-abc: MANIFEST_INVALID: manifest invalid'
        exit 1 ;;
      status400)
        echo 'Error: signing [x]: PUT http://localhost:8082/v2/probe/bundle-single/manifests/sha256-abc: unexpected status code 400 Bad Request: content type not allowed'
        exit 1 ;;
      server)
        echo 'Error: signing [x]: PUT http://localhost:8082/v2/probe/bundle-single/manifests/sha256-abc: unexpected status code 503 Service Unavailable'
        exit 1 ;;
      auth)
        echo 'Error: signing [x]: PUT http://localhost:8082/v2/probe/bundle-single/manifests/sha256-abc: UNAUTHORIZED: authentication required'
        exit 1 ;;
      read)
        echo 'Error: signing [x]: GET http://localhost:8082/v2/probe/bundle-single/manifests/sha256:abc: MANIFEST_UNKNOWN: manifest unknown'
        exit 1 ;;
      transport)
        echo 'Error: Put "http://localhost:8082/v2/": dial tcp [::1]:8082: connect: connection refused'
        exit 1 ;;
      local)
        echo 'Error: reading key: decrypt: encrypted: decryption failed'
        exit 1 ;;
    esac ;;
  verify)
    if [ "${FAKE_VERIFY}" = 'ok' ]; then exit 0; fi
    filler
    echo 'Error: no signatures found'
    exit 1 ;;
esac
exit 2
EOF
chmod +x "${work}/cosign"

# Read by the probe's functions
export COSIGN_V3="${work}/cosign" COSIGN_V2_6='' COSIGN_V2_OLD=''
export LOGS_DIR="${work}/logs"
mkdir -p "${LOGS_DIR}"

# FAKE_REGISTRY: up, or down, as the container's running state
docker() {
  if [ "$1" = 'inspect' ]; then
    if [ "${FAKE_REGISTRY}" = 'up' ]; then echo true; else echo false; fi
  fi
}
# A fake registry behind curl: /v2/ answers 401, the signed image
# sha256:abc and its bundle fallback tag sha256-abc answer 200, and
# the referrers API 404. FAKE_TAGS sets the tag list's status, 000
# for no answer, as curl reports a transport failure; FAKE_TAGS_BODY
# replaces its 200 body. FAKE_IMAGE=cut answers the signed image 200
# and then fails the body read, as curl does on a dropped connection;
# FAKE_IMAGE_BODY replaces its 200 body.
# The fallback index lists the bundle referrer sha256:def (or
# FAKE_INDEX_BODY), whose read answers FAKE_REFERRER (default 200)
# with a manifest whose subject is FAKE_SUBJECT (default sha256:abc),
# or FAKE_REFERRER_BODY. The Nexus repositories API answers
# FAKE_REPO_STATUS (default 200) with strictContentTypeValidation
# FAKE_REPO_STRICT, or FAKE_REPO_BODY.
curl() {
  local out='' url='' status body='' rc=0
  while [ "$#" -gt 0 ]; do
    case "$1" in
      -o) out="$2"; shift 2 ;;
      -u | -H | -w | -X | -D | --data) shift 2 ;;
      -*) shift ;;
      *) url="$1"; shift ;;
    esac
  done
  case "${url}" in
    */v2/) status=401 ;;
    */tags/list)
      status="${FAKE_TAGS:-200}"
      body='{"name":"probe/bundle-single","tags":["single","sha256-abc"]}'
      body="${FAKE_TAGS_BODY:-${body}}" ;;
    */referrers/*) status=404 ;;
    */manifests/sha256:abc)
      status=200
      body='{"schemaVersion":2,'
      body+='"mediaType":"application/vnd.oci.image.manifest.v1+json",'
      body+='"config":{"mediaType":"application/vnd.oci.image.config.v1+json"},'
      body+='"layers":[]}'
      body="${FAKE_IMAGE_BODY:-${body}}"
      if [ "${FAKE_IMAGE:-}" = 'cut' ]; then
        body='{"mediaType":"application/vnd.oci'
        rc=18
      fi ;;
    */manifests/sha256-abc)
      status=200
      body='{"schemaVersion":2,'
      body+='"mediaType":"application/vnd.oci.image.index.v1+json",'
      body+='"manifests":[{"digest":"sha256:def","artifactType":'
      body+='"application/vnd.oci.empty.v1+json"}]}'
      body="${FAKE_INDEX_BODY:-${body}}" ;;
    */manifests/sha256:def)
      status="${FAKE_REFERRER:-200}"
      body='{"schemaVersion":2,'
      body+='"mediaType":"application/vnd.oci.image.manifest.v1+json",'
      body+='"artifactType":"application/vnd.dev.sigstore.bundle.v0.3+json",'
      body+='"config":{"mediaType":"application/vnd.oci.empty.v1+json"},'
      body+='"layers":[{"mediaType":'
      body+='"application/vnd.dev.sigstore.bundle.v0.3+json"}],'
      body+="\"subject\":{\"digest\":\"${FAKE_SUBJECT:-sha256:abc}\"}}"
      body="${FAKE_REFERRER_BODY:-${body}}" ;;
    */repositories/docker/hosted/*)
      status="${FAKE_REPO_STATUS:-200}"
      body="{\"name\":\"${url##*/}\",\"storage\":"
      body+="{\"strictContentTypeValidation\":${FAKE_REPO_STRICT:-true}}}"
      body="${FAKE_REPO_BODY:-${body}}" ;;
    *) status=404 ;;
  esac
  if [ "${status}" = '000' ]; then
    printf '000'
    return 7
  fi
  if [ "${status}" != '200' ]; then
    body='{"errors":[{"code":"UNAVAILABLE"}]}'
  fi
  if [ -n "${out}" ] && [ "${out}" != '/dev/null' ]; then
    printf '%s' "${body}" > "${out}"
  fi
  printf '%s' "${status}"
  return "${rc}"
}

# run_case SIGN VERIFY REGISTRY: probe_case's JSON in ${work}/case.json;
# its exit status. A subshell, as probe_case dies on a broken probe.
run_case() {
  rm -f "${LOGS_DIR}"/*
  (FAKE_SIGN="$1" FAKE_VERIFY="$2" FAKE_REGISTRY="$3" \
    probe_case localhost:8082 probe/bundle-single bundle on single \
    sha256:abc "${work}/cosign.key" "${work}/cosign.pub" \
    > "${work}/case.json" 2> "${work}/case.err")
}

field() {
  jq -r "$1" "${work}/case.json"
}

sign_log="${LOGS_DIR}/validation-on-bundle-single-sign.log"
verify_log="${LOGS_DIR}/validation-on-bundle-single-verify-v3.log"

# inspect_registry itself, against the fake registry
inventory=$(inspect_registry localhost:8082 probe/bundle-single sha256:abc)
expect 'tag list read: inventory complete' \
  "$(jq -r .inventory <<< "${inventory}")" complete
expect 'tag list read: fallback tag recorded' \
  "$(jq -r '.signature_tags | map(.tag) | join(",")' <<< "${inventory}")" \
  sha256-abc
expect 'tag list read: no read errors' \
  "$(jq -r '.read_errors | length' <<< "${inventory}")" 0

# The bundle referrer the fallback index lists, fetched by digest
expect 'referrer read: artifactType recorded' \
  "$(jq -r '.signature_tags[0].listed_manifests[0].artifact_type' \
    <<< "${inventory}")" application/vnd.dev.sigstore.bundle.v0.3+json
expect 'referrer read: config and layer types recorded' \
  "$(jq -r '.signature_tags[0].listed_manifests[0]
    | "\(.config_media_type) \(.layer_media_types | join(","))"' \
    <<< "${inventory}")" \
  'application/vnd.oci.empty.v1+json application/vnd.dev.sigstore.bundle.v0.3+json'
expect 'referrer read: subject is the signed image' \
  "$(jq -r '.signature_tags[0].listed_manifests[0].subject_is_signed_image' \
    <<< "${inventory}")" true

inventory=$(FAKE_SUBJECT='sha256:fff' \
  inspect_registry localhost:8082 probe/bundle-single sha256:abc)
expect 'referrer for another subject: recorded as such' \
  "$(jq -r '.signature_tags[0].listed_manifests[0]
    | "\(.subject_is_signed_image) \(.subject_digest)"' \
    <<< "${inventory}")" 'false sha256:fff'
expect 'referrer for another subject: inventory complete' \
  "$(jq -r .inventory <<< "${inventory}")" complete

for status in 503 000; do
  inventory=$(FAKE_REFERRER="${status}" \
    inspect_registry localhost:8082 probe/bundle-single sha256:abc)
  expect "referrer answered ${status}: inventory inconclusive" \
    "$(jq -r .inventory <<< "${inventory}")" inconclusive
  expect "referrer answered ${status}: read error named" \
    "$(jq -r '.read_errors[0]' <<< "${inventory}")" \
    "manifests/sha256:def answered ${status}"
  expect "referrer answered ${status}: status kept" \
    "$(jq -r '.signature_tags[0].listed_manifests[0].fetch_status' \
      <<< "${inventory}")" "${status}"
done

inventory=$(FAKE_REFERRER_BODY='[]' \
  inspect_registry localhost:8082 probe/bundle-single sha256:abc)
expect 'referrer answered 200 with no manifest: read error named' \
  "$(jq -r '.read_errors[0]' <<< "${inventory}")" \
  'manifests/sha256:def answered 200 with no manifest'

# A 200 that is no schema-2 manifest or index: {}, an error object,
# or a manifest missing its layers. Each read is a read error.
for body in '{}' '{"errors":[{"code":"UNKNOWN"}]}' \
    '{"schemaVersion":2,"config":{"mediaType":"x"}}' \
    '{"schemaVersion":1,"manifests":[]}'; do
  inventory=$(FAKE_REFERRER_BODY="${body}" \
    inspect_registry localhost:8082 probe/bundle-single sha256:abc)
  expect "referrer body ${body}: inventory inconclusive" \
    "$(jq -r .inventory <<< "${inventory}")" inconclusive
  expect "referrer body ${body}: read error named" \
    "$(jq -r '.read_errors[0]' <<< "${inventory}")" \
    'manifests/sha256:def answered 200 with no manifest'
  inventory=$(FAKE_INDEX_BODY="${body}" \
    inspect_registry localhost:8082 probe/bundle-single sha256:abc)
  expect "signature tag body ${body}: inventory inconclusive" \
    "$(jq -r .inventory <<< "${inventory}")" inconclusive
  expect "signature tag body ${body}: read error named" \
    "$(jq -r '.read_errors[0]' <<< "${inventory}")" \
    'manifests/sha256-abc answered 200 with no manifest'
  expect "signature tag body ${body}: status kept" \
    "$(jq -r '.signature_tags[0].fetch_status' <<< "${inventory}")" \
    '200 with no manifest'
  inventory=$(FAKE_IMAGE_BODY="${body}" \
    inspect_registry localhost:8082 probe/bundle-single sha256:abc)
  expect "image body ${body}: inventory inconclusive" \
    "$(jq -r .inventory <<< "${inventory}")" inconclusive
  expect "image body ${body}: read error named" \
    "$(jq -r '.read_errors[0]' <<< "${inventory}")" \
    'manifests/sha256:abc answered 200 with no manifest'
done

index_body='{"schemaVersion":2,"manifests":[{"artifactType":"x"}]}'
inventory=$(FAKE_INDEX_BODY="${index_body}" \
  inspect_registry localhost:8082 probe/bundle-single sha256:abc)
expect 'index entry with no digest: inventory inconclusive' \
  "$(jq -r .inventory <<< "${inventory}")" inconclusive
expect 'index entry with no digest: read error named' \
  "$(jq -r '.read_errors[0]' <<< "${inventory}")" \
  'manifests/sha256-abc lists no usable digest'

# Reading back strictContentTypeValidation after creating a repository
for strict in true false; do
  reported=$(FAKE_REPO_STRICT="${strict}" \
    confirm_strict probe-test "${strict}" 2> /dev/null)
  expect "repository reports ${strict}: confirmed" "$?" 0
  expect "repository reports ${strict}: value printed" \
    "${reported}" "${strict}"
done
(FAKE_REPO_STRICT=false confirm_strict probe-test true > /dev/null 2>&1)
expect 'repository reports false, created true: probe fails' "$?" 1
(FAKE_REPO_STATUS=503 confirm_strict probe-test true > /dev/null 2>&1)
expect 'repository read answered 503: probe fails' "$?" 1
(FAKE_REPO_BODY='{"name":"probe-test","storage":{}}' \
  confirm_strict probe-test true > /dev/null 2>&1)
expect 'repository read without the setting: probe fails' "$?" 1
(FAKE_REPO_BODY='{"storage":{"strictContentTypeValidation":"true"}}' \
  confirm_strict probe-test true > /dev/null 2>&1)
expect 'repository read with a string, not a boolean: probe fails' "$?" 1

for status in 503 000; do
  inventory=$(FAKE_TAGS="${status}" \
    inspect_registry localhost:8082 probe/bundle-single sha256:abc)
  expect "tag list answered ${status}: inventory inconclusive" \
    "$(jq -r .inventory <<< "${inventory}")" inconclusive
  expect "tag list answered ${status}: signature tags null, not empty" \
    "$(jq -c .signature_tags <<< "${inventory}")" null
  expect "tag list answered ${status}: status kept" \
    "$(jq -r .tags_list_status <<< "${inventory}")" "${status}"
  expect "tag list answered ${status}: read error named" \
    "$(jq -r '.read_errors[0]' <<< "${inventory}")" \
    "tags/list answered ${status}"
done

# A 200 tag list with no tags array says nothing of the tags held
for tags_body in '{}' '{"errors":[{"code":"UNKNOWN"}]}' \
    '{"name":"probe/bundle-single","tags":"sha256-abc"}' '[]'; do
  inventory=$(FAKE_TAGS_BODY="${tags_body}" \
    inspect_registry localhost:8082 probe/bundle-single sha256:abc)
  expect "tag list body ${tags_body}: inventory inconclusive" \
    "$(jq -r .inventory <<< "${inventory}")" inconclusive
  expect "tag list body ${tags_body}: signature tags null, not empty" \
    "$(jq -c .signature_tags <<< "${inventory}")" null
  expect "tag list body ${tags_body}: read error named" \
    "$(jq -r '.read_errors[0]' <<< "${inventory}")" \
    'tags/list answered 200 with no tag list'
done

# Headers said 200 but the body read failed: no answer, not a manifest
inventory=$(FAKE_IMAGE='cut' \
  inspect_registry localhost:8082 probe/bundle-single sha256:abc)
expect 'image body cut short: inventory inconclusive' \
  "$(jq -r .inventory <<< "${inventory}")" inconclusive
expect 'image body cut short: read error named' \
  "$(jq -r '.read_errors[0]' <<< "${inventory}")" \
  'manifests/sha256:abc answered 000'

run_case ok ok up
expect 'accepted case: probe_case succeeds' "$?" 0
expect 'accepted case: inventory complete' \
  "$(field .registry.inventory)" complete
expect 'accepted case: sign outcome' "$(field .sign.outcome)" accepted
expect 'accepted case: cosign v3 verifies' \
  "$(field '.verify[0].outcome')" pass
expect 'accepted case: log named in JSON' "$(field .sign.log)" \
  'logs/validation-on-bundle-single-sign.log'

run_case refused fail up
expect 'refused case: probe_case succeeds' "$?" 0
expect 'refused case: sign outcome' "$(field .sign.outcome)" refused
expect 'refused case: accepted is false' "$(field .sign.accepted)" false
case "$(field .sign.error)" in
  *MANIFEST_INVALID*) echo 'ok: refused case: registry error recorded' ;;
  *) fail "refused case: error lacks MANIFEST_INVALID: $(field .sign.error)" ;;
esac
expect 'refused case: full sign log kept' \
  "$(grep -c '^detail line' "${sign_log}")" 40
expect 'refused case: full verify log kept' \
  "$(grep -c '^detail line' "${verify_log}")" 40
expect 'refused case: verify log named in JSON' \
  "$(field '.verify[0].log')" \
  'logs/validation-on-bundle-single-verify-v3.log'

run_case status400 fail up
expect 'upload answered 400: sign outcome' "$(field .sign.outcome)" refused

# The registry answers /v2/ (curl reports 401 above), so only the
# error itself can tell these from a refusal
run_case server fail up
expect 'upload answered 503, registry up: sign outcome' \
  "$(field .sign.outcome)" inconclusive
run_case auth fail up
expect 'upload answered UNAUTHORIZED: sign outcome' \
  "$(field .sign.outcome)" inconclusive
run_case read fail up
expect 'prerequisite read failed: sign outcome' \
  "$(field .sign.outcome)" inconclusive

run_case local fail up
expect 'local signing error: probe_case succeeds' "$?" 0
expect 'local signing error: sign outcome' \
  "$(field .sign.outcome)" inconclusive
jq -n --slurpfile c "${work}/case.json" '{cases: $c}' \
  > "${work}/results.json"
report_inconclusive "${work}/results.json" 2> /dev/null
expect 'local signing error: report_inconclusive fails' "$?" 1

run_case transport fail up
expect 'transport error, registry up: sign outcome' \
  "$(field .sign.outcome)" inconclusive

# The registry dies after the last push: signing fails and the probe
# must stop, not record a refusal
run_case transport fail down
expect 'registry down when signing fails: probe_case fails' "$?" 1
expect 'registry down when signing fails: no case recorded' \
  "$(wc -c < "${work}/case.json" | tr -d ' ')" 0

# Signing succeeds, then the registry dies before verification ends
run_case ok fail down
expect 'registry down after verification: probe_case fails' "$?" 1

# Signing and verification succeed, but the tag list read fails: the
# case records no inventory and the probe fails, rather than report
# no signature tags
(FAKE_TAGS=503 run_case ok ok up)
expect 'tag list failed in a case: probe_case succeeds' "$?" 0
expect 'tag list failed in a case: inventory inconclusive' \
  "$(field .registry.inventory)" inconclusive
jq -n --slurpfile c "${work}/case.json" \
  '{nexus: {image: "sonatype/nexus3:test"},
    cosign: {signer: "cosign test", verifiers: []}, cases: $c}' \
  > "${work}/results.json"
report_inconclusive "${work}/results.json" 2> /dev/null
expect 'tag list failed in a case: report_inconclusive fails' "$?" 1
case "$(summary_table "${work}/results.json")" in
  *'inconclusive: tags/list answered 503'*)
    echo 'ok: tag list failed in a case: summary says inconclusive' ;;
  *) fail 'tag list failed in a case: summary lacks the read error' ;;
esac

# The summary shows the strict setting Nexus reported and the referrer
run_case ok ok up
jq -n --slurpfile c "${work}/case.json" \
  '{nexus: {image: "sonatype/nexus3:test",
            repositories: [{name: "probe-strict", port: 8082,
              strict_content_type_validation_requested: true,
              strict_content_type_validation_reported: true}]},
    cosign: {signer: "cosign test", verifiers: []}, cases: $c}' \
  > "${work}/results.json"
summary=$(summary_table "${work}/results.json")
case "${summary}" in
  *'probe-strict` (port 8082): true'*)
    echo 'ok: summary shows the reported strict setting' ;;
  *) fail 'summary lacks the reported strict setting' ;;
esac
case "${summary}" in
  *'application/vnd.dev.sigstore.bundle.v0.3+json (config application/vnd.oci.empty.v1+json;'*'subject the signed image)'*)
    echo 'ok: summary shows the bundle referrer' ;;
  *) fail 'summary lacks the bundle referrer' ;;
esac

jq -n --slurpfile c <(jq -n '{format: "bundle", sign: {outcome: "accepted"},
    registry: {inventory: "complete"}}') \
  '{cases: $c}' > "${work}/results.json"
report_inconclusive "${work}/results.json"
expect 'no inconclusive case: report_inconclusive succeeds' "$?" 0

if [ "${failures}" -gt 0 ]; then
  echo "${failures} check(s) failed"
  exit 1
fi
echo 'All checks passed'
