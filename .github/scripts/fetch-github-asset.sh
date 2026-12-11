#!/usr/bin/env bash
# Verify the exact binary release asset against GitHub's published asset digest.
set -Eeuo pipefail
repo="${1:?GitHub owner/repository required}"
tag="${2:?Release tag required}"
asset="${3:?Asset filename required}"
out="${4:?Output path required}"
[[ ${repo} =~ ^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$ && ${tag} =~ ^[A-Za-z0-9_.-]+$ && ${asset} =~ ^[A-Za-z0-9_.-]+$ ]] || exit 2
opts=(--fail --silent --show-error --retry 4 --connect-timeout 20 --proto '=https' --tlsv1.2)
headers=()
if [[ -n "${GH_TOKEN:-}" ]]; then
  headers=(-H "Authorization: Bearer ${GH_TOKEN}")
fi
# Never forward the API token to the asset download host.
digest="$(curl "${opts[@]}" "${headers[@]}" --max-time 90 "https://api.github.com/repos/${repo}/releases/tags/${tag}" |
  python3 -c 'import json, re, sys
assets = [a for a in json.load(sys.stdin)["assets"] if a["name"] == sys.argv[1]]
if len(assets) != 1 or not re.fullmatch(r"sha256:[0-9a-f]{64}", assets[0].get("digest") or ""):
    sys.exit(f"No published SHA256 for release asset: {sys.argv[1]}")
print(assets[0]["digest"].split(":", 1)[1])' "${asset}")"
trap 'rm -f -- "${out}.part"' EXIT
curl "${opts[@]}" --location --retry-all-errors --max-time 1800 \
  -o "${out}.part" "https://github.com/${repo}/releases/download/${tag}/${asset}"
printf '%s  %s\n' "${digest}" "${out}.part" | sha256sum --check
mv -- "${out}.part" "${out}"
