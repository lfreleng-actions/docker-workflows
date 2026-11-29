#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# SPDX-FileCopyrightText: 2026 The Linux Foundation

# Regression test for the merge lane's tag methods (#109).
# docker-tags-action holds the tag rules, and its own suite tests
# them. This test checks how merge.yaml wires it in:
# - the tag_method and tag_stream inputs, and the gerrit-validate
#   step that refuses a bad value before anything builds, run as
#   GitHub runs a 'shell: bash' step;
# - discovery reads container-tag.yaml under yaml-file alone;
# - resolve-version requires a version.properties version only when
#   no tag_method is set, and an X.Y.Z one whenever a version exists;
# - snapshot-publish hands images_json, the two inputs and the
#   version to docker-tags-action before the publish step, and that
#   step pushes what the action returned and computes no tag: run
#   against a stub docker, each image takes its own entry, one with
#   none takes the common tags, one left with no tags fails before
#   any push, and snapshot_tags lists every reference in order;
# - snapshot-publish, which rewrites the mutable tags promotion reads,
#   waits for this run's release-publish without gating on its
#   result, and shares the promotion concurrency group.
#
# Usage: bash tests/test_tag_method_wiring.sh
# Needs bash, jq and yq (either the Go or the Python implementation).

set -euo pipefail

root=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
workflow="${root}/.github/workflows/merge.yaml"

work=$(mktemp -d)
trap 'rm -rf "${work}"' EXIT

failures=0

# check DESCRIPTION ACTUAL EXPECTED
check() {
  if [ "$2" = "$3" ]; then
    echo "ok: $1"
  else
    echo "FAIL: $1: got '$2', expected '$3'"
    failures=$((failures + 1))
  fi
}

# step JOB ID FIELD: one field of a step, by its id
step() {
  yq -r ".jobs.\"$1\".steps[] | select(.id == \"$2\") | .$3" "${workflow}"
}

