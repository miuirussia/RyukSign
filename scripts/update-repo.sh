#!/bin/sh
set -eu

release_repo="${RELEASE_REPO:-${GITHUB_REPOSITORY:-miuirussia/RyukSign}}"
repo_branch="${REPO_BRANCH:-main}"
release_endpoint="${GITHUB_API_URL:-https://api.github.com}/repos/$release_repo/releases"
if [ -n "${RELEASE_TAG:-}" ]; then
    release_endpoint="$release_endpoint/tags/$RELEASE_TAG"
else
    release_endpoint="$release_endpoint/latest"
fi

set -- --fail-with-body --silent --show-error --location --retry 3 \
    --header 'Accept: application/vnd.github+json'
if [ -n "${GH_TOKEN:-}" ]; then
    set -- "$@" --header "Authorization: Bearer $GH_TOKEN"
fi
# A published release can arrive before its IPA has finished uploading.
for attempt in 1 2 3 4 5 6 7 8 9 10; do
    release_info=$(curl "$@" "$release_endpoint")
    printf '%s' "$release_info" | jq -e '.draft == false and .prerelease == false' >/dev/null
    asset=$(printf '%s' "$release_info" | jq -c '[.assets[] | select(.name == "RyukSign.ipa" and .state == "uploaded")] | first // empty')
    [ -n "$asset" ] && break
    if [ "$attempt" = 10 ]; then
        echo 'Release has no uploaded RyukSign.ipa asset' >&2
        exit 1
    fi
    echo 'Waiting for the release IPA to finish uploading...'
    sleep "${RETRY_DELAY:-15}"
done
version=$(printf '%s' "$release_info" | jq -er '.tag_name | ltrimstr("v") | select(test("^[0-9]+\\.[0-9]+\\.[0-9]+(-r[1-9][0-9]*)?$"))')

json_file=app-repo.json
tmp_file=$(mktemp "${json_file}.XXXXXX")
trap 'rm -f "$tmp_file"' EXIT HUP INT TERM
jq --arg repo "$release_repo" --arg branch "$repo_branch" \
   --arg version "$version" --argjson release "$release_info" --argjson asset "$asset" '
    ("https://raw.githubusercontent.com/" + $repo + "/refs/heads/" + $branch + "/") as $raw |
    .website = ("https://github.com/" + $repo) |
    .sourceURL = ($raw + "app-repo.json") |
    .iconURL = ($raw + "repo-icon.png") |
    .headerURL = ($raw + "repo-icon.png") |
    .apps |= map(
        .iconURL = ($raw + "repo-icon.png") |
        .versions = ([{
            version: $version,
            date: ($release.published_at // $release.created_at),
            size: $asset.size,
            downloadURL: $asset.browser_download_url
        }] + (.versions // []) + [{
            version: .version,
            date: .versionDate,
            size: .size,
            downloadURL: .downloadURL
        }] |
            map(select(.version | strings | test("^[0-9]+\\.[0-9]+\\.[0-9]+(-r[1-9][0-9]*)?$"))) |
            unique_by(.version) |
            sort_by(.version | capture("^(?<base>[0-9]+\\.[0-9]+\\.[0-9]+)(-r(?<revision>[1-9][0-9]*))?$") |
                (.base | split(".") | map(tonumber)) + [(.revision // "0" | tonumber)]) | reverse) |
        .versions[0] as $current |
        .version = $current.version |
        .versionDate = $current.date |
        .size = $current.size |
        .downloadURL = $current.downloadURL
    )
' "$json_file" > "$tmp_file"
jq -e '.apps | length > 0' "$tmp_file" >/dev/null
mv "$tmp_file" "$json_file"
echo "Updated $release_repo catalog to $version"
