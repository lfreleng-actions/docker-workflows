#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# SPDX-FileCopyrightText: 2026 The Linux Foundation

# Probe: what a Nexus 3 Docker hosted repository does with cosign
# signatures (#114). nexus-signature-probe.yaml runs it.
#
# The script starts a Nexus 3 container, accepts the Community Edition
# EULA where the server asks for it, and creates two Docker hosted
# repositories, one with strictContentTypeValidation on and one with it
# off, reading each back to confirm Nexus reports the value asked for.
# It then pushes a single-platform image and a manifest list to
# each, signs every image with a key pair generated here, in both
# formats the release lane can write:
#
# - bundle: a Sigstore bundle as an OCI 1.1 referrer, listed under a
#   sha256-<hex> fallback tag where the referrers API is missing
# - legacy: the sha256-<hex>.sig signature image
#
# and records, per case, whether the signature push succeeded (and the
# error when it did not), the referrers API status, the signature tags
# the repository then holds, each manifest an image index under such a
# tag lists (the bundle's referrer: its artifactType, config and layer
# media types, and whether its subject is the signed image), and
# whether each available cosign verifies the signature with the
# public key.
#
# Signing uses a key pair and --tlog-upload=false, so no secret, OIDC
# token or Sigstore service is involved; the stored format depends on
# --new-bundle-format alone, so the result carries over to the lane's
# keyless signing. A registry refusing a signature is a result, not a
# failure: the script exits non-zero only when the probe itself breaks
# (Nexus never starts or stops answering, a repository does not report
# the strictContentTypeValidation it was created with, an image push
# fails, a tool is missing, signing fails for any reason but the
# registry rejecting the signature's content: a server, auth or read
# error, or a read of what the registry then holds fails).
#
# Environment:
#   NEXUS_IMAGE    image to run, e.g. sonatype/nexus3:3.95.1 (required)
#   COSIGN_V3      path to the cosign that signs, the lane's pinned v3
#                  (required)
#   COSIGN_V2_6    path to a cosign v2.6.x verifier (optional)
#   COSIGN_V2_OLD  path to an older cosign v2 verifier (optional)
#   RESULTS_DIR    where results.json, summary.md and logs/, each
#                  case's full cosign output, go (default
#                  ./nexus-signature-probe)
#   GITHUB_STEP_SUMMARY  the summary table is appended here when set
#
# Usage: bash tests/nexus_signature_probe.sh
# Needs bash, curl, docker (with buildx), jq and the cosign binaries
# above. Sourcing the script defines its functions without running it.

set -euo pipefail

NEXUS_URL='http://localhost:8081'
NEXUS_CONTAINER='nexus-signature-probe'
STRICT_PORT=8082
LAX_PORT=8083

# Every manifest type the probe reads, so the registry never has to
# convert one into another to answer.
MANIFEST_ACCEPT='application/vnd.oci.image.index.v1+json'
MANIFEST_ACCEPT+=', application/vnd.docker.distribution.manifest.list.v2+json'
MANIFEST_ACCEPT+=', application/vnd.oci.image.manifest.v1+json'
MANIFEST_ACCEPT+=', application/vnd.docker.distribution.manifest.v2+json'

# A jq filter passing only a schema-2 image manifest (config, layers)
# or index (manifests): a 200 body of {} or an error object is no
# manifest, and a read that returns one says nothing of what is stored
MANIFEST_SHAPE='objects | select(.schemaVersion == 2
  and ((.manifests | type) == "array"
       or ((.config | type) == "object"
           and (.layers | type) == "array")))'

# Registry basic-auth user and password; Nexus sets the password
registry_user='admin'
registry_password=''

# Where each case's full signing and verification output goes; main
# sets it under RESULTS_DIR
LOGS_DIR="${LOGS_DIR:-${TMPDIR:-/tmp}}"

# Messages go to stderr: several callers run inside $(...)
die() {
  echo "::error::$*" >&2
  exit 1
}

# one_line TEXT: TEXT on one line, trimmed to 400 characters
one_line() {
  local text
  text=$(printf '%s' "$1" | tr '\r\n\t' '   ' | tr -s ' ')
  text="${text# }"
  printf '%s' "${text:0:400}"
}

# registry_get URL OUT [ACCEPT]: GET URL with the registry credential,
# the body to OUT; prints the HTTP status, or 000 when curl failed,
# even after the headers came back: a body cut short is no answer
registry_get() {
  local status
  if ! status=$(curl -sS -u "${registry_user}:${registry_password}" \
      -H "Accept: ${3:-${MANIFEST_ACCEPT}}" \
      -o "$2" -w '%{http_code}' "$1" 2> /dev/null); then
    status='000'
  fi
  printf '%s' "${status:-000}"
}