# step_index JOB ID: the position of a step, by its id
step_index() {
  yq -r ".jobs.\"$1\".steps | to_entries[]
    | select(.value.id == \"$2\") | .key" "${workflow}"
}

# run_case DESCRIPTION EXPECTED SCRIPT [NAME=VALUE ...]
# Runs SCRIPT with the given environment. EXPECTED is 'ok', or the
# start of the error the script must fail with.
run_case() {
  local description="$1" expected="$2" script="$3" status=0
  shift 3
  env -i PATH="${work}/bin:${PATH}" HOME="${work}" \
    GITHUB_OUTPUT="${work}/output" GITHUB_STEP_SUMMARY="${work}/summary" \
    "$@" bash --noprofile --norc -eo pipefail "${script}" \
    > "${work}/log" 2>&1 || status=$?
  if { [ "${expected}" = ok ] && [ "${status}" -eq 0 ] &&
    ! grep -q '^::error::' "${work}/log"; } ||
    { [ "${expected}" != ok ] && [ "${status}" -ne 0 ] &&
      grep -qF "::error::${expected}" "${work}/log"; }; then
    echo "ok: ${description}"
  else
    echo "FAIL: ${description}: expected ${expected} (exit ${status})"
    sed 's/^/  | /' "${work}/log"
    failures=$((failures + 1))
  fi
}

# --- Inputs and their validation ----------------------------------------

for name in tag_method tag_stream; do
  check "${name} is a string" \
    "$(yq -r ".on.workflow_call.inputs.${name}.type" "${workflow}")" string
  check "${name} is optional" \
    "$(yq -r ".on.workflow_call.inputs.${name}.required" "${workflow}")" false
  check "${name} defaults to empty" \
    "$(yq -r ".on.workflow_call.inputs.${name}.default" "${workflow}")" ''
done

check 'gerrit-validate checks the tag method' \
  "$(step gerrit-validate tag-method shell)" bash
step gerrit-validate tag-method run > "${work}/validate.sh"
validate() {
  run_case "validate: $1" "$2" "${work}/validate.sh" \
    TAG_METHOD="$3" TAG_STREAM="$4"
}
validate 'no method passes' ok '' ''
validate 'latest passes' ok latest ''
validate 'yaml-file passes' ok yaml-file ''
validate 'stream with a name passes' ok stream london
validate 'stream with a 128-character name passes' ok stream \
  "$(printf 'a%.0s' $(seq 128))"
validate 'stream without a name fails' \
  "tag_method 'stream' requires tag_stream" stream ''
validate 'stream with a name that is no Docker tag fails' \
  'tag_stream is not a valid Docker tag' stream 'my stream'
validate 'stream with a leading dot fails' \
  'tag_stream is not a valid Docker tag' stream '.master'
validate 'stream with a 129-character name fails' \
  'tag_stream is not a valid Docker tag' stream \
  "$(printf 'a%.0s' $(seq 129))"
validate 'git-describe fails' 'Invalid tag_method' git-describe ''
validate 'an unknown method fails' 'Invalid tag_method' Latest ''
validate 'a method with a trailing space fails' 'Invalid tag_method' \
  'latest ' ''

# --- Discovery reads tag files under yaml-file alone ---------------------

# shellcheck disable=SC2016  # literal workflow expressions
check 'discovery reads container-tag.yaml under yaml-file alone' \
  "$(step docker-metadata discover with.tag_files)" \
  "\${{ inputs.tag_method == 'yaml-file' && 'true' || 'false' }}"

# --- The version.properties rule ----------------------------------------

step resolve-version require-version run > "${work}/version.sh"
version() {
  run_case "version: $1" "$2" "${work}/version.sh" \
    TAG_METHOD="$3" PROPS_VERSION="$4"
}
version 'no method requires a version' 'No version resolved' '' ''
version 'no method with X.Y.Z passes' ok '' 1.2.3
version 'a method without a version passes' ok yaml-file ''
version 'latest without a version passes' ok latest ''
version 'a method with X.Y.Z passes' ok stream 1.2.3
version 'a method with a malformed version fails' 'Invalid version' \
  latest 1.2
version 'no method with a malformed version fails' 'Invalid version' \
  '' 1.2.3-rc1
# shellcheck disable=SC2016
check 'resolve-version exports the parsed version' \
  "$(yq -r '.jobs."resolve-version".outputs.version' "${workflow}")" \
  '${{ steps.build-metadata.outputs.version_properties_version }}'

# --- docker-tags-action wiring ------------------------------------------

action='lfreleng-actions/docker-tags-action'
uses=$(step snapshot-publish tags uses)
if [[ "${uses}" =~ ^${action}@[0-9a-f]{40}$ ]]; then
  echo "ok: the tags step uses ${action} at a commit SHA"
else
  echo "FAIL: the tags step uses '${uses}', not ${action} at a commit SHA"
  failures=$((failures + 1))
fi
# shellcheck disable=SC2016
{
  check 'the tags step takes images_json' \
    "$(step snapshot-publish tags with.images)" \
    '${{ needs.docker-metadata.outputs.images_json }}'
  check 'the tags step takes tag_method' \
    "$(step snapshot-publish tags with.tag_method)" '${{ inputs.tag_method }}'
  check 'the tags step takes tag_stream' \
    "$(step snapshot-publish tags with.stream)" '${{ inputs.tag_stream }}'
  check 'the tags step takes the resolved version' \
    "$(step snapshot-publish tags with.version)" \
    '${{ needs.resolve-version.outputs.version }}'
  check 'the tags step leaves the timestamp to the action' \
    "$(step snapshot-publish tags with.timestamp)" null
  check 'the publish step reads tags_json' \
    "$(step snapshot-publish publish env.TAGS_JSON)" \
    '${{ steps.tags.outputs.tags_json }}'
  check 'the publish step reads common_tags' \
    "$(step snapshot-publish publish env.COMMON_TAGS)" \
    '${{ steps.tags.outputs.common_tags }}'
  check 'the tags step runs when the publish step does' \
    "$(step snapshot-publish tags if)" "$(step snapshot-publish publish if)"
  check 'the job exports snapshot_tags' \
    "$(yq -r '.jobs."snapshot-publish".outputs.snapshot_tags' \
      "${workflow}")" '${{ steps.publish.outputs.snapshot_tags }}'
  check 'the snapshot_tags workflow output' \
    "$(yq -r '.on.workflow_call.outputs.snapshot_tags.value' "${workflow}")" \
    '${{ jobs.snapshot-publish.outputs.snapshot_tags }}'
}
check 'the tags step comes right before the publish step' \
  "$(step_index snapshot-publish tags)" \
  "$(($(step_index snapshot-publish publish) - 1))"
check 'the publish step reads no version' \
  "$(step snapshot-publish publish env.VERSION)" null
step snapshot-publish publish run |
  sed "s|/tmp/docker-archives|${work}/archives|g" > "${work}/publish.sh"
if grep -qE 'date |-SNAPSHOT-|-STAGING-|major_minor|VERSION' \
  "${work}/publish.sh"; then
  echo 'FAIL: the publish step still computes a tag'
  failures=$((failures + 1))
else
  echo 'ok: the publish step computes no tag'
fi

# --- The publish step, against a stub docker ----------------------------

mkdir -p "${work}/bin" "${work}/archives"
touch "${work}/archives/image.tar"
cat > "${work}/bin/docker" <<'EOF'
#!/usr/bin/env bash
if [ "$1" = image ]; then echo "sha256:$5"; fi
EOF
chmod +x "${work}/bin/docker"

lf='["1.2.3-SNAPSHOT-latest","1.2-STAGING-latest","1.2.3-20261128T000000Z"]'

# publish CASE EXPECTED NAMESPACE LOCAL_TAGS TAGS_JSON COMMON_TAGS [PUSHED]
# PUSHED is the snapshot_tags the step must output when EXPECTED is ok
publish() {
  : > "${work}/output"
  run_case "publish: $1" "$2" "${work}/publish.sh" \
    IMAGES="$4" TAGS_JSON="$5" COMMON_TAGS="$6" \
    SNAPSHOT_REGISTRY=snap.example IMAGE_NAMESPACE="$3" DRY_RUN=true
  if [ "$2" = ok ]; then
    check "publish: $1: snapshot_tags" \
      "$(sed -n 's/^snapshot_tags=//p' "${work}/output")" "$7"
  elif grep -q 'would push' "${work}/log"; then
    echo "FAIL: publish: $1: pushed before failing"
    failures=$((failures + 1))
  fi
}

publish 'no method keeps the LF set in order' ok onap \
  '["onap/api:verify"]' \
  "[{\"name\":\"api\",\"tags\":${lf}}]" "${lf}" \
  "$(jq -c '[.[] | "snap.example/onap/api:\(.)"]' <<< "${lf}")"
publish 'each image takes its own entry' ok onap \
  '["onap/one:verify","onap/so/two:verify"]' \
  '[{"name":"so/two","tags":["0.2.0"]},{"name":"one","tags":["0.1.0"]}]' \
  '[]' \
  '["snap.example/onap/one:0.1.0","snap.example/onap/so/two:0.2.0"]'
publish 'no namespace looks the path up as it is' ok '' \
  '["team/api:verify"]' \
  '[{"name":"team/api","tags":["latest","1.2.3-SNAPSHOT-latest"]}]' \
  '["latest","1.2.3-SNAPSHOT-latest"]' \
  '["snap.example/team/api:latest","snap.example/team/api:1.2.3-SNAPSHOT-latest"]'
publish 'an image with no entry takes the common tags' ok onap \
  '["onap/api:verify","localhost:5000/cmd/built:latest"]' \
  '[{"name":"api","tags":["master"]}]' '["master"]' \
  '["snap.example/onap/api:master","snap.example/onap/cmd/built:master"]'
publish 'an image left with no tags fails before any push' \
  "No tags for image 'onap/cmd/built'" onap \
  '["onap/api:verify","cmd/built:latest"]' \
  '[{"name":"api","tags":["0.1.0"]}]' '[]'

# --- Ordering against promotion -----------------------------------------

# job JOB FIELD: one field of a job
job() {
  yq -r ".jobs.\"$1\".$2" "${workflow}"
}

check 'snapshot-publish waits for release-publish' \
  "$(yq -r '.jobs."snapshot-publish".needs[]
    | select(. == "release-publish")' "${workflow}")" release-publish
if job snapshot-publish if | grep -q 'release-publish'; then
  echo "FAIL: snapshot-publish gates on release-publish's result"
  failures=$((failures + 1))
else
  echo "ok: release-publish's result does not gate snapshot-publish"
fi
group=$(job release-publish concurrency.group)
if [ -n "${group}" ] && [ "${group}" != null ]; then
  check 'snapshot-publish shares the promotion group' \
    "$(job snapshot-publish concurrency.group)" "${group}"
else
  echo 'FAIL: release-publish has no concurrency group'
  failures=$((failures + 1))
fi
check 'snapshot-publish queues rather than cancel' \
  "$(job snapshot-publish concurrency.queue)" max
check 'snapshot-publish never cancels a running publish' \
  "$(job snapshot-publish 'concurrency."cancel-in-progress"')" false

if [ "${failures}" -ne 0 ]; then
  echo "${failures} check(s) failed"
  exit 1
fi
echo 'All tag method wiring checks passed'