# manifest_digest HOST REPO REF: the digest the registry serves for
# REPO:REF, from Docker-Content-Digest; empty when it serves none
manifest_digest() {
  curl -sS -u "${registry_user}:${registry_password}" \
    -H "Accept: ${MANIFEST_ACCEPT}" -o /dev/null -D - \
    "http://$1/v2/$2/manifests/$3" 2> /dev/null \
    | tr -d '\r' \
    | awk -F': ' 'tolower($1) == "docker-content-digest" { print $2 }'
}

# read_failed STATUS: whether STATUS says the read itself failed (no
# answer, an auth or rate-limit answer, a server error) rather than
# the registry answering about the content
read_failed() {
  [[ "$1" =~ ^(000|401|403|429|5[0-9][0-9])$ ]]
}

# inspect_listed HOST REPO DIGEST TAG INDEX OUT: fetch by digest each
# manifest the image index in file INDEX (the manifest TAG points at)
# lists, for the bundle format the referrer that holds the Sigstore
# bundle, and write {manifests, errors} to OUT: per manifest its
# artifactType, config and layer media types, and whether its subject
# is DIGEST, the signed image; per failed read, its error
inspect_listed() {
  local host="$1" repo="$2" digest="$3" tag="$4" index="$5" out="$6"
  local listed='[]' errors='[]' entry status ref
  while IFS= read -r ref; do
    if ! [[ "${ref}" =~ ^[a-z0-9]+:[a-f0-9]+$ ]]; then
      errors=$(jq -c --arg e "manifests/${tag} lists no usable digest" \
        '. + [$e]' <<< "${errors}")
      continue
    fi
    status=$(registry_get "http://${host}/v2/${repo}/manifests/${ref}" \
      "${out}.manifest")
    if [ "${status}" = '200' ] && entry=$(jq -ec \
        --arg ref "${ref}" --arg signed "${digest}" "${MANIFEST_SHAPE}"' | {
          digest: $ref,
          media_type: (.mediaType // null),
          artifact_type: (.artifactType // null),
          config_media_type: (.config.mediaType // null),
          layer_media_types: [.layers[]? | .mediaType // null],
          subject_digest: (.subject.digest // null),
          subject_is_signed_image: (.subject.digest == $signed)
        }' "${out}.manifest" 2> /dev/null); then
      listed=$(jq -c --argjson entry "${entry}" '. + [$entry]' \
        <<< "${listed}")
    else
      if [ "${status}" = '200' ]; then status='200 with no manifest'; fi
      listed=$(jq -c --arg ref "${ref}" --arg status "${status}" \
        '. + [{digest: $ref, fetch_status: $status}]' <<< "${listed}")
      errors=$(jq -c --arg e "manifests/${ref} answered ${status}" \
        '. + [$e]' <<< "${errors}")
    fi
  done < <(jq -r '.manifests[]
    | if type == "object" then .digest // "" else "" end | tostring' \
    "${index}")
  rm -f "${out}.manifest"
  jq -cn --argjson manifests "${listed}" --argjson errors "${errors}" \
    '{manifests: $manifests, errors: $errors}' > "${out}"
}

# inspect_registry HOST REPO DIGEST: JSON describing what the
# repository holds for DIGEST after signing: the media type of the
# signed image itself, the referrers API status, and each
# sha256-<hex> tag with the manifest it points at. Where that manifest
# is an image index, the bundle format's fallback index, each manifest
# it lists is fetched by digest (inspect_listed).
#
# A read that fails, the signed image, the tag list, a listed tag or a
# manifest an index lists, or a referrers request with no usable
# answer, is named in read_errors and marks the inventory
# inconclusive; a failed tag list leaves signature_tags null, never
# empty, as it says nothing of the tags the repository holds.
inspect_registry() {
  local host="$1" repo="$2" digest="$3"
  local work status tag line
  local errors=()
  work=$(mktemp -d)

  local image_media_type=''
  status=$(registry_get "http://${host}/v2/${repo}/manifests/${digest}" \
    "${work}/image")
  if [ "${status}" = '200' ]; then
    if ! image_media_type=$(jq -er "${MANIFEST_SHAPE}"' | .mediaType // ""' \
        "${work}/image" 2> /dev/null); then
      image_media_type=''
      errors+=("manifests/${digest} answered 200 with no manifest")
    fi
  else
    errors+=("manifests/${digest} answered ${status}")
  fi

  local referrers_status
  referrers_status=$(registry_get \
    "http://${host}/v2/${repo}/referrers/${digest}" "${work}/referrers")
  if read_failed "${referrers_status}"; then
    errors+=("referrers/${digest} answered ${referrers_status}")
  fi

  local tags='' tags_status
  tags_status=$(registry_get "http://${host}/v2/${repo}/tags/list" \
    "${work}/tags" 'application/json')
  if [ "${tags_status}" != '200' ]; then
    errors+=("tags/list answered ${tags_status}")
  elif ! tags=$(jq -ec --arg prefix "sha256-${digest#sha256:}" \
      'objects | select(.tags | type == "array")
       | [.tags[] | strings | select(startswith($prefix))] | sort' \
      "${work}/tags" 2> /dev/null); then
    tags=''
    errors+=('tags/list answered 200 with no tag list')
  fi

  local stored='null' entry
  if [ -n "${tags}" ]; then
    stored='[]'
    while IFS= read -r tag; do
      [ -n "${tag}" ] || continue
      status=$(registry_get "http://${host}/v2/${repo}/manifests/${tag}" \
        "${work}/manifest")
      if [ "${status}" = '200' ] && jq -e "${MANIFEST_SHAPE}" \
          "${work}/manifest" > /dev/null 2>&1; then
        # For an index, the artifact types it lists; for a manifest,
        # its own artifactType and config type
        entry=$(jq -c --arg tag "${tag}" '{
            tag: $tag,
            media_type: (.mediaType // null),
            artifact_type: (.artifactType // null),
            config_media_type: (.config.mediaType // null),
            listed_artifact_types:
              (if .manifests then [.manifests[] | .artifactType // null]
               else null end)
          }' "${work}/manifest")
        if jq -e '.manifests | type == "array"' "${work}/manifest" \
            > /dev/null 2>&1; then
          inspect_listed "${host}" "${repo}" "${digest}" "${tag}" \
            "${work}/manifest" "${work}/listed"
          entry=$(jq -c --slurpfile listed "${work}/listed" \
            '. + {listed_manifests: $listed[0].manifests}' <<< "${entry}")
          while IFS= read -r line; do
            if [ -n "${line}" ]; then errors+=("${line}"); fi
          done < <(jq -r '.errors[]' "${work}/listed")
        fi
      else
        if [ "${status}" = '200' ]; then status='200 with no manifest'; fi
        entry=$(jq -cn --arg tag "${tag}" --arg status "${status}" \
          '{tag: $tag, fetch_status: $status}')
        errors+=("manifests/${tag} answered ${status}")
      fi
      stored=$(jq -c --argjson entry "${entry}" '. + [$entry]' \
        <<< "${stored}")
    done < <(jq -r '.[]' <<< "${tags}")
  fi

  rm -rf "${work}"
  jq -cn --arg image "${image_media_type}" \
    --arg referrers "${referrers_status}" --arg tags "${tags_status}" \
    --argjson stored "${stored}" \
    '$ARGS.positional as $errors
     | {image_media_type: (if $image == "" then null else $image end),
        referrers_api_status: $referrers, tags_list_status: $tags,
        signature_tags: $stored,
        inventory: (if $errors == [] then "complete"
                    else "inconclusive" end),
        read_errors: $errors}' \
    --args ${errors[@]+"${errors[@]}"}
}

# verify_with NAME BINARY FORMAT REF KEY LOG: JSON naming the verifier
# and its outcome against REF: pass, fail (with the error), or not
# installed. The verifier's whole output goes to LOG.
verify_with() {
  local name="$1" binary="$2" format="$3" ref="$4" key="$5" log="$6"
  if [ -z "${binary}" ] || [ ! -x "${binary}" ]; then
    jq -cn --arg name "${name}" \
      '{verifier: $name, outcome: "not installed"}'
    return
  fi

  local args=(verify --key "${key}" --insecure-ignore-tlog=true)
  # cosign v2.6 reads a bundle only when told to; v3 defaults to it,
  # and older v2 has no such flag, which is the negative case
  if [ "${format}" = 'bundle' ] && [ "${name}" = 'cosign v2.6' ]; then
    args+=(--new-bundle-format=true)
  fi
  local rc=0
  "${binary}" "${args[@]}" "${ref}" > "${log}" 2>&1 || rc=$?
  if [ "${rc}" -eq 0 ]; then
    jq -cn --arg name "${name}" --arg log "${log##*/}" \
      '{verifier: $name, outcome: "pass", log: ("logs/" + $log)}'
  else
    jq -cn --arg name "${name}" --argjson rc "${rc}" \
      --arg error "$(one_line "$(tail -n 5 "${log}")")" \
      --arg log "${log##*/}" \
      '{verifier: $name, outcome: "fail", exit_code: $rc,
        error: $error, log: ("logs/" + $log)}'
  fi
}

# registry_healthy HOST: whether the Nexus container still runs and
# HOST still answers the registry API
registry_healthy() {
  local running status
  running=$(docker inspect --format '{{.State.Running}}' \
    "${NEXUS_CONTAINER}" 2> /dev/null) || return 1
  [ "${running}" = 'true' ] || return 1
  status=$(curl -s -o /dev/null -w '%{http_code}' "http://$1/v2/" \
    2> /dev/null) || true
  [ "${status}" = '200' ] || [ "${status}" = '401' ]
}

# require_registry HOST WHEN: die unless the registry still answers,
# since a result recorded against a dead registry says nothing of
# what Nexus accepts
require_registry() {
  registry_healthy "$1" && return
  docker logs --tail 100 "${NEXUS_CONTAINER}" >&2 || true
  die "The registry at $1 stopped answering $2; the probe is broken"
}

# go-containerregistry reports a registry's answer as
# 'METHOD url: CODE: message' (several joined by '; '), or as
# 'METHOD url: unexpected status code NNN ...' when the body names no
# code. A refusal is an upload (PUT, POST or PATCH) answered with a
# code or status that rejects the content itself. A server, auth or
# rate-limit answer, a failed read (GET or HEAD), a transport error
# (Go's 'Put "url": dial tcp ...') or a local signing error says
# nothing of what Nexus stores, so it is not a refusal.
UPLOAD_ERROR_PATTERN='(PUT|POST|PATCH) https?://[^ ]+: .*'
REFUSAL_PATTERN='(^|[ ;])(MANIFEST_INVALID|MANIFEST_BLOB_UNKNOWN'
REFUSAL_PATTERN+='|MANIFEST_UNVERIFIED|BLOB_UNKNOWN|BLOB_UPLOAD_INVALID'
REFUSAL_PATTERN+='|DIGEST_INVALID|SIZE_INVALID|TAG_INVALID|UNSUPPORTED):'
REFUSAL_PATTERN+='|status code (400|413|415|422)( |$)'
NOT_REFUSAL_PATTERN='(^|[ ;])(UNAUTHORIZED|DENIED|TOOMANYREQUESTS'
NOT_REFUSAL_PATTERN+='|UNAVAILABLE|UNKNOWN):'
NOT_REFUSAL_PATTERN+='|status code (5[0-9]{2}|40[1-8]|429)( |$)'

# sign_refusal LOG: print the registry's refusal of an upload in LOG,
# cosign's last upload error; fail when LOG holds no such refusal
sign_refusal() {
  local line answer
  line=$(grep -oE "${UPLOAD_ERROR_PATTERN}" "$1" | tail -n 1) || true
  [ -n "${line}" ] || return 1
  # The registry's answer follows 'METHOD url: '
  answer="${line#* }"
  answer="${answer#*: }"
  if grep -qE "${NOT_REFUSAL_PATTERN}" <<< "${answer}"; then
    return 1
  fi
  grep -qE "${REFUSAL_PATTERN}" <<< "${answer}" || return 1
  printf '%s' "${line}"
}

# probe_case HOST REPO FORMAT VALIDATION IMAGE_KIND DIGEST KEY PUB:
# sign HOST/REPO@DIGEST in FORMAT, inspect the registry, verify with
# every cosign available, and print the case as one JSON object. The
# signing and verification logs go to LOGS_DIR in full.
#
# A failed signing is 'refused' when the registry, still running,
# rejected an upload's content (sign_refusal), and 'inconclusive'
# otherwise; the script dies when the registry stopped answering.
probe_case() {
  local host="$1" repo="$2" format="$3" validation="$4" kind="$5"
  local digest="$6" key="$7" pub="$8"
  local ref="${host}/${repo}@${digest}"
  local case_id="validation-${validation}-${format}-${kind}"

  local sign_args=(sign --yes --key "${key}" --tlog-upload=false
    --use-signing-config=false)
  case "${format}" in
    bundle) sign_args+=(--new-bundle-format=true) ;;
    legacy) sign_args+=(--new-bundle-format=false) ;;
    *) die "Unknown signature format '${format}'" ;;
  esac

  local log="${LOGS_DIR}/${case_id}-sign.log" rc=0
  COSIGN_PASSWORD='' "${COSIGN_V3}" "${sign_args[@]}" "${ref}" \
    > "${log}" 2>&1 || rc=$?
  {
    echo "::group::Sign ${ref} (${format}, validation ${validation})"
    cat "${log}"
    echo "cosign sign exited ${rc}"
    echo '::endgroup::'
  } >&2
  local sign_outcome='accepted' sign_error='' refusal
  if [ "${rc}" -ne 0 ]; then
    require_registry "${host}" "after signing ${ref} failed"
    if refusal=$(sign_refusal "${log}"); then
      sign_outcome='refused'
      sign_error=$(one_line "${refusal}")
    else
      sign_outcome='inconclusive'
      sign_error=$(one_line "$(tail -n 3 "${log}")")
    fi
  fi

  local registry verifiers='[]' outcome
  registry=$(inspect_registry "${host}" "${repo}" "${digest}")
  local name binary slug
  for name in 'cosign v3' 'cosign v2.6' 'cosign v2 (old)'; do
    case "${name}" in
      'cosign v3') binary="${COSIGN_V3}" slug='v3' ;;
      'cosign v2.6') binary="${COSIGN_V2_6:-}" slug='v2.6' ;;
      *) binary="${COSIGN_V2_OLD:-}" slug='v2-old' ;;
    esac
    outcome=$(verify_with "${name}" "${binary}" "${format}" "${ref}" \
      "${pub}" "${LOGS_DIR}/${case_id}-verify-${slug}.log")
    verifiers=$(jq -c --argjson v "${outcome}" '. + [$v]' \
      <<< "${verifiers}")
  done
  require_registry "${host}" "after the ${case_id} case"

  jq -cn \
    --arg format "${format}" --arg validation "${validation}" \
    --arg kind "${kind}" --arg ref "${ref}" \
    --argjson rc "${rc}" --arg outcome "${sign_outcome}" \
    --arg error "${sign_error}" --arg log "${log##*/}" \
    --argjson registry "${registry}" --argjson verify "${verifiers}" \
    '{format: $format, strict_content_type_validation: $validation,
      image: $kind, reference: $ref,
      sign: {exit_code: $rc, outcome: $outcome,
             accepted: ($outcome == "accepted"),
             error: (if $error == "" then null else $error end),
             log: ("logs/" + $log)},
      registry: $registry, verify: $verify}'
}

# report_inconclusive RESULTS_JSON: name each case whose signing failed
# other than by the registry rejecting the signature's content, and
# each whose registry inventory a failed read left inconclusive; fails
# when there is one, since such a case is a broken probe rather than a
# result
report_inconclusive() {
  local signing inventory line
  signing=$(jq -r '.cases[] | select(.sign.outcome == "inconclusive")
    | "\(.format), validation \(.strict_content_type_validation),"
      + " \(.image): \(.sign.log)"' "$1")
  inventory=$(jq -r '.cases[]
    | select(.registry.inventory == "inconclusive")
    | "\(.format), validation \(.strict_content_type_validation),"
      + " \(.image): \(.registry.read_errors | join("; "))"' "$1")
  [ -z "${signing}" ] && [ -z "${inventory}" ] && return
  if [ -n "${signing}" ]; then
    while IFS= read -r line; do
      echo "::error::Signing failed without a content refusal: ${line}" >&2
    done <<< "${signing}"
  fi
  if [ -n "${inventory}" ]; then
    while IFS= read -r line; do
      echo "::error::Could not read the registry inventory: ${line}" >&2
    done <<< "${inventory}"
  fi
  return 1
}

# summary_table RESULTS_JSON: the results as a Markdown table
summary_table() {
  jq -r '
    def cell: tostring | gsub("\\|"; "\\|");
    def verdict(name):
      [.verify[] | select(.verifier == name) | .outcome][0] // "n/a";
    def listed:
      if .fetch_status then "\(.digest[0:19])…: \(.fetch_status)"
      else "\(.artifact_type // .media_type // "?")" +
        " (config \(.config_media_type // "none");" +
        " layers \(.layer_media_types | join(", "));" +
        " subject " +
        (if .subject_is_signed_image then "the signed image"
         elif .subject_digest then "another digest"
         else "none" end) + ")"
      end;
    "## Nexus 3 cosign signature probe",
    "",
    "Nexus: `\(.nexus.server // "unknown")` from `\(.nexus.image)`" +
      " (`\(.nexus.image_digest // "unknown digest")`)",
    "",
    "Signed with \(.cosign.signer). Verifiers:" +
      " \([.cosign.verifiers[] | "\(.name): \(.version)"] | join(", ")).",
    "",
    "strictContentTypeValidation as Nexus reports it, read back after" +
      " creation: " +
      ([.nexus.repositories // [] | .[] |
        "`\(.name)` (port \(.port)):" +
        " \(.strict_content_type_validation_reported)"] | join(", ")) +
      ".",
    "",
    "| Format | Strict validation (reported) | Image | Signature push" +
      " | Error | Referrers API | Signature tags | Listed manifests" +
      " | cosign v3 | cosign v2.6 | cosign v2 (old) |",
    "| --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- |",
    (.cases[] |
      "| \(.format) | \(.strict_content_type_validation) | \(.image)" +
      " | \(.sign.outcome)" +
      " | \((.sign.error // "") | cell)" +
      " | \(.registry.referrers_api_status)" +
      " | \((if .registry.inventory == "inconclusive" then
              ["inconclusive: " + (.registry.read_errors | join("; "))]
            else [] end
            + [.registry.signature_tags // [] | .[] |
              "\(.tag | sub("^sha256-[0-9a-f]{12}[0-9a-f]*"; "sha256-…"))" +
              " (\(.media_type // .fetch_status // "?"))"])
           | join("<br>") | cell)" +
      " | \([.registry.signature_tags // [] | .[]
             | .listed_manifests // [] | .[] | listed]
           | join("<br>") | cell)" +
      " | \(verdict("cosign v3")) | \(verdict("cosign v2.6"))" +
      " | \(verdict("cosign v2 (old)")) |"),
    "",
    "A refused push or a failed verification is a result, not a" +
      " probe failure; an inconclusive push, a signing failure" +
      " other than the registry rejecting the signature content" +
      " (a server, auth, read or local error), fails the job, as" +
      " does a failed read of the registry inventory." +
      " Listed manifests are those an image index under a signature" +
      " tag lists, the bundle referrer, each fetched by digest." +
      " `results.json` in the run artefact carries the manifest" +
      " types, and `logs/` the full signing and" +
      " verification output of every case."
  ' "$1"
}

# cosign_version BINARY: the GitVersion BINARY reports
cosign_version() {
  if [ -z "$1" ] || [ ! -x "$1" ]; then
    printf 'not installed'
    return
  fi
  "$1" version 2> /dev/null \
    | awk '$1 == "GitVersion:" { print $2 }' \
    || printf 'unknown'
}

start_nexus() {
  [[ "${NEXUS_IMAGE}" =~ ^[a-z0-9./_-]+:[A-Za-z0-9_][A-Za-z0-9_.-]*$ ]] \
    || die "NEXUS_IMAGE '${NEXUS_IMAGE}' is not an image:tag reference"

  docker pull --quiet "${NEXUS_IMAGE}" \
    || die "Could not pull ${NEXUS_IMAGE}"
  # With the random password off, the admin password is admin123;
  # versions that ignore the variable write admin.password instead
  docker run --detach --name "${NEXUS_CONTAINER}" \
    --publish "8081:8081" \
    --publish "${STRICT_PORT}:${STRICT_PORT}" \
    --publish "${LAX_PORT}:${LAX_PORT}" \
    --env NEXUS_SECURITY_RANDOMPASSWORD=false \
    "${NEXUS_IMAGE}" > /dev/null \
    || die "Could not start ${NEXUS_IMAGE}"

  local deadline=$((SECONDS + 900))
  echo "Waiting for Nexus to become writable"
  until curl -fsS -o /dev/null \
      "${NEXUS_URL}/service/rest/v1/status/writable" 2> /dev/null; do
    if [ "${SECONDS}" -ge "${deadline}" ]; then
      docker logs --tail 100 "${NEXUS_CONTAINER}" || true
      die "Nexus did not become writable within 15 minutes"
    fi
    if [ "$(docker inspect --format '{{.State.Running}}' \
        "${NEXUS_CONTAINER}")" != 'true' ]; then
      docker logs --tail 100 "${NEXUS_CONTAINER}" || true
      die "The Nexus container exited during start-up"
    fi
    sleep 10
  done
  echo "Nexus is writable after ${SECONDS}s"

  if docker exec "${NEXUS_CONTAINER}" test -s /nexus-data/admin.password
  then
    registry_password=$(docker exec "${NEXUS_CONTAINER}" \
      cat /nexus-data/admin.password)
  else
    registry_password='admin123'
  fi
  echo "::add-mask::${registry_password}"
}

# accept_eula: Community Edition releases refuse requests until the
# EULA is accepted; older releases answer 404 and need nothing
accept_eula() {
  local work status
  work=$(mktemp -d)
  status=$(registry_get "${NEXUS_URL}/service/rest/v1/system/eula" \
    "${work}/eula" 'application/json')
  if [ "${status}" = '200' ] \
      && [ "$(jq -r '.accepted' "${work}/eula")" != 'true' ]; then
    jq '.accepted = true' "${work}/eula" > "${work}/accept"
    curl -fsS -u "${registry_user}:${registry_password}" \
      -X POST -H 'Content-Type: application/json' \
      --data "@${work}/accept" \
      "${NEXUS_URL}/service/rest/v1/system/eula" \
      || die "Could not accept the Nexus EULA"
    echo "Accepted the Nexus Community Edition EULA"
  else
    echo "EULA endpoint answered ${status}; nothing to accept"
  fi
  rm -rf "${work}"
}

# repository_strict NAME: the strictContentTypeValidation Nexus
# reports for the Docker hosted repository NAME, true or false; fails,
# printing the HTTP status, when the read fails or the answer carries
# no such boolean
repository_strict() {
  local work status value rc=0
  work=$(mktemp -d)
  status=$(registry_get \
    "${NEXUS_URL}/service/rest/v1/repositories/docker/hosted/$1" \
    "${work}/repository" 'application/json')
  if [ "${status}" = '200' ] && value=$(jq -r \
      '.storage.strictContentTypeValidation
       | if type == "boolean" then . else error("not a boolean") end' \
      "${work}/repository" 2> /dev/null); then
    printf '%s' "${value}"
  else
    printf '%s' "${status}"
    rc=1
  fi
  rm -rf "${work}"
  return "${rc}"
}

# confirm_strict NAME EXPECTED: print the strictContentTypeValidation
# Nexus reports for NAME; die unless it reports EXPECTED, since the
# strict and lax rows would then not compare what they claim to
confirm_strict() {
  local reported
  reported=$(repository_strict "$1") \
    || die "Could not read back repository $1: it answered ${reported}"
  [ "${reported}" = "$2" ] \
    || die "Repository $1 reports strictContentTypeValidation" \
      "${reported}, not $2 as created"
  printf '%s' "${reported}"
}

# Each repository created, with the strictContentTypeValidation it
# was created with and the value Nexus reports for it
REPOSITORIES='[]'

# create_repository NAME PORT STRICT: a Docker hosted repository on
# its own HTTP connector, with strictContentTypeValidation STRICT,
# read back and recorded in REPOSITORIES
create_repository() {
  local body reported
  body=$(jq -cn --arg name "$1" --argjson port "$2" --argjson strict "$3" \
    '{name: $name, online: true,
      storage: {blobStoreName: "default",
                strictContentTypeValidation: $strict,
                writePolicy: "allow"},
      docker: {v1Enabled: false, forceBasicAuth: true,
               httpPort: $port}}')
  curl -fsS -u "${registry_user}:${registry_password}" \
    -X POST -H 'Content-Type: application/json' --data "${body}" \
    "${NEXUS_URL}/service/rest/v1/repositories/docker/hosted" \
    || die "Could not create Docker hosted repository $1"
  reported=$(confirm_strict "$1" "$3") || exit 1
  echo "Repository $1 reports strictContentTypeValidation ${reported}"
  REPOSITORIES=$(jq -c --arg name "$1" --argjson port "$2" \
    --argjson requested "$3" --argjson reported "${reported}" \
    '. + [{name: $name, port: $port,
           strict_content_type_validation_requested: $requested,
           strict_content_type_validation_reported: $reported}]' \
    <<< "${REPOSITORIES}")

  # The connector starts after the API call returns
  local deadline=$((SECONDS + 120)) status
  until status=$(curl -s -o /dev/null -w '%{http_code}' \
      "http://localhost:$2/v2/" 2> /dev/null) \
      && { [ "${status}" = '200' ] || [ "${status}" = '401' ]; }; do
    [ "${SECONDS}" -lt "${deadline}" ] \
      || die "Repository $1 never answered on port $2"
    sleep 2
  done
  printf '%s' "${registry_password}" \
    | docker login "localhost:$2" --username "${registry_user}" \
      --password-stdin > /dev/null \
    || die "docker login to localhost:$2 failed"
}

# build_images DIR: two single-platform images, amd64 and arm64, from
# scratch so neither needs emulation or a base image
build_images() {
  printf 'nexus signature probe\n' > "$1/probe.txt"
  printf 'FROM scratch\nCOPY probe.txt /probe.txt\n' > "$1/Dockerfile"
  local arch
  for arch in amd64 arm64; do
    docker buildx build --quiet --load --provenance=false --sbom=false \
      --platform "linux/${arch}" --tag "probe-local:${arch}" "$1" \
      > /dev/null || die "Could not build the linux/${arch} probe image"
  done
}

# push_image HOST REPO KIND: push the probe image to HOST/REPO as a
# single-platform image or a manifest list; prints its digest
push_image() {
  local host="$1" repo="$2" kind="$3" tag
  local target="${host}/${repo}"
  if [ "${kind}" = 'single' ]; then
    docker tag probe-local:amd64 "${target}:single"
    docker push --quiet "${target}:single" > /dev/null \
      || die "Could not push ${target}:single"
    tag='single'
  else
    local arch
    for arch in amd64 arm64; do
      docker tag "probe-local:${arch}" "${target}:${arch}"
      docker push --quiet "${target}:${arch}" > /dev/null \
        || die "Could not push ${target}:${arch}"
    done
    docker manifest create --insecure "${target}:index" \
      "${target}:amd64" "${target}:arm64" > /dev/null \
      || die "Could not create the manifest list ${target}:index"
    docker manifest push --insecure "${target}:index" > /dev/null \
      || die "Could not push the manifest list ${target}:index"
    tag='index'
  fi
  local digest
  digest=$(manifest_digest "${host}" "${repo}" "${tag}")
  [ -n "${digest}" ] || die "${target}:${tag} has no digest after push"
  printf '%s' "${digest}"
}

main() {
  : "${NEXUS_IMAGE:?NEXUS_IMAGE must name the Nexus image}"
  : "${COSIGN_V3:?COSIGN_V3 must name the signing cosign}"
  local tool
  for tool in curl docker jq; do
    command -v "${tool}" > /dev/null || die "${tool} is not installed"
  done
  [ -x "${COSIGN_V3}" ] || die "No cosign at ${COSIGN_V3}"

  local results_dir="${RESULTS_DIR:-${PWD}/nexus-signature-probe}"
  LOGS_DIR="${results_dir}/logs"
  mkdir -p "${LOGS_DIR}"
  local work
  work=$(mktemp -d)

  start_nexus
  accept_eula
  create_repository probe-strict "${STRICT_PORT}" true
  create_repository probe-lax "${LAX_PORT}" false

  local server image_digest
  server=$(curl -sS -o /dev/null -D - "${NEXUS_URL}/service/rest/v1/status" \
    | tr -d '\r' | awk -F': ' 'tolower($1) == "server" { print $2 }')
  image_digest=$(docker image inspect --format '{{index .RepoDigests 0}}' \
    "${NEXUS_IMAGE}" 2> /dev/null || true)
  echo "Nexus server: ${server:-unknown}"

  (cd "${work}" && COSIGN_PASSWORD='' "${COSIGN_V3}" generate-key-pair \
    > /dev/null) || die "Could not generate a cosign key pair"

  mkdir -p "${work}/image"
  build_images "${work}/image"

  # Each case is labelled with the strictContentTypeValidation Nexus
  # reports for its repository, not the value the probe asked for
  local cases='[]' format validation kind host repo digest result port
  for port in "${STRICT_PORT}" "${LAX_PORT}"; do
    host="localhost:${port}"
    validation=$(jq -r --argjson port "${port}" '.[]
      | select(.port == $port)
      | if .strict_content_type_validation_reported then "on"
        else "off" end' <<< "${REPOSITORIES}")
    [ -n "${validation}" ] || die "No repository recorded on port ${port}"
    for format in bundle legacy; do
      for kind in single index; do
        repo="probe/${format}-${kind}"
        digest=$(push_image "${host}" "${repo}" "${kind}")
        result=$(probe_case "${host}" "${repo}" "${format}" \
          "${validation}" "${kind}" "${digest}" \
          "${work}/cosign.key" "${work}/cosign.pub")
        cases=$(jq -c --argjson case "${result}" '. + [$case]' \
          <<< "${cases}")
      done
    done
  done

  jq -n \
    --arg image "${NEXUS_IMAGE}" --arg digest "${image_digest}" \
    --arg server "${server}" \
    --arg signer "cosign $(cosign_version "${COSIGN_V3}")" \
    --arg v26 "$(cosign_version "${COSIGN_V2_6:-}")" \
    --arg old "$(cosign_version "${COSIGN_V2_OLD:-}")" \
    --argjson repositories "${REPOSITORIES}" --argjson cases "${cases}" \
    '{schema: 1,
      nexus: {image: $image,
              image_digest: (if $digest == "" then null else $digest end),
              server: (if $server == "" then null else $server end),
              repositories: $repositories},
      cosign: {signer: $signer,
               verifiers: [{name: "cosign v3", version: ($signer | ltrimstr("cosign "))},
                           {name: "cosign v2.6", version: $v26},
                           {name: "cosign v2 (old)", version: $old}]},
      cases: $cases}' > "${results_dir}/results.json"

  summary_table "${results_dir}/results.json" > "${results_dir}/summary.md"
  cat "${results_dir}/summary.md"
  if [ -n "${GITHUB_STEP_SUMMARY:-}" ]; then
    cat "${results_dir}/summary.md" >> "${GITHUB_STEP_SUMMARY}"
  fi
  rm -rf "${work}"
  report_inconclusive "${results_dir}/results.json" \
    || die "The probe could not attribute every signing failure" \
      "or read every registry inventory"
}

if [ "${BASH_SOURCE[0]}" = "$0" ]; then
  main "$@"
fi
